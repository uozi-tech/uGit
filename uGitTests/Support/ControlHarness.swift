import AgentProviders
import Foundation
import GitKit
import UControlKit
@testable import uGit

/// 命令行接口的测试夹具：一个真实的临时仓库（已加进内存仓库库），加上全套私有的 handler 依赖——
/// 门禁开关与仓库只读记在 `UIFixture` 的私有 defaults suite，AI 用内存 store + 内存钥匙串，
/// 托管账号用测试宿主的内存实现，`reveal` 只记录不开窗口。不碰用户的 defaults、钥匙串、iCloud。
@MainActor
final class ControlHarness {
    let fixture: UIFixture
    let repository: URL
    let control: ControlGateSettings
    let access: RepositoryAccess
    let reviews: ReviewCenter
    let cleanups = CleanupCenter()
    let cleanupStore: CleanupStore
    /// 「允许命令行直接清理『可清理』项」。
    var autoApplySafe = false
    let ai: AIServices
    let hosting: HostingServices
    let handler: ControlHandler
    private(set) var revealed: [ControlRevealTarget] = []

    /// 一个能用的 OpenAI 兼容 provider 的配置（API Key 存在内存钥匙串里）。
    static let providerDraft = ProviderDraft(name: "Stub", kind: .openai, baseURL: "https://llm.example.invalid/v1")

    init(generator: CommitMessageGenerator = CommitMessageGenerator(transport: { _ in throw URLError(.notConnectedToInternet) })) async throws {
        fixture = try UIFixture()
        repository = try await fixture.makeRepository("project")
        // 审阅确认后由 `ReviewCenter` 自己跑 `git commit`（不经 fixture.git 的固定作者环境），仓库里要有身份。
        try await fixture.git("config", "user.name", "uGit Tests", in: repository)
        try await fixture.git("config", "user.email", "tests@ugit.invalid", in: repository)
        try await fixture.git("config", "commit.gpgsign", "false", in: repository)
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: repository)
        _ = await fixture.library.add([repository])

        control = ControlGateSettings(keys: ControlProtocol.defaultsKeys, defaults: fixture.defaults)
        access = RepositoryAccess(defaults: fixture.defaults)
        let environment = fixture.environment
        reviews = ReviewCenter(client: { environment.client })
        cleanupStore = CleanupStore(directory: fixture.scratch.appendingPathComponent("cleanup-store", isDirectory: true),
                                    trashDirectory: fixture.scratch.appendingPathComponent("Trash", isDirectory: true))
        ai = AIServices.inMemory(defaults: fixture.defaults)
        hosting = HostingServices.live(isRunningTests: true)
        handler = ControlHandler(settings: control)
        handler.attach(ControlHandler.Dependencies(
            library: fixture.library,
            environment: fixture.environment,
            hosting: hosting,
            ai: ai,
            access: access,
            reviews: reviews,
            openRepositories: { [] },
            reveal: { [weak self] in self?.revealed.append($0) },
            generator: generator,
            cleanups: cleanups,
            cleanupStore: cleanupStore,
            cleanupAutoApplySafe: { [weak self] in self?.autoApplySafe ?? false }
        ))
    }

    /// 打开主开关；`writes` 决定写开关。
    func enable(writes: Bool = false) {
        control.isEnabled = true
        control.allowMutations = writes
    }

    /// 配好一个 provider + 模型（AI 相关动作要它）。
    func configureAI() throws {
        let provider = try ai.add(Self.providerDraft, apiKey: "sk-test")
        ai.select(providerID: provider.id, model: "stub-model")
    }

    func send(_ request: ControlRequest) async -> ControlResponse {
        await handler.handle(request)
    }

    var path: String { repository.path }

    /// 在仓库里写文件（不暂存）。
    func write(_ relativePath: String, _ contents: String) throws {
        let url = repository.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try contents.write(to: url, atomically: true, encoding: .utf8)
    }

    @discardableResult
    func git(_ arguments: String...) async throws -> String {
        try await fixture.environment.runner.run(arguments, in: repository).trimmedStdout
    }

    /// 等清理审阅进入 app 状态（`CleanupCenter.pending`）。
    func waitForPendingCleanup(timeout: Duration = .seconds(15)) async -> CleanupCenter.Request? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if let first = cleanups.pending.first { return first }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }

    /// 等审阅进入 app 状态（`ReviewCenter.pending`）。
    func waitForPendingReview(timeout: Duration = .seconds(15)) async -> ReviewCenter.Request? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while clock.now < deadline {
            if let first = reviews.pending.first { return first }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return nil
    }
}

/// 假的 OpenAI 兼容服务：按固定内容回一条 chat completion，并记下收到的请求。
nonisolated final class StubCompletionTransport: @unchecked Sendable {
    private let lock = NSLock()
    private var captured: [URLRequest] = []
    let reply: String
    let status: Int

    init(reply: String, status: Int = 200) {
        self.reply = reply
        self.status = status
    }

    var requests: [URLRequest] { lock.withLock { captured } }

    var generator: CommitMessageGenerator {
        CommitMessageGenerator(transport: { [self] request in try self.respond(request) })
    }

    func respond(_ request: URLRequest) throws -> (Data, URLResponse) {
        lock.withLock { captured.append(request) }
        let body: [String: Any] = ["choices": [["message": ["role": "assistant", "content": reply]]]]
        let data = try JSONSerialization.data(withJSONObject: body)
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1",
                                       headerFields: ["Content-Type": "application/json"])!
        return (data, response)
    }
}
