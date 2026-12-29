import AgentKit
import AgentRuntime
import CommitMessageKit
import HostingKit
import Foundation
import GitKit

/// 工具跑起来时的环境：仓库根、git 客户端、只读开关，以及回到 App 状态的桥（刷新、回填编辑区、
/// 带凭据的网络操作、托管 API）。每一步由 `AssistantModel.makeStep()` 现取。
nonisolated struct GitAgentContext: Sendable {
    var root: URL
    var client: GitClient
    var readOnly: Bool
    var bridge: AgentRepositoryBridge
}

/// 工具回到 App 状态的入口（MainActor）。仓库关了（模型释放）时一律报错，不碰别的仓库。
@MainActor
final class AgentRepositoryBridge: Sendable {
    private weak var repository: RepositoryModel?
    private let hosting: HostingServices?

    init(repository: RepositoryModel, hosting: HostingServices?) {
        self.repository = repository
        self.hosting = hosting
    }

    enum NetworkOperation: Sendable {
        case fetch
        case pull
        case push(force: Bool)
    }

    private func requireRepository() throws -> RepositoryModel {
        guard let repository else { throw AgentToolFailure(String(localized: "仓库已经关闭")) }
        return repository
    }

    /// 写操作之后让界面立刻刷新。
    func refresh() {
        repository?.refreshAfterWrite()
    }

    /// 进行中的操作（合并 / 变基 / 拣选 / 还原）；没有或仓库已关时为 nil。
    func operationInProgress() -> String? {
        repository?.operationState?.displayName
    }

    /// 写操作：占用仓库的 `activity`（状态栏、与界面操作互斥、⌘Q 退出确认计入），见 `RepositoryModel.performExternal`。
    func write<T: Sendable>(_ title: String, _ body: @escaping @Sendable () async throws -> T) async throws -> T {
        let repository = try requireRepository()
        do {
            return try await repository.performExternal(title) { try await body() }
        } catch let busy as ExternalWriteBusy {
            throw AgentToolFailure(busy.description)
        }
    }

    /// 回填提交编辑区（可编辑，不提交）：经 `CommitDraft` 写入，和用户自己敲的一样按仓库持久化成草稿。
    func fillCommitMessage(summary: String, description: String) throws {
        try requireRepository().changes.draft.fillGenerated(summary: summary, body: description)
    }

    func draftCommitMessage(amend: Bool) async throws -> (String, String?) {
        let repository = try requireRepository()
        guard let ai = repository.ai else { throw AgentToolFailure(AIConfigurationError.noProvider.description) }
        let configuration: AIConfiguration
        do {
            configuration = try ai.configuration()
        } catch {
            throw AgentToolFailure(error.description)
        }
        let diff = try await CommitMessageGenerator.stagedDiff(client: repository.client, repository: repository.root, amend: amend)
        do {
            let message = try await repository.commitMessageGenerator.generate(diff: diff, configuration: configuration, customPrompt: ai.commitPrompt)
            return (message.title, message.description)
        } catch let error as CommitMessageGenerationError {
            throw AgentToolFailure(error.description)
        }
    }

    /// 带凭据的网络操作（askpass → 账号 / 钥匙串 / 弹窗），同 UI 里的获取 / 拉取 / 推送。
    func network(_ operation: NetworkOperation) async throws -> String {
        let repository = try requireRepository()
        let client = repository.client
        let root = repository.root
        switch operation {
        case .fetch:
            try await repository.withCredentials { options in
                try await client.fetch(remote: nil, options: options, in: root)
            }
            return String(localized: "已获取所有 remote")
        case .pull:
            guard let target = repository.upstreamTarget else { throw AgentToolFailure(String(localized: "当前分支没有上游，无法拉取")) }
            let outcome = try await repository.withCredentials { options in
                try await client.pull(remote: target.remote, branch: target.branch, options: options, in: root)
            }
            // 给模型看得懂的结果（原来是 Swift 枚举的调试输出 `conflicts(["a.txt"])`）。
            switch outcome {
            case .completed:
                return String(localized: "已拉取 \(target.remote)/\(target.branch)")
            case .conflicts(let files):
                return String(localized: "拉取 \(target.remote)/\(target.branch) 后有冲突，需要解决：") + "\n" + files.joined(separator: "\n")
            }
        case .push(let force):
            guard let branch = repository.currentBranchName else { throw AgentToolFailure(String(localized: "处于分离头指针，无法推送")) }
            let remote = repository.upstreamTarget?.remote ?? repository.remotes.first?.name
            guard let remote else { throw AgentToolFailure(String(localized: "没有 remote，无法推送")) }
            let needsUpstream = repository.upstreamTarget == nil
            try await repository.withCredentials { options in
                try await client.push(remote: remote, localBranch: branch, setUpstream: needsUpstream, force: force, options: options, in: root)
            }
            return String(localized: "已推送 \(branch) 到 \(remote)")
        }
    }

    /// 托管平台：当前仓库的 open PR / 某个 ref 的 CI。
    func pullRequests() async throws -> String {
        let model = try hostingModel()
        guard let context = model.context else { throw AgentToolFailure(hostingUnavailable(model)) }
        let client = model.services.client(for: context.account)
        let list = try await client.openPullRequests(owner: context.owner, name: context.name)
        if list.isEmpty { return String(localized: "\(context.owner)/\(context.name) 没有打开的 PR") }
        return list.map { "#\($0.number) \($0.title)  [\($0.head.ref) → \($0.base.ref)]\($0.isDraft ? " draft" : "")  \($0.htmlURL?.absoluteString ?? "")" }
            .joined(separator: "\n")
    }

    func ciStatus(ref: String?) async throws -> String {
        let repository = try requireRepository()
        let model = try hostingModel()
        guard let context = model.context else { throw AgentToolFailure(hostingUnavailable(model)) }
        let resolved = ref ?? repository.currentBranchName ?? repository.status?.branch.oid ?? "HEAD"
        let client = model.services.client(for: context.account)
        guard let summary = try await client.commitStatus(owner: context.owner, name: context.name, ref: resolved) else {
            return String(localized: "\(resolved) 没有任何 CI 检查")
        }
        let lines = summary.checks.map { "- \($0.name): \($0.state.rawValue)\($0.description.isEmpty ? "" : " — \($0.description)")" }
        return (["\(resolved): \(summary.state.rawValue)"] + lines).joined(separator: "\n")
    }

    /// 起草 PR（M6）：标题 / 正文由调用方给，或按当前分支相对目标分支的提交与 diff 用 AI 生成；填进新建 PR 表单并切到 PR 页。
    /// 不创建 PR——表单里由用户确认。
    func draftPullRequest(base: String?, title: String?, body: String?) async throws -> String {
        let repository = try requireRepository()
        let model = try hostingModel()
        guard let context = model.context else { throw AgentToolFailure(hostingUnavailable(model)) }
        guard let branch = repository.currentBranchName else {
            throw AgentToolFailure(String(localized: "处于分离头指针，先切到要提 PR 的分支"))
        }
        let baseName = base.map { $0.trimmingCharacters(in: .whitespaces) }.flatMap { $0.isEmpty ? nil : $0 } ?? model.defaultBranch
        guard baseName != branch else { throw AgentToolFailure(String(localized: "目标分支和当前分支相同：\(branch)")) }
        let remoteName = context.target.remoteName
        let baseRef: String
        if repository.branches.contains(where: { $0.kind == .remote(remoteName) && $0.name == baseName }) {
            baseRef = "\(remoteName)/\(baseName)"
        } else if repository.branches.contains(where: { $0.kind == .local && $0.name == baseName }) {
            baseRef = baseName
        } else {
            throw AgentToolFailure(String(localized: "找不到目标分支 \(baseName)（本地和 \(remoteName) 上都没有，先获取一下）"))
        }
        let range = try await PullRequestDraftInput.collect(client: repository.client, root: repository.root, baseRef: baseRef)
        guard !range.commits.isEmpty else {
            throw AgentToolFailure(String(localized: "\(branch) 相对 \(baseRef) 没有新的提交，没有可以提的 PR"))
        }

        var draftTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        var draftBody = body ?? ""
        if draftTitle.isEmpty {
            guard let ai = repository.ai else { throw AgentToolFailure(AIConfigurationError.noProvider.description) }
            let configuration: AIConfiguration
            do {
                configuration = try ai.configuration()
            } catch {
                throw AgentToolFailure(error.description)
            }
            do {
                let message = try await repository.commitMessageGenerator.generate(
                    diff: range.text, configuration: configuration, customPrompt: PullRequestDraftInput.prompt)
                draftTitle = message.title
                draftBody = message.description ?? ""
            } catch let error as CommitMessageGenerationError {
                throw AgentToolFailure(error.description)
            }
        }
        model.pullRequestDraft = RepositoryHostingModel.PullRequestDraft(base: baseName, title: draftTitle, body: draftBody)
        repository.onRequestSection?(.pullRequests)
        var reply = String(localized: "已填进新建 PR 表单（\(branch) → \(baseName)，\(range.commits.count) 个提交；用户在表单里确认后才会创建）：")
        reply += "\n\(draftTitle)" + (draftBody.isEmpty ? "" : "\n\n\(draftBody)")
        if repository.status?.branch.upstream == nil {
            reply += "\n" + String(localized: "注意：\(branch) 还没推送到远端，表单会提示先推送。")
        }
        return reply
    }

    private func hostingModel() throws -> RepositoryHostingModel {
        let repository = try requireRepository()
        guard let hosting else { throw AgentToolFailure(String(localized: "托管平台不可用")) }
        return hosting.model(for: repository)
    }

    private func hostingUnavailable(_ model: RepositoryHostingModel) -> String {
        switch model.resolution {
        case .loading: String(localized: "还在识别这个仓库的托管平台，稍后再试")
        default: String(localized: "这个仓库没有对应的已登录 GitHub / Gitea 账号")
        }
    }
}

/// 工具执行失败：作为 `isError` 的结果交回模型。
nonisolated struct AgentToolFailure: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}
