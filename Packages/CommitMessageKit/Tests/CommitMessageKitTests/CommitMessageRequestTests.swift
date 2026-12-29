import Foundation
import Testing
@testable import CommitMessageKit

private func json(_ data: Data) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
}

@Suite("AI 提交信息：请求整形与回复取文本")
struct CommitMessageRequestTests {
    @Test("joinURL：去掉多余斜杠")
    func joinURL() {
        #expect(CommitMessageRequestBuilder.joinURL("https://api.example.com/v1", "chat/completions") == "https://api.example.com/v1/chat/completions")
        #expect(CommitMessageRequestBuilder.joinURL("https://api.example.com/v1///", "//messages") == "https://api.example.com/v1/messages")
        #expect(CommitMessageRequestBuilder.joinURL("", "models") == "/models")
    }

    @Test("OpenAI 兼容：端点、Bearer、关闭推理、非流式")
    func openAIRequest() throws {
        let request = CommitMessageRequestBuilder.completionRequest(
            protocol: .openAI, baseURL: "https://api.example.com/v1/", model: "gpt-x",
            systemPrompt: "SYS", userPrompt: "USER", apiKey: "sk-1"
        )
        #expect(request.method == "POST")
        #expect(request.url == "https://api.example.com/v1/chat/completions")
        #expect(request.timeout == 60)
        #expect(request.headers.map(\.name) == ["Content-Type", "Authorization"])
        #expect(request.header("authorization") == "Bearer sk-1")
        #expect(request.header("Content-Type") == "application/json")

        let body = try json(request.body)
        #expect(body["model"] as? String == "gpt-x")
        #expect(body["stream"] as? Bool == false)
        #expect(body["reasoning_effort"] as? String == "none")
        let messages = try #require(body["messages"] as? [[String: String]])
        #expect(messages == [["role": "system", "content": "SYS"], ["role": "user", "content": "USER"]])
        #expect(Set(body.keys) == ["model", "messages", "stream", "reasoning_effort"])
    }

    @Test("Anthropic：端点、x-api-key、版本头、max_tokens 1024、关闭 thinking")
    func anthropicRequest() throws {
        let request = CommitMessageRequestBuilder.completionRequest(
            protocol: .anthropic, baseURL: "https://api.anthropic.com/v1", model: "claude-x",
            systemPrompt: "SYS", userPrompt: "USER", apiKey: "key", timeout: 15
        )
        #expect(request.url == "https://api.anthropic.com/v1/messages")
        #expect(request.timeout == 15)
        #expect(request.headers.map(\.name) == ["Content-Type", "x-api-key", "anthropic-version"])
        #expect(request.header("x-api-key") == "key")
        #expect(request.header("anthropic-version") == "2023-06-01")

        let body = try json(request.body)
        #expect(body["model"] as? String == "claude-x")
        #expect(body["max_tokens"] as? Int == 1024)
        #expect(body["system"] as? String == "SYS")
        #expect(body["messages"] as? [[String: String]] == [["role": "user", "content": "USER"]])
        #expect(body["thinking"] as? [String: String] == ["type": "disabled"])
        #expect(Set(body.keys) == ["model", "max_tokens", "system", "messages", "thinking"])
    }

    @Test("不需要鉴权的提供方不带鉴权头")
    func noAPIKey() {
        let openAI = CommitMessageRequestBuilder.completionRequest(
            protocol: .openAI, baseURL: "http://localhost:11434/v1", model: "m", systemPrompt: "s", userPrompt: "u", apiKey: nil
        )
        #expect(openAI.header("Authorization") == nil)
        let anthropic = CommitMessageRequestBuilder.completionRequest(
            protocol: .anthropic, baseURL: "http://127.0.0.1:8080", model: "m", systemPrompt: "s", userPrompt: "u", apiKey: nil
        )
        #expect(anthropic.header("x-api-key") == nil)
        #expect(anthropic.header("anthropic-version") == "2023-06-01")
    }

    @Test("请求体里的斜杠和中文不被转义")
    func bodyEncoding() throws {
        let request = CommitMessageRequestBuilder.completionRequest(
            protocol: .openAI, baseURL: "https://x", model: "org/model", systemPrompt: "s", userPrompt: "a/b 中文", apiKey: nil
        )
        let text = try #require(String(data: request.body, encoding: .utf8))
        #expect(text.contains(#""model":"org/model""#))
        #expect(text.contains("a/b 中文"))
    }

    @Test("用组装好的提示词发请求")
    func requestFromPrompt() throws {
        let prompt = CommitMessagePrompt.build(diff: "d", randomTag: { "t" })
        let request = CommitMessageRequestBuilder.completionRequest(
            protocol: .anthropic, baseURL: "https://x", model: "m", prompt: prompt, apiKey: "k"
        )
        let body = try json(request.body)
        #expect(body["system"] as? String == prompt.system)
        #expect((body["messages"] as? [[String: String]])?.first?["content"] == prompt.user)
    }

    // MARK: - 回复取文本

    @Test("OpenAI 回复：取 choices[0].message.content")
    func extractOpenAI() throws {
        let body = Data(#"{"choices":[{"message":{"content":"feat: x"}},{"message":{"content":"other"}}]}"#.utf8)
        #expect(try CommitMessageRequestBuilder.extractText(protocol: .openAI, from: body) == "feat: x")
    }

    @Test("OpenAI 回复缺内容、内容为 null 或全空白：noContent")
    func extractOpenAIFailures() {
        for raw in [#"{}"#, #"{"choices":[]}"#, #"{"choices":[{"message":{"content":null}}]}"#,
                    #"{"choices":[{"message":{"content":"  \n"}}]}"#, #"[1]"#, "not json"] {
            #expect(throws: CommitMessageResponseError.noContent) {
                try CommitMessageRequestBuilder.extractText(protocol: .openAI, from: Data(raw.utf8))
            }
        }
    }

    @Test("Anthropic 回复：只取 text 块，用换行连接")
    func extractAnthropic() throws {
        let body = Data(#"{"content":[{"type":"thinking","thinking":"..."},{"type":"text","text":"a"},{"type":"text"},{"type":"text","text":"b"}]}"#.utf8)
        #expect(try CommitMessageRequestBuilder.extractText(protocol: .anthropic, from: body) == "a\nb")
    }

    @Test("Anthropic 回复没有 text 块或全空白：noContent")
    func extractAnthropicFailures() {
        for raw in [#"{}"#, #"{"content":[]}"#, #"{"content":[{"type":"tool_use"}]}"#, #"{"content":[{"type":"text","text":" "}]}"#] {
            #expect(throws: CommitMessageResponseError.noContent) {
                try CommitMessageRequestBuilder.extractText(protocol: .anthropic, from: Data(raw.utf8))
            }
        }
    }

    // MARK: - 测试连接

    @Test("测试连接：提示词逐字移植，请求走同样的整形")
    func providerTestPrompts() throws {
        #expect(CommitMessageProviderTest.systemPrompt
            == #"Return a JSON object with string field "title" and nullable string field "description"."#)
        #expect(CommitMessageProviderTest.userPrompt == #"Return {"title":"AI provider is available","description":null}."#)
        let request = CommitMessageProviderTest.request(protocol: .openAI, baseURL: "https://x/v1", model: "m", apiKey: "k")
        let messages = try #require(try json(request.body)["messages"] as? [[String: String]])
        #expect(messages.map { $0["content"] } == [CommitMessageProviderTest.systemPrompt, CommitMessageProviderTest.userPrompt])
    }

    @Test("测试连接判定：能解析即通过（原版），严格判定需标题一致")
    func providerTestValidation() throws {
        let good = #"{"title":"AI provider is available","description":null}"#
        #expect(try CommitMessageProviderTest.validate(reply: good).title == CommitMessageProviderTest.expectedTitle)
        #expect(CommitMessageProviderTest.isExpectedReply(good))
        #expect(CommitMessageProviderTest.isExpectedReply("```json\n\(good)\n```"))

        // 纯文本也能通过原版判定，但不是期望回复。
        #expect(try CommitMessageProviderTest.validate(reply: "Hello!").title == "Hello!")
        #expect(!CommitMessageProviderTest.isExpectedReply("Hello!"))

        #expect(throws: CommitMessageParseError.emptyMessage) {
            try CommitMessageProviderTest.validate(reply: "  ")
        }
        #expect(throws: CommitMessageParseError.invalidJSON) {
            try CommitMessageProviderTest.validate(reply: "{oops")
        }
    }
}
