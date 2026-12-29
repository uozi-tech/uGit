import AgentProviders
import AgentRuntime
import AppKit
import Foundation
import GitKit
import Testing
@testable import uGit

/// 助手 / 命令行发起的写操作与 UX 批次约定的接线：占用仓库 `activity`（⌘Q 退出确认计入，`QuitGuard`），
/// 生成与审阅的提交说明走 `CommitDraft`（按仓库持久化的草稿，`CommitDraftStore`）。
@Suite("外部写操作")
@MainActor
struct ExternalWriteTests {
    /// 一个打开着真实仓库的窗口，草稿存进私有 suite，`QuitGuard` 的答复只记录。
    final class Harness {
        let fixture: UIFixture
        let url: URL
        let drafts: CommitDraftStore
        let guardian = QuitGuard()
        let window: WindowModel
        var replies: [Bool] = []
        var model: RepositoryModel { window.repository! }

        init() async throws {
            fixture = try UIFixture()
            url = try await fixture.makeRepository("repo")
            try await fixture.git("config", "user.name", "uGit Tests", in: url)
            try await fixture.git("config", "user.email", "tests@ugit.invalid", in: url)
            try await fixture.git("config", "commit.gpgsign", "false", in: url)
            try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
            drafts = CommitDraftStore(defaults: fixture.defaults, saveDelay: .milliseconds(1))
            window = WindowModel(library: fixture.library, environment: fixture.environment,
                                 credentials: fixture.credentials, drafts: drafts)
            window.quitGuard = guardian
            guardian.register(window)
            window.open(path: url.path)
            guardian.activate = {}
            guardian.reply = { [unowned self] in self.replies.append($0) }
        }

        func bridge() -> AgentRepositoryBridge { AgentRepositoryBridge(repository: model, hosting: nil) }

        func context(readOnly: Bool = false) -> GitAgentContext {
            GitAgentContext(root: url, client: fixture.environment.client, readOnly: readOnly, bridge: bridge())
        }
    }

    /// 跑起来就挂着，直到 `release()`：用来在「写操作进行中」观察状态。
    nonisolated final class Gate: @unchecked Sendable {
        private let lock = NSLock()
        private var open = false
        func release() { lock.withLock { open = true } }
        func wait() async throws {
            while !lock.withLock({ open }) {
                try Task.checkCancellation()
                try await Task.sleep(for: .milliseconds(10))
            }
        }
    }

    nonisolated struct BlockingTool: AgentTool {
        let gate: Gate
        var schema: AgentToolSchema { AgentToolSchema(name: "block", description: "", parametersJSON: "{}") }
        func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
            try await gate.wait()
            return AgentToolResult(content: "done")
        }
    }

    @Test("助手的写工具占用仓库 activity：状态栏可见、⌘Q 要确认；只读调用不占用")
    func assistantWriteCountsAsBusy() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        let window = harness.window

        let gate = Gate()
        let tool = RepositoryWriteTool(base: BlockingTool(gate: gate)) { $0 == "{}" ? "助手正在提交…" : nil }
        let context = harness.context()
        let running = Task { try await tool.run(arguments: "{}", context: context) }
        #expect(await UIProbe.waitUntil { harness.model.activity != nil })
        #expect(harness.model.activity?.title == "助手正在提交…")
        #expect(harness.guardian.shouldTerminate() == .terminateLater)
        #expect(window.quitConfirmation?.activities == ["助手正在提交…"])
        harness.guardian.cancelQuit()
        #expect(harness.replies == [false])

        // 进行中再来一个写操作：不排队，直接告诉模型稍后再试。
        await #expect(throws: AgentToolFailure.self) {
            _ = try await RepositoryWriteTool(base: BlockingTool(gate: Gate())) { _ in "x" }.run(arguments: "{}", context: context)
        }

        gate.release()
        #expect(try await running.value.content == "done")
        #expect(harness.model.activity == nil)
        #expect(harness.guardian.shouldTerminate() == .terminateNow)

        // title 返回 nil（只读调用）时不占用。
        let readGate = Gate()
        let read = Task { try await RepositoryWriteTool(base: BlockingTool(gate: readGate)) { _ in nil }.run(arguments: "{}", context: context) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(harness.model.activity == nil)
        readGate.release()
        _ = try await read.value
    }

    @Test("⌘Q 确认退出会中断助手的写操作")
    func confirmQuitCancelsAssistantWrite() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        let tool = RepositoryWriteTool(base: BlockingTool(gate: Gate())) { _ in "助手正在推送…" }
        let context = harness.context()
        let running = Task { try await tool.run(arguments: "{}", context: context) }
        #expect(await UIProbe.waitUntil { harness.model.activity != nil })
        #expect(harness.guardian.shouldTerminate() == .terminateLater)
        harness.guardian.confirmQuit()
        await #expect(throws: CancellationError.self) { _ = try await running.value }
        #expect(await UIProbe.waitUntil { harness.replies == [true] })
    }

    @Test("run_git：写命令占用 activity，只读命令不占用（真实 git）")
    func runGitTracking() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        let tools = Dictionary(uniqueKeysWithValues: GitAgentTools.all(readOnly: false).map { ($0.schema.name, $0) })
        let runGit = try #require(tools["run_git"])
        let context = harness.context()
        let log = try await runGit.run(arguments: #"{"args":["log","--format=%s"]}"#, context: context)
        #expect(log.content.contains("init"))
        _ = try await runGit.run(arguments: #"{"args":["branch","topic"]}"#, context: context)
        #expect(try await harness.fixture.git("branch", "--list", "topic", in: harness.url).contains("topic"))
        #expect(harness.model.activity == nil)
    }

    @Test("没有窗口时的后台写操作：⌘Q 不中断，等它收尾再退出")
    func backgroundActivityWithoutWindows() async throws {
        let guardian = QuitGuard()
        var replies: [Bool] = []
        guardian.activate = {}
        guardian.reply = { replies.append($0) }
        let token = guardian.beginBackground("正在提交「x」…")
        #expect(guardian.shouldTerminate() == .terminateLater)
        try await Task.sleep(for: .milliseconds(100))
        #expect(replies.isEmpty)
        guardian.endBackground(token)
        #expect(await UIProbe.waitUntil { replies == [true] })
        #expect(guardian.shouldTerminate() == .terminateNow)
    }

    @Test("有窗口时的后台写操作：在最前面的窗口里一起确认")
    func backgroundActivityAsksInWindow() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        let window = harness.window
        let token = harness.guardian.beginBackground("正在提交「x」…")
        #expect(harness.guardian.shouldTerminate() == .terminateLater)
        #expect(window.quitConfirmation?.activities == ["正在提交「x」…"])
        harness.guardian.cancelQuit()
        harness.guardian.endBackground(token)
        #expect(harness.replies == [false])
    }

    @Test("AI 生成的说明走草稿模型：回填即按仓库持久化，从 HEAD 读来的标记被清掉")
    func generatedMessagePersistsAsDraft() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        try "b\n".write(to: harness.url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await harness.fixture.git("add", "a.txt", in: harness.url)
        let ai = AIServices.inMemory(defaults: harness.fixture.defaults)
        let provider = try ai.add(ProviderDraft(name: "Stub", kind: .openai, baseURL: "https://llm.example.invalid/v1"), apiKey: "k")
        ai.select(providerID: provider.id, model: "m")
        harness.model.ai = ai
        harness.model.commitMessageGenerator = StubCompletionTransport(reply: #"{"title":"Update a","description":"Body"}"#).generator
        harness.model.changes.draft.loadedFromHead = true

        harness.model.generateCommitMessage()
        #expect(await UIProbe.waitUntil { !harness.model.commitAssist.isGenerating })
        #expect(!harness.model.changes.draft.loadedFromHead)
        harness.drafts.flush()
        let saved = try #require(harness.drafts.snapshot(for: harness.url))
        #expect(saved.summary == "Update a")
        #expect(saved.body == "Body")

        // 助手回填同样经草稿模型。
        try harness.bridge().fillCommitMessage(summary: "From assistant", description: "")
        harness.drafts.flush()
        #expect(harness.drafts.snapshot(for: harness.url)?.summary == "From assistant")
    }

    @Test("命令行审阅：有窗口时经仓库模型提交（占用 activity）；用了编辑区草稿就清掉，没用就保留")
    func reviewCommitsThroughRepositoryModel() async throws {
        let harness = try await Harness()
        defer { harness.window.closeRepository() }
        let reviews = ReviewCenter(client: { [environment = harness.fixture.environment] in environment.client })
        reviews.repositoryModel = { _ in harness.model }
        reviews.quitGuard = harness.guardian

        // 第一次：用户草稿与审阅无关 → 草稿保留。
        harness.model.changes.draft.summary = "我自己的草稿"
        try "b\n".write(to: harness.url.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        let first = ReviewCenter.Request(id: UUID(), repositoryPath: harness.url.path, repositoryTitle: "repo", summary: "Add b",
                                         description: "", paths: ["b.txt"], diff: "d", createdAt: Date())
        let waiting = Task { await reviews.submit(first, timeout: .seconds(60)) }
        #expect(await UIProbe.waitUntil { reviews.request(id: first.id) != nil })
        await reviews.approve(first.id, summary: "Add b", description: "")
        guard case .committed = await waiting.value else {
            Issue.record("应当提交成功：\(reviews.failures)")
            return
        }
        #expect(try await harness.fixture.git("log", "-1", "--format=%s", in: harness.url) == "Add b")
        #expect(harness.model.changes.draft.summary == "我自己的草稿")
        #expect(harness.model.activity == nil)

        // 第二次：用户在审阅里改用了编辑区的说明 → 提交后草稿清掉（和自己点提交一样）。
        harness.model.changes.draft.summary = "用我的说明"
        try "c\n".write(to: harness.url.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        let second = ReviewCenter.Request(id: UUID(), repositoryPath: harness.url.path, repositoryTitle: "repo", summary: "agent",
                                          description: "", paths: ["c.txt"], diff: "d", createdAt: Date())
        let waiting2 = Task { await reviews.submit(second, timeout: .seconds(60)) }
        #expect(await UIProbe.waitUntil { reviews.request(id: second.id) != nil })
        await reviews.approve(second.id, summary: "用我的说明", description: "")
        guard case .committed = await waiting2.value else {
            Issue.record("应当提交成功")
            return
        }
        #expect(harness.model.changes.draft.isEmpty)
        harness.drafts.flush()
        #expect(harness.drafts.snapshot(for: harness.url) == nil)

        // 仓库正忙（证明审阅的提交走的是仓库模型的 activity）：审阅留着，提示稍后再试。
        let gate = Gate()
        let busy = Task { try await harness.model.performExternal("别的操作…") { try await gate.wait() } }
        #expect(await UIProbe.waitUntil { harness.model.activity != nil })
        try "d\n".write(to: harness.url.appendingPathComponent("d.txt"), atomically: true, encoding: .utf8)
        let third = ReviewCenter.Request(id: UUID(), repositoryPath: harness.url.path, repositoryTitle: "repo", summary: "Add d",
                                         description: "", paths: ["d.txt"], diff: "d", createdAt: Date())
        let waiting3 = Task { await reviews.submit(third, timeout: .seconds(60)) }
        #expect(await UIProbe.waitUntil { reviews.request(id: third.id) != nil })
        await reviews.approve(third.id, summary: "Add d", description: "")
        #expect(reviews.failures[third.id]?.contains("别的操作") == true)
        #expect(reviews.request(id: third.id) != nil)
        gate.release()
        _ = try await busy.value
        reviews.reject(third.id)
        #expect(await waiting3.value == .rejected)
    }
}
