import AgentProviders
import CommitMessageKit
import Foundation
import Testing
@testable import uGit

/// AI 生成提交信息（计划 §4.2）：请求形状、超时 / 取消、错误映射，以及提交编辑区的「生成」流程。
/// 网络全部走注入的桩 transport，不发真请求。
@Suite("AI 提交信息")
struct CommitMessageGeneratorTests {
    private static let diff = """
    diff --git a/a.txt b/a.txt
    --- a/a.txt
    +++ b/a.txt
    @@ -1 +1 @@
    -old
    +new

    """

    private func configuration(_ kind: ProviderKind, baseURL: String, key: String? = "sk-test") -> AIConfiguration {
        AIConfiguration(provider: ProviderSnapshot(id: UUID(), name: "P", kind: kind, baseURL: baseURL), model: "m1", apiKey: key)
    }

    private func body(_ request: URLRequest) throws -> [String: Any] {
        try #require(try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any])
    }

    @Test("OpenAI 兼容：chat/completions、Bearer、关闭推理、非流式；diff 用随机 token 包住")
    func openAIRequest() throws {
        let (request, _) = try CommitMessageGenerator.request(
            diff: Self.diff, configuration: configuration(.openai, baseURL: "https://api.example.com/v1"),
            customPrompt: nil, randomTag: { "TAG1234" })
        #expect(request.url?.absoluteString == "https://api.example.com/v1/chat/completions")
        #expect(request.httpMethod == "POST")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test")
        let json = try body(request)
        #expect(json["model"] as? String == "m1")
        #expect(json["stream"] as? Bool == false)
        #expect(json["reasoning_effort"] as? String == "none")
        let text = String(decoding: request.httpBody ?? Data(), as: UTF8.self)
        #expect(text.contains("TAG1234"))
        #expect(text.contains("+new"))
    }

    @Test("Anthropic：共享记录里存的是根地址，请求补 /v1/messages；x-api-key、关闭 thinking")
    func anthropicRequest() throws {
        let (request, _) = try CommitMessageGenerator.request(
            diff: Self.diff, configuration: configuration(.anthropic, baseURL: "https://api.anthropic.com"), customPrompt: "只写英文")
        #expect(request.url?.absoluteString == "https://api.anthropic.com/v1/messages")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == "sk-test")
        #expect(request.value(forHTTPHeaderField: "anthropic-version") != nil)
        let json = try body(request)
        #expect((json["thinking"] as? [String: Any])?["type"] as? String == "disabled")
        #expect(String(decoding: request.httpBody ?? Data(), as: UTF8.self).contains("只写英文"))
    }

    @Test("远端必须 HTTPS：明文 http 的远端地址在发请求前就拒绝")
    func rejectsPlainHTTPRemote() {
        #expect(throws: CommitMessageGenerationError.self) {
            _ = try CommitMessageGenerator.request(
                diff: Self.diff, configuration: configuration(.openai, baseURL: "http://api.example.com/v1"), customPrompt: nil)
        }
    }

    @Test("生成：解析 JSON 回复；空 diff 不发请求")
    func generate() async throws {
        let transport = StubCompletionTransport(reply: "{\"title\":\"Update a\",\"description\":\"Details\"}")
        let message = try await transport.generator.generate(
            diff: Self.diff, configuration: configuration(.openai, baseURL: "https://api.example.com/v1"), customPrompt: nil)
        #expect(message.title == "Update a")
        #expect(message.description == "Details")

        await #expect(throws: CommitMessageGenerationError.emptyDiff) {
            _ = try await transport.generator.generate(
                diff: "  \n", configuration: configuration(.openai, baseURL: "https://api.example.com/v1"), customPrompt: nil)
        }
        #expect(transport.requests.count == 1)
    }

    @Test("HTTP 错误带状态码与响应片段；401 提示检查 Key")
    func httpError() async throws {
        let transport = StubCompletionTransport(reply: "bad key", status: 401)
        do {
            _ = try await transport.generator.generate(
                diff: Self.diff, configuration: configuration(.openai, baseURL: "https://api.example.com/v1"), customPrompt: nil)
            Issue.record("应当失败")
        } catch let error as CommitMessageGenerationError {
            guard case .http(let status, _) = error else {
                Issue.record("应当是 HTTP 错误：\(error)")
                return
            }
            #expect(status == 401)
            #expect(error.description.contains("API Key"))
        }
    }

    @Test("整次请求有总时限：服务一直不回就报超时")
    func timeout() async throws {
        let generator = CommitMessageGenerator(
            transport: { _ in
                try await Task.sleep(for: .seconds(30))
                throw URLError(.timedOut)
            },
            timeout: .milliseconds(100))
        let clock = ContinuousClock()
        let start = clock.now
        await #expect(throws: CommitMessageGenerationError.timedOut) {
            _ = try await generator.generate(
                diff: Self.diff, configuration: configuration(.openai, baseURL: "https://api.example.com/v1"), customPrompt: nil)
        }
        #expect(clock.now - start < .seconds(10))
    }

    @Test("取消：所在任务取消即中止，抛 CancellationError")
    func cancellation() async throws {
        let generator = CommitMessageGenerator(transport: { _ in
            try await Task.sleep(for: .seconds(30))
            throw URLError(.timedOut)
        })
        let config = configuration(.openai, baseURL: "https://api.example.com/v1")
        let task = Task { try await generator.generate(diff: Self.diff, configuration: config, customPrompt: nil) }
        try await Task.sleep(for: .milliseconds(50))
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
    }

    @Test("超长 diff 截断并注明原长度")
    func truncation() {
        let long = String(repeating: "x", count: CommitMessageGenerator.maxDiffBytes + 10)
        let truncated = CommitMessageGenerator.truncated(long)
        #expect(truncated.utf8.count < long.utf8.count + 100)
        #expect(truncated.contains("已截断"))
        #expect(CommitMessageGenerator.truncated("short") == "short")
    }

    @Test("提交编辑区「生成」：按暂存区生成并回填标题与正文，可继续编辑")
    @MainActor
    func fillsCommitEditor() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "old\n"], message: "init", in: url)
        try "new\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "a.txt", in: url)

        let ai = AIServices.inMemory(defaults: fixture.defaults)
        let provider = try ai.add(ProviderDraft(name: "Stub", kind: .openai, baseURL: "https://llm.example.invalid/v1"), apiKey: "sk-test")
        ai.select(providerID: provider.id, model: "m1")
        let transport = StubCompletionTransport(reply: "{\"title\":\"Update a\",\"description\":\"Body\"}")

        let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        defer { model.stop() }
        model.ai = ai
        model.commitMessageGenerator = transport.generator
        model.generateCommitMessage()
        #expect(model.commitAssist.isGenerating)
        #expect(await UIProbe.waitUntil { !model.commitAssist.isGenerating })
        #expect(model.commitAssist.errorMessage == nil)
        #expect(model.changes.draft.summary == "Update a")
        #expect(model.changes.draft.body == "Body")
        let sent = String(decoding: transport.requests.first?.httpBody ?? Data(), as: UTF8.self)
        #expect(sent.contains("+new"))

        // 没配 provider 时不发请求，直接给出去哪里配置的提示。
        model.ai = AIServices.inMemory(defaults: UserDefaults(suiteName: "uGitTests.ai.\(UUID().uuidString)")!)
        model.generateCommitMessage()
        #expect(model.commitAssist.errorMessage?.contains("设置 › AI") == true)
        #expect(transport.requests.count == 1)
    }

    @Test("生成中取消：回到空闲，不改编辑区")
    @MainActor
    func cancelGeneration() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "old\n"], message: "init", in: url)
        try "new\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "a.txt", in: url)
        let ai = AIServices.inMemory(defaults: fixture.defaults)
        let provider = try ai.add(ProviderDraft(name: "Stub", kind: .openai, baseURL: "https://llm.example.invalid/v1"), apiKey: "sk-test")
        ai.select(providerID: provider.id, model: "m1")

        let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        defer { model.stop() }
        model.ai = ai
        model.commitMessageGenerator = CommitMessageGenerator(transport: { _ in
            try await Task.sleep(for: .seconds(30))
            throw URLError(.timedOut)
        })
        model.changes.draft.summary = ""
        model.generateCommitMessage()
        #expect(model.commitAssist.isGenerating)
        model.commitAssist.cancel()
        #expect(model.commitAssist.state == .idle)
        try await Task.sleep(for: .milliseconds(200))
        #expect(model.commitAssist.state == .idle)
        #expect(model.changes.draft.summary == "")
    }
}
