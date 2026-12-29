import Foundation
import GitKit
import HostingKit

/// 本地仓库在托管平台上的对应位置：用哪个 remote、owner / name、由哪个账号访问。
struct HostedRepositoryTarget: Equatable {
    enum AccountMatch: Equatable {
        /// 唯一确定的账号。
        case account(HostingAccount)
        /// 同一主机上有多个账号（ssh remote、或只写了 owner/name），要逐个探测谁能访问。
        case candidates([HostingAccount])
        /// 没有对应账号（未登录该平台）。
        case none
    }

    var remoteName: String
    var remoteURL: String
    var owner: String
    var name: String
    /// remote 的主机（含非默认端口），用于「请先登录 xxx」之类的提示。
    var hostLabel: String
    var match: AccountMatch

    /// 没有账号时按 remote 主机推断的端点（只认 github.com，用于头像兜底）。
    var inferredEndpoint: HostingEndpoint? {
        if case .account(let account) = match { return account.endpoint }
        let host = hostLabel.lowercased()
        return host == "github.com" || host == "www.github.com" || host == "ssh.github.com" ? .gitHubDotCom : nil
    }
}

/// remote 列表 + 账号 → `HostedRepositoryTarget`（纯逻辑）。
///
/// remote 的优先顺序：`origin`、`upstream`、其余按名字。先找第一个能匹配到账号的 remote；
/// 都匹配不到时，返回第一个能解析出 owner/name 的 remote（`match == .none`），界面据此提示登录。
enum HostedRepositoryResolver {
    static func orderedRemotes(_ remotes: [GitRemote]) -> [GitRemote] {
        func rank(_ name: String) -> Int {
            switch name {
            case "origin": 0
            case "upstream": 1
            default: 2
            }
        }
        return remotes.sorted { (rank($0.name), $0.name) < (rank($1.name), $1.name) }
    }

    static func resolve(remotes: [GitRemote], accounts: [HostingAccount]) -> HostedRepositoryTarget? {
        let usable = accounts.filter { !$0.token.isEmpty }
        var fallback: HostedRepositoryTarget?
        for remote in orderedRemotes(remotes) {
            guard let parsed = HostingRemote(remoteURL: remote.url), let host = parsed.host else { continue }
            let hostLabel = GitRemoteURL(parsing: remote.url)?.hostWithPort ?? host
            let match: HostedRepositoryTarget.AccountMatch = switch AccountMatcher.match(parsed, in: usable) {
            case .matched(let account): .account(account)
            case .probe(let candidates): .candidates(candidates)
            case .none: .none
            }
            let target = HostedRepositoryTarget(
                remoteName: remote.name,
                remoteURL: remote.url,
                owner: parsed.owner,
                name: parsed.name,
                hostLabel: hostLabel,
                match: match
            )
            if match != .none { return target }
            if fallback == nil { fallback = target }
        }
        return fallback
    }
}

/// 检出 PR 要执行的 git 命令（纯逻辑，可单测）。
///
/// GitHub 与 Gitea 都在**目标仓库**里为每个 PR 维护 `refs/pull/<编号>/head`（Gitea 的编号即 PR 的 index），
/// 所以 fork 来的 PR 不必另加 remote，直接从目标仓库的 remote 取这个 ref：
/// - 同仓库 PR：`fetch <remote> +refs/heads/<分支>:refs/remotes/<remote>/<分支>`，
///   本地没有同名分支时 `checkout --track -b <分支> <remote>/<分支>`，有则直接 `checkout`；
/// - fork 来的（或 head 仓库已删除）：`fetch <remote> refs/pull/<n>/head`，检出到本地 `pr/<n>`
///   （同 GitHub Desktop：fork 的 PR 常从对方默认分支发起，用分支名极易和本地冲突）；
///   `pr/<n>` 已存在时切过去再 `merge --ff-only FETCH_HEAD`，有本地提交而无法快进时由 git 报错，不丢提交。
struct PullRequestCheckoutPlan: Equatable {
    var localBranch: String
    var steps: [[String]]

    static func make(
        pullRequest: HostingPullRequest,
        remote: String,
        localBranches: Set<String>,
        currentBranch: String?
    ) -> PullRequestCheckoutPlan {
        if isSameRepository(pullRequest) {
            let branch = pullRequest.head.ref
            var steps = [["fetch", remote, "+refs/heads/\(branch):refs/remotes/\(remote)/\(branch)"]]
            if !localBranches.contains(branch) {
                steps.append(["checkout", "--track", "-b", branch, "\(remote)/\(branch)"])
            } else if currentBranch != branch {
                steps.append(["checkout", branch])
            }
            return PullRequestCheckoutPlan(localBranch: branch, steps: steps)
        }
        let branch = "pr/\(pullRequest.number)"
        var steps = [["fetch", remote, "refs/pull/\(pullRequest.number)/head"]]
        if !localBranches.contains(branch) {
            steps.append(["checkout", "-b", branch, "FETCH_HEAD"])
        } else {
            if currentBranch != branch { steps.append(["checkout", branch]) }
            steps.append(["merge", "--ff-only", "FETCH_HEAD"])
        }
        return PullRequestCheckoutPlan(localBranch: branch, steps: steps)
    }

    /// `["fetch", <remote>, <refspec>…]` 这一步要连远端：拆出来交给 `GitClient.fetch(remote:refspecs:)`
    /// （网络命令的统一入口，带 askpass 凭据）。其余步骤是本地命令，返回 nil。
    static func fetchStep(_ step: [String]) -> (remote: String, refspecs: [String])? {
        guard step.count >= 3, step[0] == "fetch" else { return nil }
        return (step[1], Array(step[2...]))
    }

    /// head 与 base 是同一个仓库。head 仓库信息缺失（fork 已删除）时按 fork 处理。
    static func isSameRepository(_ pullRequest: HostingPullRequest) -> Bool {
        guard let head = pullRequest.head.repository?.fullName.lowercased(),
              let base = pullRequest.base.repository?.fullName.lowercased() else { return false }
        return head == base
    }
}

/// GitHub 新建 PR 的网页地址：`<仓库>/compare/<base>...<head>?expand=1`（分支名逐段编码，`/` 保留）。
enum PullRequestWebLinks {
    static func compareURL(repositoryHTMLURL: URL, base: String, head: String) -> URL? {
        func encode(_ branch: String) -> String {
            branch.split(separator: "/", omittingEmptySubsequences: false)
                .map { $0.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#"))) ?? String($0) }
                .joined(separator: "/")
        }
        var components = URLComponents(url: repositoryHTMLURL, resolvingAgainstBaseURL: false)
        let basePath = (components?.percentEncodedPath ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components?.percentEncodedPath = "/\(basePath)/compare/\(encode(base))...\(encode(head))"
        components?.queryItems = [URLQueryItem(name: "expand", value: "1")]
        return components?.url
    }

    /// remote 推出的仓库网页地址（没有 API 详情时用）：`<web>/<owner>/<name>`。
    static func repositoryURL(endpoint: HostingEndpoint, owner: String, name: String) -> URL {
        endpoint.webURL.appending(path: owner).appending(path: name)
    }
}
