#if canImport(CryptoKit)
import CryptoKit
#endif
import Foundation

/// 一组 OAuth 令牌：access token，以及（可刷新时）refresh token 与过期时间。
///
/// GitHub OAuth App 的 token 不过期、没有 refresh token；Gitea 的 access token 默认 1 小时过期，
/// 带 refresh token。
public struct OAuthTokenSet: Sendable, Hashable {
    public var accessToken: String
    public var refreshToken: String?
    /// access token 的过期时间；nil 表示不过期（或平台没说）。
    public var expiresAt: Date?

    public init(accessToken: String, refreshToken: String? = nil, expiresAt: Date? = nil) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
    }

    /// 是否已过期或在 `leeway` 秒内过期（提前续期，免得请求发出去时刚好过期）。不过期的 token 永远 false。
    public func isExpiring(now: Date, leeway: TimeInterval) -> Bool {
        guard let expiresAt else { return false }
        return now.addingTimeInterval(leeway) >= expiresAt
    }

    /// 能否续期：有 refresh token。
    public var isRefreshable: Bool { !(refreshToken ?? "").isEmpty }
}

#if canImport(CryptoKit)
/// OAuth 公共工具：随机 state、PKCE（RFC 7636）、表单编码、常量时间比较、令牌端点响应解析。
public enum OAuthSupport {
    /// 32 字节密码学随机数的十六进制（64 个字符），用作 state。
    public static func makeState() -> String {
        randomBytes(32).map { String(format: "%02x", $0) }.joined()
    }

    /// PKCE code verifier：32 字节随机数的 base64url（无填充），43 个字符，落在 RFC 7636 要求的 43–128 之间，
    /// 只含 unreserved 字符。
    public static func makeCodeVerifier() -> String {
        base64URL(Data(randomBytes(32)))
    }

    /// PKCE `S256` challenge：`BASE64URL(SHA256(ASCII(verifier)))`（RFC 7636 §4.2）。
    public static func codeChallenge(for verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    /// base64url，无 `=` 填充（RFC 7636 附录 A）。
    public static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// `application/x-www-form-urlencoded` 编码：只保留 unreserved 字符，其余（含空格、`+`）一律百分号编码。
    public static func formEncode(_ fields: [(String, String)]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        func encode(_ text: String) -> String {
            text.addingPercentEncoding(withAllowedCharacters: allowed) ?? text
        }
        return Data(fields.map { "\(encode($0.0))=\(encode($0.1))" }.joined(separator: "&").utf8)
    }

    /// 常量时间比较（state 校验用，避免按字节提前返回泄露信息）。
    public static func constantTimeEquals(_ lhs: String, _ rhs: String) -> Bool {
        let a = Array(lhs.utf8), b = Array(rhs.utf8)
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    private static func randomBytes(_ count: Int) -> [UInt8] {
        var generator = SystemRandomNumberGenerator()
        return (0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) }
    }

    // MARK: - 令牌端点

    /// 令牌端点（`/login/oauth/access_token`）的响应：成功时有 `access_token`，失败时有 `error`。
    /// GitHub 失败也回 200，Gitea 失败回 400，所以两种状态码都按 JSON 解析。
    struct TokenResponse: Decodable, Sendable {
        var accessToken: String?
        var refreshToken: String?
        var expiresIn: Double?
        var error: String?
        var errorDescription: String?
        /// GitHub 设备码流程 `slow_down` 时给出的新轮询间隔（秒）。
        var interval: Int?
    }

    /// 解析令牌端点响应：JSON 能读出 `access_token` 或 `error` 就按内容判断；否则按常规 HTTP 错误分类。
    static func tokenResponse(_ response: HTTPResponse, now: Date) throws -> TokenResponse {
        if let parsed = try? JSONCoding.decoder.decode(TokenResponse.self, from: response.body),
           parsed.accessToken?.isEmpty == false || parsed.error?.isEmpty == false {
            return parsed
        }
        guard response.isSuccess else {
            throw APIRequester.error(for: response, now: now)
        }
        throw HostingError.decoding("token response has neither access_token nor error")
    }

    /// 请求令牌端点：`POST <origin>/login/oauth/access_token`，表单编码，要 JSON 回复。
    static func postTokenRequest(
        to url: URL,
        fields: [(String, String)],
        configuration: HostingClientConfiguration
    ) async throws -> TokenResponse {
        let request = HTTPRequest(
            method: "POST",
            url: url,
            headers: [
                "Accept": "application/json",
                "Content-Type": "application/x-www-form-urlencoded",
                "User-Agent": configuration.userAgent,
            ],
            body: formEncode(fields)
        )
        let response = try await APIRequester.perform(request, transport: configuration.transport)
        return try tokenResponse(response, now: configuration.now())
    }
}
#endif
