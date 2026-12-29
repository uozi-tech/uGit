import AgentKit
import AgentRuntime
import Foundation
import GitKit
import Observation
import SwiftData
import AgentProviders

/// 一个窗口里的内置助手（计划 §6.1）：`AgentRuntimeSession` + 审批队列 + 聊天记录。
///
/// - **scope id = 仓库**：会话按仓库路径分开存（`AgentChatStore.scopeID(for:)`），换仓库就换一套历史；
///   回到原仓库时接着上次的会话。
/// - 会话在「仓库 / 模型服务（含端点与 API Key）/ 模型 / 只读模式」任一变化时重建，聊天记录从库里接续。
///   `desiredKey` 是给面板 `onChange` 用的触发信号；真正要不要重建看 `SessionIdentity`（改名、排序不算）。
/// - system prompt 每一步重建（`makeStep()`）：当前分支、改动概况、正在看的页与选中的文件 / 提交。
@Observable
final class AssistantModel {
    let hub: AgentHub
    let approvals = AgentApprovalQueue()
    let store: AgentChatStore

    /// 面板开着没有（窗口内可开关的右侧栏）。
    var isPresented = false
    private(set) var session: AgentRuntimeSession<GitAgentContext>?
    /// 会话建不起来的原因（没配模型、没打开仓库……），面板上显示。
    private(set) var unavailableReason: String?

    /// 当前页（由窗口接上，system prompt 用）。
    @ObservationIgnored var currentSection: () -> WorkspaceSection = { .changes }
    @ObservationIgnored private(set) weak var repository: RepositoryModel?
    /// 当前会话（或「建不起来」的结论）是按什么得出的；nil = 没有仓库。
    @ObservationIgnored private var built: SessionIdentity?
    @ObservationIgnored private var hasBuilt = false

    /// 决定会话内容的那些东西。只放影响请求的字段：给服务改名、调顺序不该打断正在跑的一轮。
    private struct SessionIdentity: Equatable {
        var path: String
        var readOnly: Bool
        var providerID: UUID?
        var endpoint: ProviderEndpoint?
        var model: String?
        var apiKey: String?
        /// 配置不全时的原因（此时上面四项为 nil）。
        var unavailable: AIConfigurationError?
    }

    init(hub: AgentHub) {
        self.hub = hub
        store = AgentChatStore(context: hub.chats.mainContext)
    }

    var scopeID: UUID? {
        repository.map { AgentChatStore.scopeID(for: RepositoryAccess.normalized($0.root.path)) }
    }

    /// 「会话可能要重建」的信号（面板 `onChange` 盯着它）：仓库、服务及其端点、模型、只读开关，
    /// 以及 Key 的版本号——Key 在钥匙串里、不在快照中，补填 / 更换之后只有版本号会变。
    var desiredKey: String {
        guard let repository else { return "none" }
        let provider = hub.ai.activeProvider
        return [repository.root.path, provider?.id.uuidString ?? "-", provider.map { "\($0.kind)" } ?? "-", provider?.baseURL ?? "-",
                hub.ai.activeModel, String(isReadOnly), String(hub.ai.credentialRevision)].joined(separator: "|")
    }

    var isReadOnly: Bool {
        get { repository.map { hub.access.isReadOnly($0.root.path) } ?? false }
        set {
            guard let repository else { return }
            hub.access.setReadOnly(newValue, for: repository.root.path)
            ensureSession()
        }
    }

    // MARK: - 生命周期

    func repositoryDidChange(_ repository: RepositoryModel?) {
        self.repository = repository
        ensureSession()
    }

    /// 需要时重建会话（面板出现、设置里换了模型 / Key / 端点、切了只读）。配置没变就什么都不做，
    /// 正在跑的一轮不受打扰。
    func ensureSession() {
        var identity: SessionIdentity?
        var resolved: AIConfiguration?
        if let repository {
            var next = SessionIdentity(path: repository.root.path, readOnly: hub.access.isReadOnly(repository.root.path))
            do {
                let configuration = try hub.ai.configuration()
                next.providerID = configuration.provider.id
                next.endpoint = configuration.provider.endpoint
                next.model = configuration.model
                next.apiKey = configuration.apiKey
                resolved = configuration
            } catch {
                next.unavailable = error
            }
            identity = next
        }
        guard !hasBuilt || identity != built else { return }
        hasBuilt = true
        built = identity
        session?.cancel()
        approvals.denyPending()
        session = nil
        guard let repository, let identity else {
            unavailableReason = String(localized: "先打开一个仓库")
            return
        }
        guard let configuration = resolved else {
            unavailableReason = identity.unavailable?.description
            return
        }
        unavailableReason = nil
        let readOnly = identity.readOnly
        let bridge = AgentRepositoryBridge(repository: repository, hosting: hub.hosting)
        let environment = AgentTurnEnvironment<GitAgentContext> { [weak self] in
            await MainActor.run {
                self?.makeStep(bridge: bridge) ?? AgentTurnStep(
                    systemPrompt: "",
                    toolContext: GitAgentContext(root: repository.root, client: repository.client, readOnly: true, bridge: bridge))
            }
        }
        let session = AgentRuntimeSession<GitAgentContext>(
            // 外面套一层出站预算：同一轮里连续读大 diff 时，较早的工具结果折叠后再发（见 `AssistantContextBudget`）。
            provider: BudgetedLLMProvider(base: hub.makeProvider(configuration)),
            model: configuration.model,
            tools: AgentToolRegistry(tools: GitAgentTools.all(readOnly: readOnly)),
            environment: environment,
            approvalGate: InteractiveApprovalGate(presenter: approvals.presenter),
            approvalPolicy: GitApprovalPolicy(readOnly: readOnly),
            auditLog: hub.auditLog
        )
        // 思考深度每次请求现取（输入区改了档位，下一次请求就生效，不必重建会话）。
        let ai = hub.ai
        session.reasoningProvider = { [weak ai] in ai?.reasoningRequest(for: configuration) }
        let scope = scopeID
        let store = store
        // 记录闭包连同库容器一起持有：`AgentChatStore` 只拿着 context，容器先释放的话 SwiftData 直接 trap
        //（会话的最后一轮可能在窗口关掉之后才落库）。
        let chats = hub.chats
        session.recorder = { message, display in
            withExtendedLifetime(chats) { store.record(message, display: display, scopeID: scope) }
        }
        if let restored = store.reopenCurrent(scopeID: scope) {
            session.restore(messages: restored.messages, displayOverrides: restored.displayOverrides)
        }
        self.session = session
    }

    func newChat() {
        session?.reset()
        store.startNewChat()
    }

    func load(_ chat: ChatSession) {
        let restored = store.load(chat)
        session?.restore(messages: restored.messages, displayOverrides: restored.displayOverrides)
    }

    func delete(_ chat: ChatSession) {
        let wasCurrent = store.currentSession?.id == chat.id
        store.delete(chat)
        if wasCurrent { session?.reset() }
    }

    // MARK: - 发消息

    /// 打开面板并发一条消息（`display` 是气泡里显示的短文案）。忙碌时排到这一轮之后。
    func ask(_ prompt: String, display: String? = nil) {
        isPresented = true
        ensureSession()
        guard let session else { return }
        Task { await session.submit(prompt, displayAs: display) }
    }

    /// 「把选中 diff 发给助手」：更改页选中文件的完整 diff。
    func askAboutSelectedDiff() {
        guard let repository, let item = repository.changes.selectedItem else { return }
        let client = repository.client
        let root = repository.root
        Task { [weak self, weak repository] in
            let data = (try? await client.rawDiff(in: root, target: item.diffTarget, paths: item.diffPaths)) ?? Data()
            // 等 diff 的时候换了仓库：这段改动不属于现在的对话，不发。
            guard let self, let repository, self.repository === repository, !data.isEmpty else { return }
            let prompt = """
            请帮我看看这段改动（\(item.path)，\(item.section.title)）：有什么问题、能怎么改进？

            ```diff
            \(Self.promptDiff(data))
            ```
            """
            self.ask(prompt, display: String(localized: "看看 \(item.path) 的改动"))
        }
    }

    /// 贴进提问里的 diff 最多这么多字符。
    nonisolated static let promptDiffLimit = 20_000

    /// 贴进提问里的 diff：先按字节截（一个字符最多 4 字节）再解码、数到 `limit` 个字符为止。
    /// 这段跑在主线程上，不能把几十 MB 的 diff 整段解码再数一遍字符。
    nonisolated static func promptDiff(_ data: Data, limit: Int = promptDiffLimit) -> String {
        // 字节数不超过上限，字符数就一定不超过。
        guard data.count > limit else { return String(decoding: data, as: UTF8.self) }
        let window = limit * 4
        let head = String(decoding: data.prefix(window), as: UTF8.self)
        let cut = head.index(head.startIndex, offsetBy: limit, limitedBy: head.endIndex) ?? head.endIndex
        if cut == head.endIndex, data.count <= window { return head }
        return String(head[..<cut]) + "\n…（diff 过长已截断：只保留前 \(limit) 个字符，原 \(data.count) 字节）"
    }

    /// 历史页：问选中的提交。
    func askAboutSelectedCommit() {
        guard let repository, let commit = repository.history.selectedCommit else { return }
        ask(String(localized: "请解释提交 \(commit.sha) 做了什么、有没有风险（先用 show_commit / git_diff 查看）。"),
            display: String(localized: "解释提交 \(String(commit.sha.prefix(7)))"))
    }

    // MARK: - 每一步

    func makeStep(bridge: AgentRepositoryBridge) -> AgentTurnStep<GitAgentContext>? {
        guard let repository else { return nil }
        let readOnly = hub.access.isReadOnly(repository.root.path)
        let context = GitAgentContext(root: repository.root, client: repository.client, readOnly: readOnly, bridge: bridge)
        return AgentTurnStep(systemPrompt: AssistantPrompt.build(snapshot(of: repository, readOnly: readOnly)), toolContext: context)
    }

    func snapshot(of repository: RepositoryModel, readOnly: Bool) -> AssistantPrompt.Snapshot {
        let counts = Dictionary(grouping: repository.changes.sections, by: \.kind).mapValues { $0.reduce(0) { $0 + $1.items.count } }
        let branch = repository.status?.branch
        let section = currentSection()
        var selectedFile: String?
        var selectedCommit: String?
        switch section {
        case .changes:
            selectedFile = repository.changes.selectedItem.map { "\($0.path)（\($0.section.title)）" }
        case .history:
            if let commit = repository.history.selectedCommit {
                selectedCommit = "\(commit.sha.prefix(10)) \(commit.subject)"
            }
            selectedFile = repository.history.selectedFilePath
        default:
            break
        }
        return AssistantPrompt.Snapshot(
            repositoryPath: repository.root.path,
            repositoryTitle: repository.name,
            branch: repository.currentBranchName,
            upstream: branch?.upstream,
            ahead: branch?.aheadBehind?.ahead ?? 0,
            behind: branch?.aheadBehind?.behind ?? 0,
            operation: repository.operationState?.displayName,
            staged: counts[.staged] ?? 0,
            unstaged: counts[.unstaged] ?? 0,
            untracked: counts[.untracked] ?? 0,
            conflicted: counts[.conflicted] ?? 0,
            section: section.title,
            selectedFile: selectedFile,
            selectedCommit: selectedCommit,
            readOnly: readOnly,
            today: Self.today()
        )
    }

    /// 本地时区的今天（`2026-11-18`）：模型自己不知道日期，「最近一周」这类问题要靠它换算。
    nonisolated static func today(_ date: Date = .now, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}
