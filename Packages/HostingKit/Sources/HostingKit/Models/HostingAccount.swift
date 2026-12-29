import Foundation

/// 平台上的一个用户或组织（仓库 owner、PR 作者、头像查询结果）。
public struct HostingUser: Sendable, Hashable, Codable {
    public enum Kind: String, Sendable, Hashable, Codable {
        case user
        case organization
        case bot
    }

    public var id: Int64
    public var login: String
    public var name: String?
    public var avatarURL: URL?
    public var htmlURL: URL?
    public var kind: Kind

    public init(id: Int64, login: String, name: String? = nil, avatarURL: URL? = nil, htmlURL: URL? = nil, kind: Kind = .user) {
        self.id = id
        self.login = login
        self.name = name
        self.avatarURL = avatarURL
        self.htmlURL = htmlURL
        self.kind = kind
    }
}

/// 账号绑定的邮箱。
public struct HostingEmail: Sendable, Hashable, Codable {
    public enum Visibility: String, Sendable, Hashable, Codable {
        case `public`
        case `private`
    }

    public var email: String
    public var isVerified: Bool
    public var isPrimary: Bool
    public var visibility: Visibility?

    public init(email: String, isVerified: Bool = true, isPrimary: Bool = false, visibility: Visibility? = nil) {
        self.email = email
        self.isVerified = isVerified
        self.isPrimary = isPrimary
        self.visibility = visibility
    }
}

/// 一个已登录的托管平台账号。
///
/// `token` 只是一个传进来的值：从哪来、存在哪（Keychain）是 App 的事。
/// **`Codable` 编码时不写 token、解码时 token 为空串**——与 Electron 版把账号列表写进 localStorage 时
/// 先 `withToken('')` 的做法一致，防止把 token 落进普通持久化。读回后用 `withToken(_:)` 从 Keychain 补上。
public struct HostingAccount: Sendable, Hashable, Codable {
    public var endpoint: HostingEndpoint
    public var login: String
    public var id: Int64
    /// 显示名；平台上没填时为 nil。
    public var name: String?
    public var avatarURL: URL?
    public var emails: [HostingEmail]
    public var token: String
    /// token 的来历：个人访问令牌（永久，直到手动吊销）或 OAuth 授权得到的（可能会过期、可续期）。
    public var tokenKind: TokenKind
    /// OAuth access token 的过期时间；不过期（PAT、GitHub OAuth App）为 nil。不是秘密，随账号资料保存。
    public var tokenExpiresAt: Date?

    /// token 的种类。旧版本存下的账号没有这个字段，按 PAT 读。
    public enum TokenKind: String, Sendable, Hashable, Codable {
        case personalAccessToken = "pat"
        case oauth
    }

    public var platform: HostingPlatform { endpoint.platform }

    /// 同一端点上 login 唯一，作为稳定标识。
    public var identifier: String { "\(endpoint.endpointString)#\(login)" }

    public init(
        endpoint: HostingEndpoint,
        login: String,
        id: Int64,
        name: String? = nil,
        avatarURL: URL? = nil,
        emails: [HostingEmail] = [],
        token: String,
        tokenKind: TokenKind = .personalAccessToken,
        tokenExpiresAt: Date? = nil
    ) {
        self.endpoint = endpoint
        self.login = login
        self.id = id
        self.name = name
        self.avatarURL = avatarURL
        self.emails = emails
        self.token = token
        self.tokenKind = tokenKind
        self.tokenExpiresAt = tokenExpiresAt
    }

    /// 显示名，没有时退回 login。
    public var friendlyName: String {
        if let name, !name.trimmingCharacters(in: .whitespaces).isEmpty { return name }
        return login
    }

    public func withToken(_ token: String) -> HostingAccount {
        var copy = self
        copy.token = token
        return copy
    }

    /// Keychain 服务名，见 `HostingEndpoint.keychainService(isDevelopmentBuild:)`；账号名用 `login`。
    public func keychainService(isDevelopmentBuild: Bool = false) -> String {
        endpoint.keychainService(isDevelopmentBuild: isDevelopmentBuild)
    }

    // MARK: - 邮箱归属

    /// GitHub 的隐私邮箱域名：github.com 为 `users.noreply.github.com`，Enterprise 为 `users.noreply.<host>`。
    /// Gitea 没有统一的隐私邮箱格式，返回 nil。
    public var stealthEmailHost: String? {
        switch platform {
        case .github: "users.noreply.github.com"
        case .githubEnterprise: "users.noreply.\(endpoint.webHost)"
        case .gitea: nil
        }
    }

    /// 这个邮箱是否可以归属到本账号：已验证邮箱，或 GitHub 隐私邮箱（`<id>+<login>@…` 与旧式 `<login>@…`）。
    /// 与 Electron 版 `isAttributableEmailFor` 一致。
    public func isAttributable(email: String) -> Bool {
        let needle = email.lowercased()
        if emails.contains(where: { $0.isVerified && $0.email.lowercased() == needle }) { return true }
        guard let host = stealthEmailHost else { return false }
        let loginLower = login.lowercased()
        return needle == "\(id)+\(loginLower)@\(host)" || needle == "\(loginLower)@\(host)"
    }

    // MARK: - Codable（不含 token）

    private enum CodingKeys: String, CodingKey {
        case endpoint, login, id, name, avatarURL, emails, tokenKind, tokenExpiresAt
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        endpoint = try container.decode(HostingEndpoint.self, forKey: .endpoint)
        login = try container.decode(String.self, forKey: .login)
        id = try container.decode(Int64.self, forKey: .id)
        name = try container.decodeIfPresent(String.self, forKey: .name)
        avatarURL = try container.decodeIfPresent(URL.self, forKey: .avatarURL)
        emails = try container.decodeIfPresent([HostingEmail].self, forKey: .emails) ?? []
        tokenKind = try container.decodeIfPresent(TokenKind.self, forKey: .tokenKind) ?? .personalAccessToken
        tokenExpiresAt = try container.decodeIfPresent(Date.self, forKey: .tokenExpiresAt)
        token = ""
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(endpoint, forKey: .endpoint)
        try container.encode(login, forKey: .login)
        try container.encode(id, forKey: .id)
        try container.encodeIfPresent(name, forKey: .name)
        try container.encodeIfPresent(avatarURL, forKey: .avatarURL)
        try container.encode(emails, forKey: .emails)
        try container.encode(tokenKind, forKey: .tokenKind)
        try container.encodeIfPresent(tokenExpiresAt, forKey: .tokenExpiresAt)
    }
}
