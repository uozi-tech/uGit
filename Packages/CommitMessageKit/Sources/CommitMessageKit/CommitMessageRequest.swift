import Foundation

/// 提供方的协议。
public enum CommitMessageProviderProtocol: String, Sendable, Hashable, CaseIterable {
    /// OpenAI 兼容的 `chat/completions`。
    case openAI = "openai"
    /// Anthropic Messages API。
    case anthropic
}

/// 一次 HTTP 请求的纯数据描述，交给传输层（uAppKit）去发。
public struct CommitMessageHTTPRequest: Sendable, Hashable {
    public var method: String
    public var url: String
    /// 按原版合并顺序排列：先 `Content-Type`，再协议相关的头。
    public var headers: [(name: String, value: String)]
    public var body: Data
    public var timeout: TimeInterval

    public init(method: String, url: String, headers: [(name: String, value: String)], body: Data, timeout: TimeInterval) {
        self.method = method
        self.url = url
        self.headers = headers
        self.body = body
        self.timeout = timeout
    }

    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.method == rhs.method && lhs.url == rhs.url && lhs.body == rhs.body && lhs.timeout == rhs.timeout
            && lhs.headers.elementsEqual(rhs.headers) { $0.name == $1.name && $0.value == $1.value }
    }

    public func hash(into hasher: inout Hasher) {
        hasher.combine(method)
        hasher.combine(url)
        hasher.combine(body)
        hasher.combine(timeout)
        for header in headers {
            hasher.combine(header.name)
            hasher.combine(header.value)
        }
    }

    public func header(_ name: String) -> String? {
        headers.last { $0.name.caseInsensitiveCompare(name) == .orderedSame }?.value
    }
}

/// OpenAI 兼容 `chat/completions` 请求体。`reasoning_effort: "none"` 关闭推理，`stream: false`。
public struct OpenAIChatCompletionBody: Codable, Sendable, Hashable {
    public struct Message: Codable, Sendable, Hashable {
        public var role: String
        public var content: String
    }

    public var model: String
    public var messages: [Message]
    public var stream: Bool
    public var reasoningEffort: String

    enum CodingKeys: String, CodingKey {
        case model, messages, stream
        case reasoningEffort = "reasoning_effort"
    }

    public init(model: String, systemPrompt: String, userPrompt: String) {
        self.model = model
        self.messages = [
            Message(role: "system", content: systemPrompt),
            Message(role: "user", content: userPrompt),
        ]
        self.stream = false
        self.reasoningEffort = "none"
    }
}

/// Anthropic Messages 请求体。`thinking.type = "disabled"` 关闭扩展思考，`max_tokens` 固定 1024。
public struct AnthropicMessagesBody: Codable, Sendable, Hashable {
    public struct Message: Codable, Sendable, Hashable {
        public var role: String
        public var content: String
    }

    public struct Thinking: Codable, Sendable, Hashable {
        public var type: String
    }

    public var model: String
    public var maxTokens: Int
    public var system: String
    public var messages: [Message]
    public var thinking: Thinking

    enum CodingKeys: String, CodingKey {
        case model, system, messages, thinking
        case maxTokens = "max_tokens"
    }

    public init(model: String, systemPrompt: String, userPrompt: String) {
        self.model = model
        self.maxTokens = CommitMessageRequestBuilder.anthropicMaxTokens
        self.system = systemPrompt
        self.messages = [Message(role: "user", content: userPrompt)]
        self.thinking = Thinking(type: "disabled")
    }
}

/// 回复里取不到文本。原版文案：`AI provider returned no commit message content`。
public enum CommitMessageResponseError: Error, Sendable, Hashable, CustomStringConvertible {
    case noContent

    public var description: String { "AI provider returned no commit message content" }
}

/// 请求整形与回复取文本，移植自原版 `AIStore.completeOpenAI` / `completeAnthropic` / `joinUrl`。
public enum CommitMessageRequestBuilder {
    /// 默认超时 60 秒；提供方可以单独配置（原版 `requestTimeoutSeconds`）。
    public static let defaultTimeout: TimeInterval = 60
    public static let anthropicVersion = "2023-06-01"
    public static let anthropicMaxTokens = 1024

    /// 原版 `joinUrl`：去掉 base 末尾所有 `/`、path 开头所有 `/`，中间用一个 `/` 连接。
    public static func joinURL(_ baseURL: String, _ path: String) -> String {
        var base = Substring(baseURL)
        while base.hasSuffix("/") { base = base.dropLast() }
        var tail = Substring(path)
        while tail.hasPrefix("/") { tail = tail.dropFirst() }
        return "\(base)/\(tail)"
    }

    /// 原版对请求体用 `JSON.stringify`；这里用 `.withoutEscapingSlashes` 保持 `/` 不转义，
    /// `.sortedKeys` 只是为了输出稳定（键顺序对服务端无意义）。
    public static func encode<Body: Encodable>(_ body: Body) -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        // 这几个请求体只含字符串、整数和布尔值，编码不会失败。
        return (try? encoder.encode(body)) ?? Data()
    }

    /// 组装一次补全请求。`apiKey` 为 `nil` 表示提供方不需要鉴权（本地模型等），此时不带鉴权头。
    public static func completionRequest(
        protocol providerProtocol: CommitMessageProviderProtocol,
        baseURL: String,
        model: String,
        systemPrompt: String,
        userPrompt: String,
        apiKey: String?,
        timeout: TimeInterval = defaultTimeout
    ) -> CommitMessageHTTPRequest {
        var headers: [(name: String, value: String)] = [("Content-Type", "application/json")]
        switch providerProtocol {
        case .openAI:
            if let apiKey { headers.append(("Authorization", "Bearer \(apiKey)")) }
            return CommitMessageHTTPRequest(
                method: "POST",
                url: joinURL(baseURL, "chat/completions"),
                headers: headers,
                body: encode(OpenAIChatCompletionBody(model: model, systemPrompt: systemPrompt, userPrompt: userPrompt)),
                timeout: timeout
            )
        case .anthropic:
            if let apiKey { headers.append(("x-api-key", apiKey)) }
            headers.append(("anthropic-version", anthropicVersion))
            return CommitMessageHTTPRequest(
                method: "POST",
                url: joinURL(baseURL, "messages"),
                headers: headers,
                body: encode(AnthropicMessagesBody(model: model, systemPrompt: systemPrompt, userPrompt: userPrompt)),
                timeout: timeout
            )
        }
    }

    /// 便捷重载：直接用组装好的提示词。
    public static func completionRequest(
        protocol providerProtocol: CommitMessageProviderProtocol,
        baseURL: String,
        model: String,
        prompt: CommitMessagePrompt,
        apiKey: String?,
        timeout: TimeInterval = defaultTimeout
    ) -> CommitMessageHTTPRequest {
        completionRequest(
            protocol: providerProtocol,
            baseURL: baseURL,
            model: model,
            systemPrompt: prompt.system,
            userPrompt: prompt.user,
            apiKey: apiKey,
            timeout: timeout
        )
    }

    /// 从成功回复的 JSON 里取模型输出的文本。
    ///
    /// - OpenAI：`choices[0].message.content`，必须是非空白字符串。
    /// - Anthropic：`content` 里所有 `type == "text"` 且 `text` 为字符串的块，用 `\n` 连接，结果不能全空白。
    public static func extractText(
        protocol providerProtocol: CommitMessageProviderProtocol,
        from responseBody: Data
    ) throws(CommitMessageResponseError) -> String {
        guard let root = (try? JSONSerialization.jsonObject(with: responseBody, options: [.fragmentsAllowed])) as? [String: Any] else {
            throw .noContent
        }

        let text: String?
        switch providerProtocol {
        case .openAI:
            let choices = root["choices"] as? [Any]
            let message = (choices?.first as? [String: Any])?["message"] as? [String: Any]
            text = message?["content"] as? String
        case .anthropic:
            text = (root["content"] as? [Any]).map { blocks in
                blocks.compactMap { block -> String? in
                    guard let block = block as? [String: Any], block["type"] as? String == "text" else { return nil }
                    return block["text"] as? String
                }.joined(separator: "\n")
            }
        }

        guard let text, !JSWhitespace.isBlank(text) else { throw .noContent }
        return text
    }
}

/// 设置里「测试连接」用的探测请求，移植自原版 `AIStore.testProvider`。
public enum CommitMessageProviderTest {
    public static let systemPrompt =
        #"Return a JSON object with string field "title" and nullable string field "description"."#
    public static let userPrompt = #"Return {"title":"AI provider is available","description":null}."#
    /// 期望模型回显的标题。
    public static let expectedTitle = "AI provider is available"

    /// 原版的判定：回复能被 `CommitMessageParser` 解析就算通过（纯文本回复也会通过），不比对标题。
    @discardableResult
    public static func validate(reply: String) throws(CommitMessageParseError) -> CommitMessage {
        try CommitMessageParser.parse(reply)
    }

    /// 更严格的判定（原版没有）：解析成功且标题与期望一致，供 UI 区分「通了但没按要求回」。
    public static func isExpectedReply(_ reply: String) -> Bool {
        (try? CommitMessageParser.parse(reply))?.title == expectedTitle
    }

    public static func request(
        protocol providerProtocol: CommitMessageProviderProtocol,
        baseURL: String,
        model: String,
        apiKey: String?,
        timeout: TimeInterval = CommitMessageRequestBuilder.defaultTimeout
    ) -> CommitMessageHTTPRequest {
        CommitMessageRequestBuilder.completionRequest(
            protocol: providerProtocol,
            baseURL: baseURL,
            model: model,
            systemPrompt: systemPrompt,
            userPrompt: userPrompt,
            apiKey: apiKey,
            timeout: timeout
        )
    }
}
