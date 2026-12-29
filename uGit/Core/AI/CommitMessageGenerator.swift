import AgentProviders
import CommitMessageKit
import Foundation
import GitKit

/// AI 生成提交信息（计划 §4.2）：取暂存区 diff → `CommitMessageKit` 组提示词（随机 token 包 diff 防注入）
/// → OpenAI 兼容 / Anthropic 一次非流式请求（关闭 thinking）→ `CommitMessageParser`（宽松 JSON，回落纯文本）。
///
/// 网络走可注入的 `transport`（测试用 URLProtocol 桩 / 假实现）。整次请求 60 秒封顶（不只是空闲超时），
/// 所在 Task 取消即中止。UI 与 `ugitctl draft-message` 共用这一份，结果一致。
nonisolated struct CommitMessageGenerator: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    var transport: Transport
    var timeout: Duration

    /// diff 超过这么多字节时截断（附说明），免得一次请求把上下文撑爆。
    static let maxDiffBytes = 200_000

    init(transport: @escaping Transport = { try await URLSession.shared.data(for: $0) },
         timeout: Duration = .seconds(CommitMessageRequestBuilder.defaultTimeout)) {
        self.transport = transport
        self.timeout = timeout
    }

    /// 这次要描述的 diff：暂存区相对 HEAD；amend 时相对 HEAD^（连同上一次提交的内容一起描述）。
    static func stagedDiff(client: GitClient, repository: URL, amend: Bool) async throws -> String {
        var base: String?
        if amend, (try? await client.runner.run(["rev-parse", "--verify", "--quiet", "HEAD^"], in: repository, options: .readOnly)) != nil {
            base = "HEAD^"
        }
        let data = try await client.rawIndexDiff(against: base, in: repository)
        return truncated(String(decoding: data, as: UTF8.self))
    }

    static func truncated(_ diff: String) -> String {
        guard diff.utf8.count > maxDiffBytes else { return diff }
        let head = String(decoding: Data(diff.utf8.prefix(maxDiffBytes)), as: UTF8.self)
        return head + "\n[diff 过长，已截断：原 \(diff.utf8.count) 字节]\n"
    }

    /// 组装 HTTP 请求（不发）。Base URL 先过 `AgentEndpointPolicy`（远端必须 HTTPS 等）。
    static func request(diff: String, configuration: AIConfiguration, customPrompt: String?,
                        repoRules: [String] = [], randomTag: () -> String = CommitMessagePromptTags.randomToken)
        throws -> (URLRequest, CommitMessageProviderProtocol)
    {
        let endpoint = configuration.provider.endpoint
        do {
            _ = try endpoint.chatURL()
        } catch {
            throw CommitMessageGenerationError.provider(LLMServiceError.describe(LLMServiceError.map(error)))
        }
        let prompt = CommitMessagePrompt.build(diff: diff, repoRules: repoRules, customUserPrompt: customPrompt, randomTag: randomTag)
        let wire: CommitMessageProviderProtocol
        let baseURL: String
        switch endpoint.kind {
        case .openai:
            wire = .openAI
            baseURL = endpoint.baseURL
        case .anthropic:
            // 共享记录里 Anthropic 存根地址；CommitMessageKit 按原版拼 `{base}/messages`，所以补上 `/v1`。
            wire = .anthropic
            baseURL = CommitMessageRequestBuilder.joinURL(endpoint.baseURL, "v1")
        }
        let http = CommitMessageRequestBuilder.completionRequest(
            protocol: wire, baseURL: baseURL, model: configuration.model, prompt: prompt, apiKey: configuration.apiKey)
        guard let url = URL(string: http.url) else { throw CommitMessageGenerationError.provider(String(localized: "Base URL 无效")) }
        var request = URLRequest(url: url, timeoutInterval: http.timeout)
        request.httpMethod = http.method
        for header in http.headers { request.setValue(header.value, forHTTPHeaderField: header.name) }
        request.httpBody = http.body
        return (request, wire)
    }

    func generate(diff: String, configuration: AIConfiguration, customPrompt: String?, repoRules: [String] = []) async throws -> CommitMessage {
        guard !diff.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw CommitMessageGenerationError.emptyDiff }
        let (request, wire) = try Self.request(diff: diff, configuration: configuration, customPrompt: customPrompt, repoRules: repoRules)
        let transport = transport
        let timeout = timeout
        let body: Data = try await withThrowingTaskGroup(of: Data?.self) { group in
            group.addTask {
                let (data, response): (Data, URLResponse)
                do {
                    (data, response) = try await transport(request)
                } catch is CancellationError {
                    throw CancellationError()
                } catch let error as URLError where error.code == .cancelled {
                    throw CancellationError()
                } catch {
                    throw CommitMessageGenerationError.provider(LLMServiceError.describe(LLMServiceError.network(error.localizedDescription)))
                }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                    throw CommitMessageGenerationError.http(status: http.statusCode, body: Self.shortBody(data))
                }
                return data
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                return nil
            }
            defer { group.cancelAll() }
            guard let first = try await group.next(), let data = first else {
                throw CommitMessageGenerationError.timedOut
            }
            return data
        }
        let text: String
        do {
            text = try CommitMessageRequestBuilder.extractText(protocol: wire, from: body)
        } catch {
            throw CommitMessageGenerationError.noContent
        }
        do {
            return try CommitMessageParser.parse(text)
        } catch {
            throw CommitMessageGenerationError.parse(error.message)
        }
    }

    static func shortBody(_ data: Data) -> String {
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.count > 300 ? String(text.prefix(300)) + "…" : text
    }
}

nonisolated enum CommitMessageGenerationError: Error, Equatable, CustomStringConvertible {
    case emptyDiff
    case timedOut
    case http(status: Int, body: String)
    case noContent
    case parse(String)
    case provider(String)

    var description: String {
        switch self {
        case .emptyDiff:
            String(localized: "没有已暂存的改动：请先暂存要提交的文件，再生成提交说明")
        case .timedOut:
            String(localized: "模型服务 60 秒内没有返回，已停止等待")
        case .http(let status, let body):
            switch status {
            case 401, 403: String(localized: "认证失败（HTTP \(status)），请检查 API Key：\(body)")
            case 429: String(localized: "请求过于频繁（HTTP 429），请稍后再试：\(body)")
            default: String(localized: "模型服务返回 HTTP \(status)：\(body)")
            }
        case .noContent:
            String(localized: "模型服务没有返回提交说明内容")
        case .parse(let message):
            String(localized: "无法解析模型的回复：\(message)")
        case .provider(let message):
            message
        }
    }
}
