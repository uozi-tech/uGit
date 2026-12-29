import Foundation

/// 客户端共用的构造参数。
public struct HostingClientConfiguration: Sendable {
    public var transport: any HTTPTransport
    /// 完整的 User-Agent，默认 `uGit/<版本>`。
    public var userAgent: String
    /// 当前时间，换算 `retry-after` / token 过期用；测试里固定下来。
    public var now: @Sendable () -> Date
    /// 按账号找会过期 token 的续期器（`HostingClients.client(for:configuration:)` 用）。
    /// App 为 OAuth 登录的 Gitea 账号提供；没有时客户端用账号里的固定 token。
    public var tokenSource: (@Sendable (HostingAccount) -> (any HostingTokenSource)?)?

    #if canImport(Darwin)
    public init(appVersion: String, now: @escaping @Sendable () -> Date = { Date() }) {
        self.init(transport: URLSessionTransport(), appVersion: appVersion, now: now)
    }
    #endif

    public init(
        transport: any HTTPTransport,
        appVersion: String,
        now: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.transport = transport
        self.userAgent = Self.userAgent(appVersion: appVersion)
        self.now = now
    }

    /// `uGit/<version>`，与 Electron 版的 UA 前缀一致（GitHub 要求必须带 UA）。
    public static func userAgent(appVersion: String) -> String { "uGit/\(appVersion)" }
}

/// 一次 API 调用的收发、错误分类与 JSON 解码。两个平台客户端共用。
struct APIRequester: Sendable {
    enum AuthorizationScheme: Sendable {
        /// GitHub：`Authorization: Bearer <token>`。
        case bearer
        /// Gitea：`Authorization: token <token>`。
        case token
    }

    let baseURL: URL
    /// 固定 token；有 `tokenSource` 时只作初值（`authenticatedAccount` 回填用）。
    let token: String
    let scheme: AuthorizationScheme
    let accept: String
    let configuration: HostingClientConfiguration
    /// 会过期的 token：每次请求前取当前值，401 后取一次新值重试。
    var tokenSource: (any HostingTokenSource)? = nil

    // MARK: URL

    /// 用路径段拼 URL。每段单独百分号编码（`/` 也编码），所以 `feature/x` 这样的 ref 会变成 `feature%2Fx`。
    func url(_ segments: [String], query: [URLQueryItem] = []) -> URL {
        var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false)!
        let base = components.percentEncodedPath.hasSuffix("/")
            ? String(components.percentEncodedPath.dropLast())
            : components.percentEncodedPath
        components.percentEncodedPath = base + "/" + segments.map(Self.encodeSegment).joined(separator: "/")
        components.setQueryItemsEncodingPlus(query.isEmpty ? nil : query)
        return components.url!
    }

    static func encodeSegment(_ segment: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }

    /// 只跟随与 API 同源的翻页链接，避免把 token 带到别的主机。
    func isSameOrigin(_ url: URL) -> Bool {
        url.scheme?.lowercased() == baseURL.scheme?.lowercased()
            && url.host()?.lowercased() == baseURL.host()?.lowercased()
            && effectivePort(url) == effectivePort(baseURL)
    }

    private func effectivePort(_ url: URL) -> Int? {
        url.port ?? HostingEndpoint.defaultPort(for: url.scheme ?? "")
    }

    // MARK: 收发

    /// 发请求；非 2xx 抛分类好的 `HostingError`，没拿到响应抛 `.network`，取消抛 `CancellationError`。
    /// 有 `tokenSource` 时：先取当前 token（临近过期会先续期）；遇 401 换新 token 重试一次。
    @discardableResult
    func send(
        _ method: String,
        _ url: URL,
        body: (any Encodable)? = nil,
        headers extraHeaders: [String: String] = [:]
    ) async throws -> HTTPResponse {
        try await send(method, url, payload: try body.map(Self.json), headers: extraHeaders)
    }

    /// 发原样的字节（上传图片：裸字节或 multipart）。`contentType` 写进 `Content-Type`。
    @discardableResult
    func send(
        _ method: String,
        _ url: URL,
        data: Data,
        contentType: String,
        headers extraHeaders: [String: String] = [:]
    ) async throws -> HTTPResponse {
        try await send(method, url, payload: (data, contentType), headers: extraHeaders)
    }

    private static func json(_ body: any Encodable) throws -> (Data, String) {
        let data = try (body is any VerbatimKeyEncodable ? JSONCoding.verbatimEncoder : JSONCoding.encoder).encode(body)
        return (data, "application/json")
    }

    private func send(
        _ method: String,
        _ url: URL,
        payload: (data: Data, contentType: String)?,
        headers extraHeaders: [String: String]
    ) async throws -> HTTPResponse {
        guard let tokenSource else {
            return try await send(method, url, token: token, payload: payload, headers: extraHeaders)
        }
        let current = try await tokenSource.currentToken()
        do {
            return try await send(method, url, token: current, payload: payload, headers: extraHeaders)
        } catch HostingError.unauthorized(let message) {
            guard let fresh = try await tokenSource.tokenAfterRejection(current), fresh != current else {
                throw HostingError.unauthorized(message: message)
            }
            return try await send(method, url, token: fresh, payload: payload, headers: extraHeaders)
        }
    }

    private func send(
        _ method: String,
        _ url: URL,
        token: String,
        payload: (data: Data, contentType: String)?,
        headers extraHeaders: [String: String]
    ) async throws -> HTTPResponse {
        var headers = [
            "Accept": accept,
            "User-Agent": configuration.userAgent,
        ]
        if !token.isEmpty {
            switch scheme {
            case .bearer: headers["Authorization"] = "Bearer \(token)"
            case .token: headers["Authorization"] = "token \(token)"
            }
        }
        var data: Data?
        if let payload {
            headers["Content-Type"] = payload.contentType
            data = payload.data
        }
        headers.merge(extraHeaders) { _, new in new }

        let response = try await Self.perform(
            HTTPRequest(method: method, url: url, headers: headers, body: data),
            transport: configuration.transport
        )
        guard response.isSuccess else {
            throw Self.error(for: response, now: configuration.now())
        }
        return response
    }

    func get<T: Decodable>(_ type: T.Type, _ url: URL, headers: [String: String] = [:]) async throws -> T {
        let response = try await send("GET", url, headers: headers)
        return try JSONCoding.decode(type, from: response.body)
    }

    static func perform(_ request: HTTPRequest, transport: any HTTPTransport) async throws -> HTTPResponse {
        do {
            try Task.checkCancellation()
            return try await transport.send(request)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch let error as HostingError {
            throw error
        } catch {
            throw HostingError.network(error.localizedDescription)
        }
    }

    // MARK: 错误分类

    /// 把非 2xx 响应分类成 `HostingError`。
    ///
    /// 限流识别（GitHub 文档的主限流与次级限流两种形态，Gitea 只有 429）：
    /// - 429 一律限流；
    /// - 403 且 `x-ratelimit-remaining: 0`，或带 `retry-after`，或消息里含 "rate limit"，视为限流；
    /// - 恢复时间优先 `retry-after`（秒数），其次 `x-ratelimit-reset`（epoch 秒）。
    ///
    /// 不是限流的 403 再看是不是 GitHub 组织的策略（`OrganizationAccessRestriction.detect`）。
    static func error(for response: HTTPResponse, now: Date) -> HostingError {
        let message = serverMessage(in: response.body)
        let resetAt = rateLimitReset(response, now: now)
        switch response.statusCode {
        case 401:
            return .unauthorized(message: message)
        case 403:
            let exhausted = response.header("x-ratelimit-remaining") == "0"
            let mentionsRateLimit = message?.range(of: "rate limit", options: .caseInsensitive) != nil
            if exhausted || response.header("retry-after") != nil || mentionsRateLimit {
                return .rateLimited(resetAt: resetAt)
            }
            if let restriction = OrganizationAccessRestriction.detect(message: message, ssoHeader: response.header("x-github-sso")) {
                return .organizationRestricted(restriction)
            }
            return .forbidden(message: message)
        case 404:
            return .notFound
        case 429:
            return .rateLimited(resetAt: resetAt)
        default:
            return .http(status: response.statusCode, message: message)
        }
    }

    private static func rateLimitReset(_ response: HTTPResponse, now: Date) -> Date? {
        if let retryAfter = response.header("retry-after").flatMap({ TimeInterval($0.trimmingCharacters(in: .whitespaces)) }) {
            return now.addingTimeInterval(retryAfter)
        }
        if let reset = response.header("x-ratelimit-reset").flatMap({ TimeInterval($0.trimmingCharacters(in: .whitespaces)) }) {
            return Date(timeIntervalSince1970: reset)
        }
        return nil
    }

    /// GitHub：`{"message": "...", "errors": [{"message": "..."}]}`；Gitea：`{"message": "...", "url": "..."}`。
    /// 两者都有时拼成 `message: errors[0].message`，便于看出「PR 已存在」这类具体原因。
    static func serverMessage(in body: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return nil
        }
        let message = (object["message"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let detail = (object["errors"] as? [[String: Any]])?.lazy
            .compactMap { $0["message"] as? String }
            .first
        switch (message, detail) {
        case let (message?, detail?) where !message.isEmpty: return "\(message): \(detail)"
        case let (message?, nil) where !message.isEmpty: return message
        case let (_, detail?): return detail
        default: return nil
        }
    }
}

// MARK: - JSON

/// 键名不转 snake_case、按 `CodingKeys` 原样发出的请求体（Gitea 合并接口的 `Do`）。
protocol VerbatimKeyEncodable: Encodable {}

enum JSONCoding {
    static var decoder: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return decoder
    }

    static var encoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// 键名原样发出（`VerbatimKeyEncodable` 的请求体用）。
    static var verbatimEncoder: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw HostingError.decoding(String(describing: error))
        }
    }

    /// 宽松解析 ISO 8601（带不带毫秒、`Z` 或 `+08:00` 时区都接受）。解析失败返回 nil，不让一个日期拖垮整个响应。
    static func date(_ text: String?) -> Date? {
        guard let text, !text.isEmpty else { return nil }
        if let date = try? Date(text, strategy: .iso8601) { return date }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }

    /// 空串、非法 URL 都视为 nil。
    static func url(_ text: String?) -> URL? {
        guard let text, !text.isEmpty else { return nil }
        return URL(string: text)
    }

    /// 同上，但没有 scheme 的地址（站内相对路径，如 Gitea Actions 写进 commit status 的
    /// `/owner/repo/actions/runs/12/jobs/0`）按 `base` 解析成完整地址。以 `/` 开头的路径接在主机根上——
    /// Gitea 装在子路径下时它自己会把子路径带进来。解析不出 http(s) 地址时为 nil（没有 scheme 的 URL
    /// 交给系统打开会报 -50）。
    static func url(_ text: String?, relativeTo base: URL) -> URL? {
        guard let url = url(text) else { return nil }
        if url.scheme != nil { return url }
        guard let resolved = URL(string: url.absoluteString, relativeTo: base)?.absoluteURL,
              let scheme = resolved.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return nil }
        return resolved
    }
}

// MARK: - 翻页

enum LinkHeader {
    /// 解析 RFC 8288 `Link` 头，返回 `rel="next"` 的地址。
    static func next(in header: String?) -> URL? {
        guard let header else { return nil }
        for part in header.split(separator: ",") {
            let pieces = part.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let target = pieces.first, target.hasPrefix("<"), target.hasSuffix(">") else { continue }
            let isNext = pieces.dropFirst().contains { piece in
                let lowered = piece.lowercased().replacingOccurrences(of: " ", with: "")
                guard lowered.hasPrefix("rel=") else { return false }
                let rels = lowered.dropFirst(4).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
                return rels.split(separator: " ").contains("next")
            }
            if isNext {
                return URL(string: String(target.dropFirst().dropLast()))
            }
        }
        return nil
    }
}

extension URLComponents {
    /// 设置 query，并把 `+` 编码成 `%2B`：URLComponents 默认保留 `+`，而多数服务端会把它当成空格
    /// （例如 GitHub 隐私邮箱 `123+login@users.noreply.github.com`）。
    mutating func setQueryItemsEncodingPlus(_ items: [URLQueryItem]?) {
        queryItems = items
        percentEncodedQuery = percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
    }
}
