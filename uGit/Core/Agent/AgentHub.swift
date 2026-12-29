import AgentKit
import AgentProviders
import AgentRuntime
import Foundation
import SwiftData

/// 窗口要用的 M5 共享服务：AI provider、仓库级只读、外部审阅、助手会话记录。全 App 一份。
@MainActor
final class AgentHub {
    let ai: AIServices
    let access: RepositoryAccess
    let reviews: ReviewCenter
    /// 命令行 `cleanup-apply` 推来的清理审阅（App 里接上；测试里可以不给）。
    var cleanups: CleanupCenter?
    let hosting: HostingServices?
    /// 助手聊天记录的库（AgentKit 的 `ChatSession` / `ChatMessageRecord`），只存本机。
    let chats: ModelContainer
    /// 造模型服务（测试换成脚本化的假实现）。
    var makeProvider: (AIConfiguration) -> any AgentLLMProvider = { configuration in
        AgentLLMProviders.make(endpoint: configuration.provider.endpoint, apiKey: configuration.apiKey ?? "")
    }
    /// 审计日志（JSONL，记录每次工具调用与审批）；测试里为 nil。
    let auditLog: AgentAuditLog?

    init(ai: AIServices, access: RepositoryAccess, reviews: ReviewCenter, hosting: HostingServices?, chats: ModelContainer,
         auditLog: AgentAuditLog? = nil) {
        self.ai = ai
        self.access = access
        self.reviews = reviews
        self.hosting = hosting
        self.chats = chats
        self.auditLog = auditLog
    }

    static let chatSchema = Schema([ChatSession.self, ChatMessageRecord.self])

    /// `~/Library/Application Support/uGit/assistant.store`（不镜像 CloudKit）；打不开时退回内存库。
    static func makeChatContainer(inMemory: Bool) -> ModelContainer {
        if !inMemory, let directory = try? ProviderStoreContainer.applicationSupportDirectory(appDirectoryName: "uGit") {
            try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let configuration = ModelConfiguration("assistant", schema: chatSchema,
                                                   url: directory.appendingPathComponent("assistant.store"),
                                                   cloudKitDatabase: .none)
            if let container = try? ModelContainer(for: chatSchema, configurations: configuration) { return container }
        }
        let configuration = ModelConfiguration("assistant", schema: chatSchema, isStoredInMemoryOnly: true, cloudKitDatabase: .none)
        return try! ModelContainer(for: chatSchema, configurations: configuration)
    }

    static func auditLogURL() -> URL? {
        guard let directory = try? ProviderStoreContainer.applicationSupportDirectory(appDirectoryName: "uGit") else { return nil }
        return directory.appendingPathComponent("assistant-audit.jsonl")
    }
}

/// 内置助手的审批策略（在审批门之前预判；只作用于 `.ask` 的请求）：
/// - 只读模式：`run_git` 的只读命令放行，其余一律拒绝（写工具在只读模式下本来就不注册）；
/// - `run_git`：只读命令（`GitCommandRules.isReadOnly`，与工具执行时用的是同一个判定）直接放行，其余交给用户；
/// - 其它写工具：交给用户（审批卡可选「本会话允许」）。
nonisolated struct GitApprovalPolicy: AgentApprovalPolicy {
    let readOnly: Bool

    init(readOnly: Bool) {
        self.readOnly = readOnly
    }

    func evaluate(_ request: AgentApprovalRequest) async -> AgentApprovalVerdict {
        if request.toolName == "run_git" {
            let args = (try? GitAgentTools.strings(GitAgentTools.arguments(request.arguments), "args")) ?? []
            if GitCommandRules.isReadOnly(args) { return .allow(reason: AgentToolApproval.readOnlyReason) }
            if readOnly { return .deny(reason: "仓库处于只读模式，只能运行只读 git 命令") }
            return .askUser(note: String(localized: "不是只读命令，请确认后再运行"))
        }
        if readOnly { return .deny(reason: "仓库处于只读模式") }
        return .askUser(note: nil)
    }
}
