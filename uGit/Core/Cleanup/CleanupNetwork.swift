import Foundation
import GitKit
import HostingKit

/// 清理里要联网的 git 命令（fetch、删 / 恢复远端分支）拿凭据的通道：有 `CredentialBroker` 时开一个不弹窗的会话
/// （托管账号优先，其次钥匙串），没有时直接跑（只能用不要凭据的 remote）。
nonisolated struct CleanupNetwork: Sendable {
    var run: @Sendable (_ root: URL, _ work: @escaping @Sendable (GitNetworkOptions) async throws -> Void) async throws -> Void

    /// 不带凭据（测试、本地 remote）。
    static let direct = CleanupNetwork { _, work in try await work(GitNetworkOptions()) }

    @MainActor
    static func credentials(_ broker: CredentialBroker?, client: GitClient) -> CleanupNetwork {
        guard let broker else { return .direct }
        return CleanupNetwork { @MainActor root, work in
            let urls = (try? await client.remotes(in: root).map(\.url)) ?? []
            let session = broker.beginSession(repository: root, remoteURLs: urls, ownerWindowID: nil, allowsInteraction: false)
            do {
                try await work(session.networkOptions)
                broker.endSession(session, outcome: .succeeded)
            } catch {
                broker.endSession(session, outcome: (error as? GitError)?.reason == .authenticationFailed ? .authenticationFailed : .failed)
                throw error
            }
        }
    }
}

/// 托管平台上设的默认分支（docs/branch-cleanup.md §2）：没有 `origin/HEAD` 的仓库（手动 `remote add` 的、
/// 主分支叫 dev 的）靠它定基准。查不到（没有能访问它的账号、离线、出错）时为 `nil`，不影响扫描。
nonisolated struct CleanupDefaultBranchLookup: Sendable {
    var defaultBranch: @Sendable (_ root: URL, _ remotes: [GitRemote]) async -> String?

    /// 经 uGit 的托管账号查仓库详情（`defaultBranch`）。同一个仓库只查一次（按 remote 地址记住结果，查不到也记），
    /// 窗口反复重扫不重复请求。
    @MainActor
    static func hosting(_ hosting: HostingServices) -> CleanupDefaultBranchLookup {
        let memo = CleanupDefaultBranchMemo()
        return CleanupDefaultBranchLookup { @MainActor _, remotes in
            let key = remotes.map(\.url).joined(separator: "\n")
            if let known = memo.values[key] { return known }
            var result: String?
            if let target = HostedRepositoryResolver.resolve(remotes: remotes, accounts: hosting.accounts.accounts) {
                var accounts: [HostingAccount] = []
                switch target.match {
                case .account(let match): accounts = [match]
                case .candidates(let candidates): accounts = candidates
                case .none: break
                }
                for account in accounts {
                    if let detail = try? await hosting.client(for: account).repository(owner: target.owner, name: target.name) {
                        let name = detail.defaultBranch.trimmingCharacters(in: .whitespacesAndNewlines)
                        result = name.isEmpty ? nil : name
                        break
                    }
                }
            }
            memo.values[key] = .some(result)
            return result
        }
    }
}

/// `CleanupDefaultBranchLookup.hosting` 的记忆（只在主线程读写）。
@MainActor
private final class CleanupDefaultBranchMemo {
    var values: [String: String?] = [:]
}

/// 托管平台上的 PR 证据（docs/branch-cleanup.md §2.1 第 5 步）：按分支名给 `GitCleanupHostingSignal`。
/// 补上「压缩合并后 main 又改了同一段」这种 merge-tree 判不了的情况。
nonisolated struct CleanupPullRequests: Sendable {
    /// 仓库根、它的 remote → 按分支名的信号；`nil` = 没有能访问它的托管账号。
    var signals: @Sendable (_ root: URL, _ remotes: [GitRemote]) async throws -> [String: GitCleanupHostingSignal]?

    /// 读多少条已结束的 PR（按更新时间倒序，每页 100）。
    static let closedPageLimit = 100
    static let closedPages = 3

    @MainActor
    static func hosting(_ hosting: HostingServices) -> CleanupPullRequests {
        CleanupPullRequests { @MainActor _, remotes in
            guard let target = HostedRepositoryResolver.resolve(remotes: remotes, accounts: hosting.accounts.accounts) else { return nil }
            var account: HostingAccount?
            switch target.match {
            case .account(let match):
                account = match
            case .candidates(let candidates):
                for candidate in candidates where (try? await hosting.client(for: candidate).repository(owner: target.owner, name: target.name)) != nil {
                    account = candidate
                    break
                }
            case .none:
                break
            }
            guard let account else { return nil }
            let client = hosting.client(for: account)
            do {
                let open = try await client.openPullRequests(owner: target.owner, name: target.name)
                var closed: [HostingPullRequest] = []
                for page in 1...closedPages {
                    let batch = try await client.closedPullRequests(owner: target.owner, name: target.name, page: page, limit: closedPageLimit)
                    closed += batch
                    if batch.count < closedPageLimit { break }
                }
                return signals(open: open, closed: closed, owner: target.owner, name: target.name)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Failure(message: HostingErrorPresentation.message(for: error, account: account),
                              fix: hosting.errorFix(for: error, account: account))
            }
        }
    }

    /// 只认 head 在这个仓库自己（不是 fork）的 PR；同一分支有多个已合并的 PR 时取最后合并的那个的 head。
    static func signals(open: [HostingPullRequest], closed: [HostingPullRequest], owner: String, name: String) -> [String: GitCleanupHostingSignal] {
        let fullName = "\(owner)/\(name)".lowercased()
        func ownBranch(_ pr: HostingPullRequest) -> Bool { pr.head.repository?.fullName.lowercased() == fullName }
        var result: [String: GitCleanupHostingSignal] = [:]
        for pr in open where ownBranch(pr) {
            result[pr.head.ref, default: GitCleanupHostingSignal()].hasOpenPullRequest = true
        }
        var mergedAt: [String: Date] = [:]
        for pr in closed where ownBranch(pr) && pr.state == .merged {
            let date = pr.mergedAt ?? .distantPast
            guard date >= (mergedAt[pr.head.ref] ?? .distantPast) else { continue }
            mergedAt[pr.head.ref] = date
            result[pr.head.ref, default: GitCleanupHostingSignal()].mergedPullRequestHead = pr.head.sha
        }
        return result
    }

    /// 读 PR 失败（文案已在主线程按 `HostingErrorPresentation` 转好）；`fix` 是能一键修复时的入口（组织还没批准 uGit 等）。
    struct Failure: Error {
        var message: String
        var fix: HostingErrorFix? = nil
    }

    static func message(for error: Error) -> String {
        (error as? Failure)?.message ?? error.localizedDescription
    }

    static func fix(for error: Error) -> HostingErrorFix? {
        (error as? Failure)?.fix
    }
}
