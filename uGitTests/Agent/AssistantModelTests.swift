import AgentKit
import AgentProviders
import AgentRuntime
import Foundation
import SwiftData
import Testing
import UDesignKit
@testable import uGit

/// 脚本化的模型服务：每次 `stream` 按顺序回放一步，记下收到的请求（system prompt、工具列表）。
nonisolated final class ScriptedAssistantProvider: AgentLLMProvider, @unchecked Sendable {
    private let lock = NSLock()
    private var steps: [[LLMEvent]]
    private var recorded: [AgentChatRequest] = []

    init(_ steps: [[LLMEvent]]) {
        self.steps = steps
    }

    var requests: [AgentChatRequest] { lock.withLock { recorded } }

    func stream(_ request: AgentChatRequest) -> AsyncThrowingStream<LLMEvent, Error> {
        let events: [LLMEvent] = lock.withLock {
            recorded.append(request)
            return steps.isEmpty ? [.text("(脚本用完)")] : steps.removeFirst()
        }
        return AsyncThrowingStream { continuation in
            for event in events { continuation.yield(event) }
            continuation.finish()
        }
    }
}

/// 内置助手（计划 §6.1）：scope id = 仓库、system prompt 每步重建、写工具经审批卡、只读开关重建会话。
/// 模型服务是脚本化的假实现，AI 配置在内存库、聊天记录在内存 SwiftData。
@Suite("内置助手")
@MainActor
struct AssistantModelTests {
    private struct Setup {
        let fixture: UIFixture
        let url: URL
        let hub: AgentHub
        let model: RepositoryModel
        let assistant: AssistantModel
    }

    private func makeSetup(provider: ScriptedAssistantProvider, configureAI: Bool = true) async throws -> Setup {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.git("config", "user.name", "uGit Tests", in: url)
        try await fixture.git("config", "user.email", "tests@ugit.invalid", in: url)
        try await fixture.git("config", "commit.gpgsign", "false", in: url)
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)

        let ai = AIServices.inMemory(defaults: fixture.defaults)
        if configureAI {
            let entry = try ai.add(ProviderDraft(name: "Stub", kind: .openai, baseURL: "https://llm.example.invalid/v1"), apiKey: "sk-test")
            ai.select(providerID: entry.id, model: "stub-model")
        }
        let environment = fixture.environment
        let hub = AgentHub(
            ai: ai,
            access: RepositoryAccess(defaults: fixture.defaults),
            reviews: ReviewCenter(client: { environment.client }),
            hosting: nil,
            chats: AgentHub.makeChatContainer(inMemory: true)
        )
        hub.makeProvider = { _ in provider }
        let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        let assistant = AssistantModel(hub: hub)
        assistant.currentSection = { .history }
        return Setup(fixture: fixture, url: url, hub: hub, model: model, assistant: assistant)
    }

    private func systemPrompt(_ request: AgentChatRequest?) -> String? {
        guard case .system(let text)? = request?.messages.first else { return nil }
        return text
    }

    @Test("没配模型：不建会话，给出去设置里配置的提示")
    func unavailableWithoutProvider() async throws {
        let setup = try await makeSetup(provider: ScriptedAssistantProvider([]), configureAI: false)
        defer { setup.model.stop() }
        setup.assistant.repositoryDidChange(setup.model)
        #expect(setup.assistant.session == nil)
        #expect(setup.assistant.unavailableReason?.contains("设置 › AI") == true)
        setup.assistant.repositoryDidChange(nil)
        #expect(setup.assistant.unavailableReason == "先打开一个仓库")
    }

    @Test("写工具弹审批卡，用户同意后才执行；system prompt 带仓库与当前页；记录按仓库分 scope")
    func commitThroughApproval() async throws {
        let provider = ScriptedAssistantProvider([
            [.toolCall(LLMToolCall(id: "c1", name: "commit", argumentsJSON: #"{"summary":"Add b","reason":"用户要求"}"#))],
            [.text("已提交。")],
        ])
        let setup = try await makeSetup(provider: provider)
        defer { setup.model.stop() }
        try "b\n".write(to: setup.url.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await setup.fixture.git("add", "b.txt", in: setup.url)

        setup.assistant.repositoryDidChange(setup.model)
        let session = try #require(setup.assistant.session)
        #expect(setup.assistant.scopeID == AgentChatStore.scopeID(for: RepositoryAccess.normalized(setup.url.path)))

        setup.assistant.ask("帮我提交")
        #expect(setup.assistant.isPresented)
        #expect(await UIProbe.waitUntil { setup.assistant.approvals.pending != nil })
        let pending = try #require(setup.assistant.approvals.pending)
        #expect(pending.request.toolName == "commit")
        #expect(pending.request.subject?.contains("Add b") == true)
        #expect(pending.request.reason == "用户要求")
        // 审批卡还挂着时什么都不能落地。
        #expect(try await setup.fixture.git("rev-list", "--count", "HEAD", in: setup.url) == "1")

        setup.assistant.approvals.decide(.granted, for: pending.id)
        #expect(await UIProbe.waitUntil { provider.requests.count == 2 && !session.isBusy })
        await session.waitUntilIdle()
        #expect(try await setup.fixture.git("log", "-1", "--format=%s", in: setup.url) == "Add b")

        let prompt = try #require(systemPrompt(provider.requests.first))
        #expect(prompt.contains(setup.url.path))
        #expect(prompt.contains("用户正在看：\(WorkspaceSection.history.title)"))
        #expect(!prompt.contains("只读模式"))
        #expect(provider.requests.first?.model == "stub-model")
        #expect(provider.requests.first?.tools.contains { $0.name == "commit" } == true)
        #expect(setup.assistant.store.sessions(scopeID: setup.assistant.scopeID).count == 1)
        #expect(setup.assistant.store.sessions(scopeID: AgentChatStore.scopeID(for: "/somewhere/else")).isEmpty)
    }

    @Test("输入区换模型：会话重建、记录接续；思考深度每次请求现取，改了下一次就生效（不重建会话）")
    func modelSwitchAndReasoning() async throws {
        let provider = ScriptedAssistantProvider([[.text("一")], [.text("二")], [.text("三")]])
        let setup = try await makeSetup(provider: provider)
        defer { setup.model.stop() }
        setup.assistant.repositoryDidChange(setup.model)
        let first = try #require(setup.assistant.session)

        setup.assistant.ask("第一句")
        #expect(await UIProbe.waitUntil { provider.requests.count == 1 && !first.isBusy })
        await first.waitUntilIdle()
        #expect(provider.requests[0].reasoning == nil, "stub-model 不支持思考深度：请求里不带")

        // 输入区的模型下拉换到 gpt-5（写回本地选择 → desiredKey 变了 → 面板 onChange 重建会话）。
        let providerID = try #require(setup.hub.ai.activeProvider?.id)
        AIModelMenu.select(UDModelPickerItem(id: AIModelMenu.itemID(providerID: providerID, model: "gpt-5"),
                                             groupID: providerID.uuidString, title: "gpt-5"), in: setup.hub.ai)
        setup.assistant.ensureSession()
        let second = try #require(setup.assistant.session)
        #expect(second !== first)
        #expect(second.messages.contains(.user("第一句")), "换模型后接着原来的对话")

        setup.hub.ai.setReasoningEffort(.medium)
        setup.assistant.ask("第二句")
        #expect(await UIProbe.waitUntil { provider.requests.count == 2 && !second.isBusy })
        await second.waitUntilIdle()
        #expect(provider.requests[1].model == "gpt-5")
        #expect(provider.requests[1].reasoning?.effort == .medium)

        setup.hub.ai.setReasoningEffort(nil)
        setup.assistant.ensureSession()
        #expect(setup.assistant.session === second, "改思考深度不重建会话")
        setup.assistant.ask("第三句")
        #expect(await UIProbe.waitUntil { provider.requests.count == 3 && !second.isBusy })
        await second.waitUntilIdle()
        #expect(provider.requests[2].reasoning == nil)
    }

    @Test("用户拒绝：工具不执行，结果交回模型")
    func deniedApproval() async throws {
        let provider = ScriptedAssistantProvider([
            [.toolCall(LLMToolCall(id: "c1", name: "create_branch", argumentsJSON: #"{"name":"topic"}"#))],
            [.text("好的，不建了。")],
        ])
        let setup = try await makeSetup(provider: provider)
        defer { setup.model.stop() }
        setup.assistant.repositoryDidChange(setup.model)
        let session = try #require(setup.assistant.session)
        setup.assistant.ask("建个分支")
        #expect(await UIProbe.waitUntil { setup.assistant.approvals.pending != nil })
        setup.assistant.approvals.decide(.denied, for: try #require(setup.assistant.approvals.pending).id)
        #expect(await UIProbe.waitUntil { provider.requests.count == 2 && !session.isBusy })
        await session.waitUntilIdle()
        #expect(try await setup.fixture.git("branch", "--list", "topic", in: setup.url).isEmpty)
        #expect(provider.requests.count == 2)
    }

    @Test("打开只读：会话重建，写工具从工具表里消失，system prompt 标明只读；开关记在仓库上")
    func readOnlyRebuildsSession() async throws {
        let provider = ScriptedAssistantProvider([[.text("ok")]])
        let setup = try await makeSetup(provider: provider)
        defer { setup.model.stop() }
        setup.assistant.repositoryDidChange(setup.model)
        let before = try #require(setup.assistant.session)

        setup.assistant.isReadOnly = true
        #expect(setup.hub.access.isReadOnly(setup.url.path))
        let after = try #require(setup.assistant.session)
        #expect(after !== before)

        setup.assistant.ask("看看状态")
        #expect(await UIProbe.waitUntil { !provider.requests.isEmpty })
        #expect(await UIProbe.waitUntil { !after.isBusy && after.messages.count >= 2 })
        await after.waitUntilIdle()
        let request = try #require(provider.requests.first)
        let names = Set(request.tools.map(\.name))
        #expect(names.contains("run_git"))
        #expect(!names.contains("commit"))
        #expect(!names.contains("push"))
        #expect(systemPrompt(request)?.contains("只读模式") == true)

        // 同一键不重建。
        setup.assistant.ensureSession()
        #expect(setup.assistant.session === after)
    }

    // MARK: - 2026-11-18 审查补的用例

    @Test("补填 API Key 后助手变可用；换 Key / 改端点后按新配置重建并接着聊；改名不打断会话")
    func credentialChangesRebuildSession() async throws {
        let provider = ScriptedAssistantProvider([[.text("一")], [.text("二")]])
        let setup = try await makeSetup(provider: provider, configureAI: false)
        defer { setup.model.stop() }
        var built: [AIConfiguration] = []
        setup.hub.makeProvider = { configuration in
            built.append(configuration)
            return provider
        }
        let ai = setup.hub.ai
        // 只加了服务、还没填 Key：远端端点没有 Key 建不起会话。
        let entry = try ai.add(ProviderDraft(name: "Stub", kind: .openai, baseURL: "https://llm.example.invalid/v1"))
        ai.select(providerID: entry.id, model: "stub-model")
        setup.assistant.repositoryDidChange(setup.model)
        #expect(setup.assistant.session == nil)
        #expect(setup.assistant.unavailableReason?.contains("API Key") == true)

        // 设置里补填 Key（`ProviderEditorSheet.save` 的做法：写钥匙串 → `credentialsDidChange`）。
        var key = setup.assistant.desiredKey
        try ai.store.saveKey("sk-first", for: entry.id)
        ai.credentialsDidChange()
        #expect(setup.assistant.desiredKey != key, "面板靠 desiredKey 的变化触发重建")
        setup.assistant.ensureSession()
        let first = try #require(setup.assistant.session, "补了 Key 就该可用，不用重启或切仓库")
        #expect(setup.assistant.unavailableReason == nil)
        #expect(built.last?.apiKey == "sk-first")

        setup.assistant.ask("第一句")
        #expect(await UIProbe.waitUntil { provider.requests.count == 1 && !first.isBusy })
        await first.waitUntilIdle()

        // 换了 Key：重建，用新 Key，对话接续。
        key = setup.assistant.desiredKey
        try ai.store.saveKey("sk-second", for: entry.id)
        ai.credentialsDidChange()
        #expect(setup.assistant.desiredKey != key)
        setup.assistant.ensureSession()
        let second = try #require(setup.assistant.session)
        #expect(second !== first)
        #expect(built.last?.apiKey == "sk-second")
        #expect(second.messages.contains(.user("第一句")))

        // 版本号变了但配置没变（存的是同一个 Key、或改的是别的服务）：不重建。
        ai.credentialsDidChange()
        setup.assistant.ensureSession()
        #expect(setup.assistant.session === second)
        // 改名不影响请求：不重建。
        ai.update(entry.id, with: ProviderDraft(name: "Renamed", kind: .openai, baseURL: "https://llm.example.invalid/v1"))
        setup.assistant.ensureSession()
        #expect(setup.assistant.session === second)

        // 改了 Base URL：重建，新端点。
        key = setup.assistant.desiredKey
        ai.update(entry.id, with: ProviderDraft(name: "Renamed", kind: .openai, baseURL: "https://other.example.invalid/v1"))
        #expect(setup.assistant.desiredKey != key)
        setup.assistant.ensureSession()
        #expect(setup.assistant.session !== second)
        #expect(built.last?.provider.baseURL == "https://other.example.invalid/v1")
    }

    @Test("一轮里连续读大 diff：发出去的请求体有上限，较早的结果折叠、刚拿到的原样；会话里仍是全文")
    func toolResultsStayWithinBudgetInOneTurn() async throws {
        let calls = 15
        let steps: [[LLMEvent]] = (0..<calls).map {
            [.toolCall(LLMToolCall(id: "c\($0)", name: "git_diff", argumentsJSON: #"{"target":"unstaged"}"#))]
        }
        let provider = ScriptedAssistantProvider(steps + [[.text("看完了。")]])
        let setup = try await makeSetup(provider: provider)
        defer { setup.model.stop() }
        // 一份超过单条上限的改动：每次 git_diff 都交回截断后的 4 万字符。
        let old = (0..<6_000).map { "old line \($0) aaaaaaaaaaaaaaaaaaaa\n" }.joined()
        try await setup.fixture.commit(["big.txt": old], message: "big", in: setup.url)
        let new = (0..<6_000).map { "new line \($0) bbbbbbbbbbbbbbbbbbbb\n" }.joined()
        try new.write(to: setup.url.appendingPathComponent("big.txt"), atomically: true, encoding: .utf8)

        setup.assistant.repositoryDidChange(setup.model)
        let session = try #require(setup.assistant.session)
        await session.send(userMessage: "把改动都看一遍")
        #expect(provider.requests.count == calls + 1)

        func toolBytes(_ request: AgentChatRequest) -> [Int] {
            request.messages.compactMap { if case .toolResult(_, let content, _) = $0 { content.utf8.count } else { nil } }
        }
        // 结构判据：任何一次请求的工具结果合计 ≤ 预算 + 刚拿到的那一条（不随步数线性涨）。
        let ceiling = AssistantContextBudget.limit + GitAgentTools.outputLimit + 200
        for (index, request) in provider.requests.enumerated() {
            let sizes = toolBytes(request)
            #expect(sizes.reduce(0, +) <= ceiling, "第 \(index + 1) 次请求：\(sizes.reduce(0, +)) 字节")
            // 模型还没读过的那条不折叠。
            if let last = sizes.last { #expect(last >= GitAgentTools.outputLimit, "第 \(index + 1) 次请求的最新结果被折叠了") }
        }
        let last = try #require(provider.requests.last)
        #expect(toolBytes(last).count == calls, "只折内容，不删消息（tool_use 与 tool_result 一一对应）")
        #expect(toolBytes(last).first! < 2_000, "最早的结果已折叠")
        let unbounded = calls * GitAgentTools.outputLimit
        #expect(toolBytes(last).reduce(0, +) * 3 < unbounded, "比不设预算时（\(unbounded) 字节）至少小到三分之一")
        // 内存里的会话保留全文（界面与聊天记录不受影响）。
        let kept = session.messages.compactMap { if case .toolResult(_, let content, _) = $0 { content.utf8.count } else { nil } }
        #expect(kept.count == calls && kept.allSatisfy { $0 >= GitAgentTools.outputLimit })
    }

    @Test("出站预算：没超限原样返回；超限从最早的折起，折到目标以下就停")
    func contextBudgetFit() {
        func result(_ id: String, _ size: Int) -> AgentMessage {
            .toolResult(toolCallID: id, content: String(repeating: "x", count: size), isError: false)
        }
        func call(_ id: String) -> AgentMessage {
            .assistant(content: nil, toolCalls: [AgentToolCall(id: id, name: "git_diff", arguments: "{}")])
        }
        let small: [AgentMessage] = [.system("s"), .user("q"), call("a"), result("a", 30_000), call("b"), result("b", 30_000)]
        #expect(AssistantContextBudget.fit(small, limit: 100_000, target: 60_000) == small)

        let big: [AgentMessage] = [.system("s"), .user("q"), call("a"), result("a", 40_000), call("b"), result("b", 40_000),
                                   call("c"), result("c", 40_000), call("d"), result("d", 40_000)]
        let fitted = AssistantContextBudget.fit(big, limit: 100_000, target: 60_000, foldedHead: 100)
        #expect(fitted.count == big.count)
        let sizes = fitted.compactMap { if case .toolResult(_, let content, _) = $0 { content.utf8.count } else { nil } }
        #expect(sizes[0] < 400 && sizes[1] < 400 && sizes[2] < 400, "\(sizes)")
        #expect(sizes[3] == 40_000, "最后一条 assistant 之后的结果不动")
        if case .toolResult(let id, let content, _) = fitted[3] {
            #expect(id == "a")
            #expect(content.hasPrefix(String(repeating: "x", count: 100)) && content.contains("已折叠"))
        } else {
            Issue.record("第一条结果应当还在原位")
        }
        // 只折到目标以下就停：160K → 折掉最早的两条后 81K 仍高于 60K，再折第三条。目标放宽到 90K 则只折两条。
        let lenient = AssistantContextBudget.fit(big, limit: 100_000, target: 90_000, foldedHead: 100)
        let lenientSizes = lenient.compactMap { if case .toolResult(_, let content, _) = $0 { content.utf8.count } else { nil } }
        #expect(lenientSizes[0] < 400 && lenientSizes[1] < 400 && lenientSizes[2] == 40_000 && lenientSizes[3] == 40_000, "\(lenientSizes)")
    }

    @Test("贴进提问的 diff：按字节先截再解码，超长时注明原始大小；短的原样")
    func promptDiffIsCapped() {
        #expect(AssistantModel.promptDiff(Data("diff --git a b\n".utf8)) == "diff --git a b\n")
        let cjk = Data(String(repeating: "汉", count: 15_000).utf8)   // 4.5 万字节，但不到 2 万字符
        #expect(AssistantModel.promptDiff(cjk) == String(repeating: "汉", count: 15_000))
        let huge = Data(String(repeating: "+line\n", count: 2_000_000).utf8)   // 12 MB
        let clock = ContinuousClock()
        let start = clock.now
        let cut = AssistantModel.promptDiff(huge)
        let elapsed = clock.now - start
        #expect(cut.count < AssistantModel.promptDiffLimit + 100)
        #expect(cut.contains("原 12000000 字节"))
        // 同轮相对差：只碰开头一小段，应当远快于把整份解码再数字符（旧做法）。
        let fullStart = clock.now
        _ = String(decoding: huge, as: UTF8.self).count
        let full = clock.now - fullStart
        #expect(elapsed * 5 < full, "promptDiff \(elapsed) vs 整份解码 + 数字符 \(full)")
    }

    @Test("system prompt 带今天的日期与截断提示")
    func promptCarriesDate() async throws {
        let setup = try await makeSetup(provider: ScriptedAssistantProvider([]))
        defer { setup.model.stop() }
        let snapshot = setup.assistant.snapshot(of: setup.model, readOnly: false)
        let today = try #require(snapshot.today)
        #expect(today.wholeMatch(of: /\d{4}-\d{2}-\d{2}/) != nil)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Asia/Shanghai")!
        // 2026-11-17 16:30 UTC 在上海已经是 18 日：按本地时区算。
        #expect(AssistantModel.today(Date(timeIntervalSince1970: 1_794_933_000), calendar: calendar) == "2026-11-18")
        let prompt = AssistantPrompt.build(snapshot)
        #expect(prompt.contains("- 今天：\(today)"))
        #expect(prompt.contains("git_diff 的 stat"))
    }
}
