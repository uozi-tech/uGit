import CommitMessageKit
import Foundation
import GitKit
import HostingKit
import OSLog
import UControlKit

/// 把一条 IPC 请求翻成对 uGit 自己那套状态的调用。
///
/// 三条硬约束：
/// 1. **凭据不出应用**：PR / CI 走 app 里的账号令牌，响应里从不带令牌。
/// 2. **路径限定在已管理的仓库里**：一切仓库 / 文件参数先过 `ManagedRepositoryResolver`。
/// 3. **门禁顺序固定**：没就绪 → `ping` → 主开关 → 写开关（`ControlDispatcher`）→ 仓库级只读（这里）。
@MainActor
final class ControlHandler {
    /// handler 用到的 app 状态。都可以是测试替身。
    struct Dependencies {
        var library: RepositoryLibrary
        var environment: GitEnvironment
        var hosting: HostingServices
        var ai: AIServices
        var access: RepositoryAccess
        var reviews: ReviewCenter
        /// 当前打开着的仓库路径（`ping` 报告用）。
        var openRepositories: () -> [String]
        /// 在窗口里打开仓库并定位（`reveal`）。
        var reveal: (ControlRevealTarget) -> Void
        var generator: CommitMessageGenerator = CommitMessageGenerator()
        /// `cleanup-scan --fetch` 的凭据（账号优先、不弹窗）；`nil` 时直接 fetch（只能用不要凭据的 remote）。
        var credentials: CredentialBroker?
        /// `cleanup-apply` 的审阅面板与执行登记；`nil` 时只能免确认执行（见 `cleanupAutoApplySafe`）。
        var cleanups: CleanupCenter?
        /// 清理记录与归档的位置；`nil` 时需要归档的项不删、`cleanup-log` / `cleanup-undo` 不可用。
        var cleanupStore: CleanupStore?
        /// 设置 › 命令行与技能「允许命令行直接清理『可清理』项」（默认关）。
        var cleanupAutoApplySafe: () -> Bool = { false }
    }

    private static let log = Logger(subsystem: "com.uozi.uGit", category: "control")

    let settings: ControlGateSettings
    private var dependencies: Dependencies?

    private lazy var dispatcher = ControlDispatcher<ControlRequest, ControlResponse>(
        policy: ControlProtocol.dispatchPolicy,
        settings: settings,
        failureResponse: { [weak self] request, failure, stage in
            var response = ControlResponse.failure(id: request.id, code: failure.code, message: failure.message)
            if stage == .enabledGate, let self, let dependencies = self.dependencies {
                response.app = self.appInfo(dependencies)
            }
            return response
        },
        describeError: { GitErrorPresentation.message(for: $0) }
    )

    init(settings: ControlGateSettings) {
        self.settings = settings
    }

    /// app 启动完成后接上。之前的请求一律 `app_not_ready`。
    func attach(_ dependencies: Dependencies) {
        self.dependencies = dependencies
        dispatcher.attach { [unowned self] request in
            try await self.perform(request)
        }
    }

    func handle(_ request: ControlRequest) async -> ControlResponse {
        let response = await dispatcher.dispatch(request)
        Self.log.info("\(request.action.rawValue, privacy: .public) → \(response.code, privacy: .public)")
        return response
    }

    // MARK: - 分发

    private func perform(_ request: ControlRequest) async throws -> ControlResponse {
        guard let dependencies else { throw ControlProtocol.dispatchPolicy.notReady }
        switch request.action {
        case .ping:
            var response = ControlResponse.success(id: request.id, message: "uGit 正在运行")
            response.app = appInfo(dependencies)
            return response
        case .repos:
            var response = ControlResponse.success(id: request.id, message: "已列出 uGit 管理的仓库")
            response.repositories = repositorySnapshots(dependencies)
            return response
        case .accounts:
            var response = ControlResponse.success(id: request.id, message: "已列出登录的账号")
            response.accounts = dependencies.hosting.accounts.accounts.map(Self.snapshot)
            return response
        case .prList:
            let context = try await hostedContext(request, dependencies)
            let list = try await hostingCall { try await context.client.openPullRequests(owner: context.owner, name: context.name) }
            var response = ControlResponse.success(id: request.id, message: "\(context.owner)/\(context.name) 有 \(list.count) 个打开的 PR")
            response.pullRequests = list.map { Self.snapshot($0, includeBody: false) }
            return response
        case .prView:
            guard let number = request.number else {
                throw ControlFailure(code: ControlFailureCode.invalidRequest, message: "缺少 PR 编号：pr view <编号>")
            }
            let context = try await hostedContext(request, dependencies)
            let pr = try await hostingCall { try await context.client.pullRequest(owner: context.owner, name: context.name, number: number) }
            var response = ControlResponse.success(id: request.id, message: "#\(number) \(pr.title)")
            response.pullRequest = Self.snapshot(pr, includeBody: true)
            return response
        case .prCreate:
            return try await createPullRequest(request, dependencies)
        case .ciStatus:
            return try await ciStatus(request, dependencies)
        case .draftMessage:
            return try await draftMessage(request, dependencies)
        case .reveal:
            return try await reveal(request, dependencies)
        case .review:
            return try await review(request, dependencies)
        case .cleanupScan:
            return try await cleanupScan(request, dependencies)
        case .cleanupApply:
            return try await cleanupApply(request, dependencies)
        case .cleanupLog:
            return try cleanupLog(request, dependencies)
        case .cleanupUndo:
            return try await cleanupUndo(request, dependencies)
        }
    }

    // MARK: - 仓库

    func repository(_ request: ControlRequest, _ dependencies: Dependencies) throws(ControlFailure) -> ManagedRepositoryResolver.Candidate {
        let candidates = dependencies.library.items.map {
            ManagedRepositoryResolver.Candidate(path: $0.path, name: $0.name, alias: $0.alias)
        }
        let repository = try ManagedRepositoryResolver.resolve(request.repository, in: candidates)
        if request.action.writesRepository, dependencies.access.isReadOnly(repository.path) {
            throw ControlFailure(
                code: ControlProtocol.repositoryReadOnlyCode,
                message: "\(repository.path) 处于只读模式：请在 uGit 助手面板中关闭「只读」后重试"
            )
        }
        return repository
    }

    private func repositorySnapshots(_ dependencies: Dependencies) -> [ControlRepositorySnapshot] {
        let open = Set(dependencies.openRepositories().map(RepositoryAccess.normalized))
        var groupByPath: [String: String] = [:]
        for group in dependencies.library.groups {
            for entry in group.items { groupByPath[entry.item.path] = group.label }
        }
        return dependencies.library.items.map { item in
            var worktreeOf: String?
            if let common = item.commonDirectory, let git = item.gitDirectory, common != git { worktreeOf = common }
            return ControlRepositorySnapshot(
                path: item.path,
                name: item.name,
                alias: item.alias,
                group: groupByPath[item.path],
                remoteURL: item.remoteURL,
                worktreeOf: worktreeOf,
                readOnly: dependencies.access.isReadOnly(item.path),
                open: open.contains(RepositoryAccess.normalized(item.path))
            )
        }
    }

    // MARK: - 托管

    private struct HostedContext {
        var client: any HostingClient
        var owner: String
        var name: String
        var account: HostingAccount
        /// 托管仓库对应的本地 remote 名。
        var remoteName: String
    }

    private func hostedContext(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> HostedContext {
        let repository = try repository(request, dependencies)
        let root = URL(fileURLWithPath: repository.path, isDirectory: true)
        let remotes = try await dependencies.environment.client.remotes(in: root)
        guard let target = HostedRepositoryResolver.resolve(remotes: remotes, accounts: dependencies.hosting.accounts.accounts) else {
            throw ControlFailure(code: "remote_not_found", message: "\(repository.path) 没有可识别的 GitHub / Gitea 远端")
        }
        let account: HostingAccount
        switch target.match {
        case .account(let match):
            account = match
        case .candidates(let candidates):
            var found: HostingAccount?
            for candidate in candidates {
                let client = dependencies.hosting.client(for: candidate)
                if (try? await client.repository(owner: target.owner, name: target.name)) != nil {
                    found = candidate
                    break
                }
            }
            guard let found else {
                throw ControlFailure(code: "account_not_found", message: "\(target.hostLabel) 上已登录的账号均无法访问 \(target.owner)/\(target.name)")
            }
            account = found
        case .none:
            throw ControlFailure(code: "account_not_found", message: "还没有在 uGit 中登录 \(target.hostLabel) 的账号：请在「设置 › 账号」中登录")
        }
        return HostedContext(client: dependencies.hosting.client(for: account), owner: target.owner, name: target.name,
                             account: account, remoteName: target.remoteName)
    }

    private func hostingCall<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let failure as ControlFailure {
            throw failure
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw ControlFailure(code: "hosting_failed", message: HostingErrorPresentation.message(for: error))
        }
    }

    private func createPullRequest(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> ControlResponse {
        guard let title = request.title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
            throw ControlFailure(code: ControlFailureCode.invalidRequest, message: "缺少 PR 标题：--title")
        }
        let repository = try repository(request, dependencies)
        let root = URL(fileURLWithPath: repository.path, isDirectory: true)
        let context = try await hostedContext(request, dependencies)
        var head = request.head
        if head?.isEmpty ?? true {
            head = try await dependencies.environment.client.currentBranch(in: root)
        }
        guard let head, !head.isEmpty else {
            throw ControlFailure(code: ControlFailureCode.invalidRequest, message: "当前处于分离头指针，请用 --head 指定源分支")
        }
        var base = request.base ?? ""
        if base.isEmpty {
            let detail = try await hostingCall { try await context.client.repository(owner: context.owner, name: context.name) }
            base = detail.defaultBranch
        }
        // 源分支在远端上没有目标分支之外的提交：没东西可合并（GitHub 会拒，Gitea 会建出空 PR）。本地缺跟踪分支时比不了，交给平台。
        let ahead = await PullRequestBranchDiff.commitsAhead(
            headRef: PullRequestBranchDiff.remoteRef(context.remoteName, head),
            baseRef: PullRequestBranchDiff.remoteRef(context.remoteName, base),
            client: dependencies.environment.client, repository: root)
        if ahead == 0 {
            throw ControlFailure(code: "no_changes", message: PullRequestBranchDiff.noChangesMessage(head: head, base: base))
        }
        let pr = try await hostingCall {
            try await context.client.createPullRequest(
                owner: context.owner, name: context.name,
                CreatePullRequestRequest(base: base, head: head, title: title, body: request.body ?? "", isDraft: request.draft ?? false))
        }
        var response = ControlResponse.success(id: request.id, message: "已创建 PR #\(pr.number)：\(pr.htmlURL?.absoluteString ?? "")")
        response.pullRequest = Self.snapshot(pr, includeBody: true)
        return response
    }

    private func ciStatus(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> ControlResponse {
        let repository = try repository(request, dependencies)
        let root = URL(fileURLWithPath: repository.path, isDirectory: true)
        var ref = request.ref ?? ""
        if ref.isEmpty {
            ref = try await dependencies.environment.client.currentBranch(in: root) ?? "HEAD"
        }
        if ref == "HEAD" {
            ref = try await dependencies.environment.client.runner.run(["rev-parse", "HEAD"], in: root, options: .readOnly).trimmedStdout
        }
        let context = try await hostedContext(request, dependencies)
        let summary = try await hostingCall { try await context.client.commitStatus(owner: context.owner, name: context.name, ref: ref) }
        let status = ControlCIStatus(
            ref: ref,
            state: summary?.state.rawValue ?? "none",
            checks: (summary?.checks ?? []).map {
                ControlCIStatus.Check(name: $0.name, state: $0.state.rawValue, description: $0.description, url: $0.targetURL?.absoluteString)
            }
        )
        var response = ControlResponse.success(id: request.id, message: "\(ref) 的 CI：\(status.state)")
        response.ciStatus = status
        return response
    }

    // MARK: - 提交信息 / 审阅

    private func draftMessage(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> ControlResponse {
        let repository = try repository(request, dependencies)
        let root = URL(fileURLWithPath: repository.path, isDirectory: true)
        let configuration: AIConfiguration
        do {
            configuration = try dependencies.ai.configuration()
        } catch {
            throw ControlFailure(code: "ai_not_configured", message: error.description)
        }
        let client = dependencies.environment.client
        let diff: String
        if let paths = request.paths, !paths.isEmpty {
            let relative = try paths.map { (path) throws(ControlFailure) in try ManagedRepositoryResolver.relativePath(path, inRepository: repository.path) }
            diff = CommitMessageGenerator.truncated(String(decoding: try await client.rawCommitPreview(addingPaths: relative, in: root), as: UTF8.self))
        } else {
            diff = try await CommitMessageGenerator.stagedDiff(client: client, repository: root, amend: request.amend ?? false)
        }
        do {
            let message = try await dependencies.generator.generate(diff: diff, configuration: configuration, customPrompt: dependencies.ai.commitPrompt)
            var response = ControlResponse.success(id: request.id, message: message.title)
            response.commitMessage = ControlCommitMessage(title: message.title, description: message.description)
            return response
        } catch let error as CommitMessageGenerationError {
            throw ControlFailure(code: error == .emptyDiff ? "nothing_to_commit" : "ai_failed", message: error.description)
        }
    }

    private func reveal(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> ControlResponse {
        let repository = try repository(request, dependencies)
        let root = URL(fileURLWithPath: repository.path, isDirectory: true)
        var target = ControlRevealTarget(repositoryPath: repository.path)
        if let ref = request.ref, !ref.isEmpty {
            do {
                target.commit = try await dependencies.environment.client.runner.run(
                    ["rev-parse", "--verify", "--quiet", "--end-of-options", "\(ref)^{commit}"], in: root, options: .readOnly).trimmedStdout
            } catch {
                throw ControlFailure(code: "commit_not_found", message: "\(repository.path) 里找不到提交 \(ref)")
            }
        }
        if let path = request.path, !path.isEmpty {
            target.file = try ManagedRepositoryResolver.relativePath(path, inRepository: repository.path)
        }
        dependencies.reveal(target)
        return .success(id: request.id, message: "已在 uGit 里打开 \(repository.path)")
    }

    private func review(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> ControlResponse {
        guard let summary = request.summary?.trimmingCharacters(in: .whitespacesAndNewlines), !summary.isEmpty else {
            throw ControlFailure(code: ControlFailureCode.invalidRequest, message: "缺少提交标题：--summary（可以先用 draft-message 生成）")
        }
        let repository = try repository(request, dependencies)
        let root = URL(fileURLWithPath: repository.path, isDirectory: true)
        let paths = try (request.paths ?? []).map { (path) throws(ControlFailure) in
            try ManagedRepositoryResolver.relativePath(path, inRepository: repository.path)
        }
        if let existing = dependencies.reviews.pending(forRepository: repository.path) {
            throw ControlFailure(code: "review_pending", message: "该仓库已有一个等待用户确认的审阅（「\(existing.summary)」），请等待其结束")
        }
        let diff = String(decoding: try await dependencies.environment.client.rawCommitPreview(addingPaths: paths, in: root), as: UTF8.self)
        guard !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ControlFailure(code: "nothing_to_commit", message: "没有可提交的改动：暂存区为空，--path 指定的路径也没有改动")
        }
        let title = dependencies.library.item(forPath: repository.path)?.title ?? repository.name
        let pending = ReviewCenter.Request(
            id: UUID(), repositoryPath: repository.path, repositoryTitle: title, summary: summary,
            description: request.description ?? "", paths: paths, diff: diff, createdAt: Date())
        let seconds = min(max(request.timeout ?? 900, 1), 3600)
        let outcome = await dependencies.reviews.submit(pending, timeout: .seconds(seconds))
        var response: ControlResponse
        switch outcome {
        case .committed(let sha, let finalSummary, let finalDescription):
            response = .success(id: request.id, message: "用户已确认，已提交 \(sha.prefix(7))", code: "committed")
            response.review = ControlReviewResult(id: pending.id.uuidString, decision: "committed", commit: sha,
                                                  summary: finalSummary, description: finalDescription)
        case .rejected:
            response = .failure(id: request.id, code: "review_rejected", message: "用户拒绝了本次提交，未提交任何内容")
            response.review = ControlReviewResult(id: pending.id.uuidString, decision: "rejected")
        case .withdrawn:
            response = .failure(id: request.id, code: "review_timeout", message: "用户未在 \(seconds) 秒内确认，审阅已撤回，未提交任何内容")
            response.review = ControlReviewResult(id: pending.id.uuidString, decision: "withdrawn")
        }
        return response
    }

    // MARK: - 快照

    func appInfo(_ dependencies: Dependencies) -> ControlAppInfo {
        let info = Bundle.main.infoDictionary
        return ControlAppInfo(
            name: "uGit",
            version: info?["CFBundleShortVersionString"] as? String ?? "",
            build: info?["CFBundleVersion"] as? String ?? "",
            socket: ControlProtocol.socketURL.path,
            controlEnabled: settings.isEnabled,
            writesEnabled: settings.allowMutations,
            openRepositories: dependencies.openRepositories(),
            capabilities: [ControlCleanup.requireReviewCapability]
        )
    }

    static func snapshot(_ account: HostingAccount) -> ControlAccountSnapshot {
        ControlAccountSnapshot(
            platform: account.platform.rawValue,
            login: account.login,
            name: account.name,
            endpoint: account.endpoint.endpointString,
            web: account.endpoint.webURL.absoluteString,
            needsReauthentication: account.token.isEmpty
        )
    }

    static func snapshot(_ pr: HostingPullRequest, includeBody: Bool) -> ControlPullRequestSnapshot {
        ControlPullRequestSnapshot(
            number: pr.number,
            title: pr.title,
            body: includeBody ? pr.body : nil,
            state: pr.state.rawValue,
            draft: pr.isDraft,
            author: pr.author?.login,
            head: pr.head.ref,
            base: pr.base.ref,
            url: pr.htmlURL?.absoluteString,
            updatedAt: pr.updatedAt.map { ISO8601DateFormatter().string(from: $0) }
        )
    }
}

/// `reveal` 要在窗口里定位的东西。
nonisolated struct ControlRevealTarget: Equatable, Sendable {
    var repositoryPath: String
    /// 完整 sha：切到历史页并选中。
    var commit: String?
    /// 相对仓库根的路径：没给提交时在更改页选中它，给了提交时在提交详情里选中它。
    var file: String?
}
