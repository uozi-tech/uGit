#if canImport(CryptoKit) // 登录和头像只有 App 用，见 Package.swift
import Foundation

/// Gitea 浏览器授权用的 OAuth2 客户端。
///
/// 默认用 Gitea 内置的公共客户端 `git-credential-oauth`：Gitea 1.19 起默认注册
/// （`models/auth/oauth2.go` 的 `BuiltinApplications`，`[oauth2] DEFAULT_APPLICATIONS` 默认包含它），
/// 不是保密客户端（无 client secret），回调登记为 `http://127.0.0.1`——对公共客户端，Gitea 比对回调时
/// 会忽略回环地址的端口（RFC 8252 §7.3），所以本机随机端口都能用。实例管理员把它从
/// `DEFAULT_APPLICATIONS` 里去掉时，授权页会报「Client ID not registered」，只能改用访问令牌。
public struct GiteaOAuthConfiguration: Sendable, Hashable {
    /// `git-credential-oauth` 的 client id（Gitea 源码里写死的常量，不是秘密）。
    public static let gitCredentialOAuthClientID = "a4792ccc-144e-407e-86c9-5e7d8d9c3269"
    public static let builtin = GiteaOAuthConfiguration(clientID: gitCredentialOAuthClientID)

    public var clientID: String

    public init(clientID: String) {
        self.clientID = clientID
    }
}

/// 一次进行中的授权：发起时生成，回调时校验 state、换 token 时带上 verifier 与同一个 redirect_uri。
public struct GiteaAuthorization: Sendable, Hashable {
    public let endpoint: HostingEndpoint
    public let state: String
    /// PKCE code verifier（只留在本机，换 token 时提交）。
    public let codeVerifier: String
    /// 回环回调地址，`http://127.0.0.1:<port>/`；换 token 时必须原样再传一次。
    public let redirectURI: String
    /// 用默认浏览器打开的授权页。
    public let authorizationURL: URL
}

/// Gitea OAuth2 授权码 + PKCE 流程：
/// 1. `beginAuthorization`：生成 `<web>/login/oauth/authorize?client_id&redirect_uri&response_type=code&state&code_challenge&code_challenge_method=S256`；
/// 2. 浏览器回到本机回环地址（`LoopbackRedirectServer`），`authorizationCode(from:for:)` 校验 state 取 code；
/// 3. `exchangeCode`：`POST <web>/login/oauth/access_token`（表单：grant_type=authorization_code、client_id、code、
///    redirect_uri、code_verifier）得到 access / refresh token；
/// 4. access token 过期前后用 `refresh` 续期（grant_type=refresh_token）。
public struct GiteaOAuthFlow: Sendable {
    public let configuration: GiteaOAuthConfiguration
    private let clientConfiguration: HostingClientConfiguration

    public init(configuration: GiteaOAuthConfiguration = .builtin, clientConfiguration: HostingClientConfiguration) {
        self.configuration = configuration
        self.clientConfiguration = clientConfiguration
    }

    public func beginAuthorization(
        endpoint: HostingEndpoint,
        redirectURI: URL,
        state: String = OAuthSupport.makeState(),
        codeVerifier: String = OAuthSupport.makeCodeVerifier()
    ) -> GiteaAuthorization {
        let redirect = redirectURI.absoluteString
        var components = URLComponents(url: endpoint.webURL.appending(path: "login/oauth/authorize"), resolvingAgainstBaseURL: false)!
        components.setQueryItemsEncodingPlus([
            URLQueryItem(name: "client_id", value: configuration.clientID),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: OAuthSupport.codeChallenge(for: codeVerifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
        ])
        return GiteaAuthorization(
            endpoint: endpoint,
            state: state,
            codeVerifier: codeVerifier,
            redirectURI: redirect,
            authorizationURL: components.url!
        )
    }

    /// 从回调 query 取授权 code。state 先于一切校验：伪造的回调即使带 error 也不当成本次授权的结果。
    /// - Throws: `.oauth(.stateMismatch / .denied / .invalidCallback)`。
    public static func authorizationCode(from items: [URLQueryItem], for authorization: GiteaAuthorization) throws -> String {
        func value(_ name: String) -> String? {
            items.first { $0.name == name }?.value.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let state = value("state"), OAuthSupport.constantTimeEquals(state, authorization.state) else {
            throw HostingError.oauth(.stateMismatch)
        }
        if let error = value("error") {
            throw HostingError.oauth(.denied(error: error, description: value("error_description")))
        }
        guard let code = value("code") else { throw HostingError.oauth(.invalidCallback) }
        return code
    }

    /// 用授权 code 换 token。
    public func exchangeCode(_ code: String, for authorization: GiteaAuthorization) async throws -> OAuthTokenSet {
        try await requestTokens(endpoint: authorization.endpoint, fields: [
            ("grant_type", "authorization_code"),
            ("client_id", configuration.clientID),
            ("code", code),
            ("redirect_uri", authorization.redirectURI),
            ("code_verifier", authorization.codeVerifier),
        ], previousRefreshToken: nil)
    }

    /// 用 refresh token 续期。平台没回新的 refresh token 时沿用旧的。
    public func refresh(endpoint: HostingEndpoint, refreshToken: String) async throws -> OAuthTokenSet {
        try await requestTokens(endpoint: endpoint, fields: [
            ("grant_type", "refresh_token"),
            ("client_id", configuration.clientID),
            ("refresh_token", refreshToken),
        ], previousRefreshToken: refreshToken)
    }

    private func requestTokens(endpoint: HostingEndpoint, fields: [(String, String)], previousRefreshToken: String?) async throws -> OAuthTokenSet {
        let parsed = try await OAuthSupport.postTokenRequest(
            to: endpoint.webURL.appending(path: "login/oauth/access_token"),
            fields: fields,
            configuration: clientConfiguration
        )
        guard let token = parsed.accessToken, !token.isEmpty else {
            throw HostingError.oauth(.exchangeFailed(error: parsed.error ?? "missing_access_token", description: parsed.errorDescription))
        }
        let refresh = parsed.refreshToken.flatMap { $0.isEmpty ? nil : $0 } ?? previousRefreshToken
        let expiresAt = parsed.expiresIn.flatMap { $0 > 0 ? clientConfiguration.now().addingTimeInterval($0) : nil }
        return OAuthTokenSet(accessToken: token, refreshToken: refresh, expiresAt: expiresAt)
    }
}

/// 收浏览器回调的一方（本机回环 HTTP 监听）。抽成协议，`GiteaBrowserSignIn` 的单测可以换成假的。
public protocol OAuthRedirectReceiver: Sendable {
    /// 交给授权页的 redirect_uri。
    var redirectURI: URL { get }
    /// 等到一次 state 匹配的回调，返回它的 query。超时抛 `.oauth(.timedOut)`，取消抛 `CancellationError`。
    func waitForCallback() async throws -> [URLQueryItem]
    /// 停止监听（重复调用无害）。
    func cancel()
}

/// 把 Gitea 浏览器授权串起来：起回环监听 → 打开授权页 → 等回调 → 校验 → 换 token。
///
/// 监听、浏览器、网络（`flow` 里的 transport）都可注入。
public struct GiteaBrowserSignIn: Sendable {
    /// 以期望的 state 起一个回调接收方。
    public typealias StartReceiver = @Sendable (_ expectedState: String) async throws -> any OAuthRedirectReceiver
    /// 用默认浏览器打开授权页；打不开返回 false。
    public typealias OpenBrowser = @Sendable (URL) async -> Bool

    /// 浏览器打不开时抛的错误。
    public struct BrowserUnavailable: Error, Equatable {
        public init() {}
    }

    let flow: GiteaOAuthFlow
    let startReceiver: StartReceiver
    let openBrowser: OpenBrowser
    let makeState: @Sendable () -> String
    let makeVerifier: @Sendable () -> String

    public init(
        flow: GiteaOAuthFlow,
        startReceiver: @escaping StartReceiver,
        openBrowser: @escaping OpenBrowser,
        makeState: @escaping @Sendable () -> String = { OAuthSupport.makeState() },
        makeVerifier: @escaping @Sendable () -> String = { OAuthSupport.makeCodeVerifier() }
    ) {
        self.flow = flow
        self.startReceiver = startReceiver
        self.openBrowser = openBrowser
        self.makeState = makeState
        self.makeVerifier = makeVerifier
    }

    /// 走完整个授权，返回令牌。`onAuthorizationOpened` 在浏览器打开后回调（App 据此切到「等待浏览器」）。
    public func run(
        endpoint: HostingEndpoint,
        onAuthorizationOpened: @Sendable (GiteaAuthorization) async -> Void = { _ in }
    ) async throws -> OAuthTokenSet {
        let state = makeState()
        let receiver = try await startReceiver(state)
        defer { receiver.cancel() }
        let authorization = flow.beginAuthorization(
            endpoint: endpoint,
            redirectURI: receiver.redirectURI,
            state: state,
            codeVerifier: makeVerifier()
        )
        guard await openBrowser(authorization.authorizationURL) else { throw BrowserUnavailable() }
        await onAuthorizationOpened(authorization)
        let items = try await withTaskCancellationHandler {
            try await receiver.waitForCallback()
        } onCancel: {
            receiver.cancel()
        }
        let code = try GiteaOAuthFlow.authorizationCode(from: items, for: authorization)
        return try await flow.exchangeCode(code, for: authorization)
    }
}
#endif
