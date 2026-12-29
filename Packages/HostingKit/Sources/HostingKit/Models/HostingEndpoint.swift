import Foundation

/// 托管平台种类。
public enum HostingPlatform: String, Sendable, Hashable, Codable, CaseIterable {
    /// github.com。
    case github
    /// GitHub Enterprise（自建 Server，或 `*.ghe.com` 云实例）。
    case githubEnterprise
    /// Gitea（含 Forgejo 等兼容实现）。
    case gitea
}

/// 一个托管平台实例：API 根地址 + 网页根地址。
///
/// 归一化规则（与 Electron 版存进 Keychain 的 endpoint 字符串保持一致）：
/// - github.com：API `https://api.github.com`，网页 `https://github.com`。
/// - GitHub Enterprise Server：API `<origin>/api/v3`；`*.ghe.com` 云实例为 `https://api.<host>`。
/// - Gitea：API `<origin>/api/v1`，**保留端口**（Electron 版在匹配账号时丢端口，这里修掉）。
///
/// `origin` 一律是 `scheme://host[:port]`：host 转小写、去掉路径 / 查询 / 片段，
/// 端口是该 scheme 的默认端口（https 443、http 80）时省略，其余端口保留。
public struct HostingEndpoint: Sendable, Hashable, Codable, CustomStringConvertible {
    public let platform: HostingPlatform
    /// API 根地址，不带结尾斜杠，例如 `https://git.example.com:3000/api/v1`。
    public let apiURL: URL
    /// 网页根地址（origin），不带结尾斜杠，例如 `https://git.example.com:3000`。
    public let webURL: URL

    /// github.com 的固定 API 地址。
    public static let gitHubDotComAPIURL = URL(string: "https://api.github.com")!

    /// github.com。
    public static let gitHubDotCom = HostingEndpoint(
        platform: .github,
        apiURL: gitHubDotComAPIURL,
        webURL: URL(string: "https://github.com")!
    )

    /// GitHub GraphQL 地址：github.com 与 `*.ghe.com` 是 `<api>/graphql`，GitHub Enterprise Server 是 `<origin>/api/graphql`。
    public var gitHubGraphQLURL: URL {
        if apiURL.path().hasSuffix("/api/v3") {
            return apiURL.deletingLastPathComponent().appending(path: "graphql")
        }
        return apiURL.appending(path: "graphql")
    }

    private init(platform: HostingPlatform, apiURL: URL, webURL: URL) {
        self.platform = platform
        self.apiURL = apiURL
        self.webURL = webURL
    }

    /// GitHub Enterprise：传网页地址（或任意该实例下的 URL / `host[:port]`）。
    /// 传入的其实是 github.com 时返回 `.gitHubDotCom`。
    public static func gitHubEnterprise(_ address: String) -> HostingEndpoint? {
        guard let origin = Self.normalizedOrigin(from: address), let host = origin.host() else { return nil }
        if host == "github.com" || host == "api.github.com" || host == "www.github.com" {
            return .gitHubDotCom
        }
        if host.hasSuffix(".ghe.com") {
            // GHE.com 云实例：网页在 <tenant>.ghe.com，API 在 api.<tenant>.ghe.com。
            let webHost = host.hasPrefix("api.") ? String(host.dropFirst(4)) : host
            guard let web = URL(string: "https://\(webHost)"),
                  let api = URL(string: "https://api.\(webHost)") else { return nil }
            return HostingEndpoint(platform: .githubEnterprise, apiURL: api, webURL: web)
        }
        return HostingEndpoint(platform: .githubEnterprise, apiURL: origin.appending(path: "api/v3"), webURL: origin)
    }

    /// Gitea：传网页地址、API 地址或 `host[:port]`，统一归一化为 `<origin>/api/v1`，端口保留。
    ///
    /// 与 Electron 版相同，路径一律丢弃，因此不支持装在子路径下的 Gitea（例如 `https://host/gitea/`）。
    public static func gitea(_ address: String) -> HostingEndpoint? {
        guard let origin = Self.normalizedOrigin(from: address) else { return nil }
        return HostingEndpoint(platform: .gitea, apiURL: origin.appending(path: "api/v1"), webURL: origin)
    }

    /// 从 Electron 版持久化的 endpoint 字符串（即 API 地址）重建端点，用于迁移旧账号。
    ///
    /// Electron 版账号 JSON 里有 `platform`（`github` / `gitea`，缺省为 `github`）；
    /// GitHub 平台下非 `https://api.github.com` 的都视为 Enterprise。
    public init?(storedEndpoint: String, isGitea: Bool) {
        if isGitea {
            guard let endpoint = Self.gitea(storedEndpoint) else { return nil }
            self = endpoint
            return
        }
        let trimmed = storedEndpoint.trimmingCharacters(in: .whitespaces)
        if Self.stripTrailingSlash(trimmed) == Self.gitHubDotComAPIURL.absoluteString {
            self = .gitHubDotCom
            return
        }
        guard let endpoint = Self.gitHubEnterprise(trimmed) else { return nil }
        self = endpoint
    }

    /// 与 Electron 版一致的 endpoint 字符串：API 地址、无结尾斜杠。
    /// Keychain 服务名、账号持久化都以它为键。
    public var endpointString: String { Self.stripTrailingSlash(apiURL.absoluteString) }

    /// Keychain 通用密码条目的服务名：`uGit - <endpoint>`（开发构建为 `uGit Dev - <endpoint>`），
    /// 账号名（kSecAttrAccount）是 login。与 Electron 版（keytar）完全一致，迁移时可直接读到旧 token。
    public func keychainService(isDevelopmentBuild: Bool = false) -> String {
        "\(isDevelopmentBuild ? "uGit Dev" : "uGit") - \(endpointString)"
    }

    /// 网页 host（小写），例如 `git.example.com`。
    public var webHost: String { webURL.host() ?? "" }

    /// 网页端口；默认端口（443 / 80）时为 nil。
    public var webPort: Int? { webURL.port }

    public var description: String { "\(platform.rawValue) \(endpointString)" }

    // MARK: - 归一化

    /// 把用户输入（`https://host:3000/owner/repo`、`host:3000`、`http://HOST/api/v1` 等）归一化成 origin URL。
    /// 没写 scheme 时补 `https://`；只接受 http / https。
    public static func normalizedOrigin(from address: String) -> URL? {
        var text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        if !text.contains("://") { text = "https://" + text }
        guard let components = URLComponents(string: text),
              let scheme = components.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = components.host?.lowercased(), !host.isEmpty else { return nil }
        var origin = URLComponents()
        origin.scheme = scheme
        origin.host = host
        if let port = components.port, port != defaultPort(for: scheme) {
            origin.port = port
        }
        return origin.url
    }

    static func defaultPort(for scheme: String) -> Int? {
        switch scheme.lowercased() {
        case "https": 443
        case "http": 80
        default: nil
        }
    }

    private static func stripTrailingSlash(_ text: String) -> String {
        text.hasSuffix("/") ? String(text.dropLast()) : text
    }
}

// MARK: - GitHub 的设置页

extension HostingEndpoint {
    /// 某个 OAuth App 的授权详情页（`<web>/settings/connections/applications/<client id>`）：组织那一栏可以申请访问，
    /// 组织管理员在这里直接批准。
    public func gitHubOAuthAppSettingsURL(clientID: String) -> URL {
        webURL.appending(path: "settings/connections/applications").appending(path: clientID)
    }

    /// 个人访问令牌列表（`<web>/settings/tokens`）：每个令牌的「Configure SSO」给组织授权。
    public var gitHubTokenSettingsURL: URL { webURL.appending(path: "settings/tokens") }

    /// 组织的 SSO 登录（`<web>/orgs/<org>/sso`）。
    public func gitHubOrganizationSSOURL(organization: String) -> URL {
        webURL.appending(path: "orgs").appending(path: organization).appending(path: "sso")
    }
}
