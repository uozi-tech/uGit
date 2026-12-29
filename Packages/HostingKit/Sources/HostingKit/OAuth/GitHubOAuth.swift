#if canImport(CryptoKit) // 登录和头像只有 App 用，见 Package.swift
import Foundation

/// GitHub OAuth App 的配置。client id 由 App 从构建配置（xcconfig → Info.plist）注入，绝不硬编码。
///
/// 设备码流程（device flow）只要 client id，不需要 client secret，也不需要回调地址；
/// OAuth App 设置里要勾选「Enable Device Flow」。
public struct GitHubOAuthConfiguration: Sendable, Hashable {
    /// Electron 版沿用的 scope：`repo user workflow`。
    public static let defaultScopes = ["repo", "user", "workflow"]

    public var clientID: String
    public var scopes: [String]

    public init(clientID: String, scopes: [String] = Self.defaultScopes) {
        self.clientID = clientID
        self.scopes = scopes
    }
}

/// 设备码流程第一步拿到的码：用户在浏览器 `verificationURI` 里输入 `userCode`。
public struct GitHubDeviceCode: Sendable, Hashable {
    /// 轮询换 token 用，不给用户看。
    public let deviceCode: String
    /// 给用户输入的码，形如 `WDJB-MJHT`。
    public let userCode: String
    /// 输入码的页面，通常是 `https://github.com/login/device`。
    public let verificationURI: URL
    /// 码的过期时间（`expires_in`，默认 15 分钟）。
    public let expiresAt: Date
    /// 最短轮询间隔（秒）。
    public let interval: Int

    public init(deviceCode: String, userCode: String, verificationURI: URL, expiresAt: Date, interval: Int) {
        self.deviceCode = deviceCode
        self.userCode = userCode
        self.verificationURI = verificationURI
        self.expiresAt = expiresAt
        self.interval = interval
    }
}

/// GitHub OAuth 设备码流程（RFC 8628，GitHub 文档「Device flow」）：
/// 1. `requestCode()`：`POST <web>/login/device/code`（client_id + scope）拿到 user_code / device_code；
/// 2. App 显示 user_code，用户在浏览器 `verification_uri` 输入并授权；
/// 3. `pollForToken(_:)`：按 `interval` 轮询 `POST <web>/login/oauth/access_token`
///    （grant_type `urn:ietf:params:oauth:grant-type:device_code`）：
///    - `authorization_pending`：继续等；
///    - `slow_down`：间隔加 5 秒（平台给了新 `interval` 时取两者较大）；
///    - `expired_token`：码过期，抛 `.oauth(.expired)`，App 引导重新获取；
///    - `access_denied`：用户拒绝，抛 `.oauth(.denied)`；
///    - 其它错误（`device_flow_disabled`、`incorrect_client_credentials` 等）抛 `.oauth(.exchangeFailed)`。
///
/// 网络、时钟、等待都可注入：`clientConfiguration.transport` / `.now`，以及 `sleep`。
public struct GitHubDeviceFlow: Sendable {
    public typealias Sleep = @Sendable (Duration) async throws -> Void

    public static let grantType = "urn:ietf:params:oauth:grant-type:device_code"
    /// RFC 8628 §3.5：收到 `slow_down` 时间隔至少加 5 秒。
    public static let slowDownIncrement = 5
    /// 平台没给 `interval` 时的默认值（RFC 8628 §3.2）。
    static let defaultInterval = 5

    public let configuration: GitHubOAuthConfiguration
    public let endpoint: HostingEndpoint
    private let clientConfiguration: HostingClientConfiguration
    private let sleep: Sleep

    public init(
        configuration: GitHubOAuthConfiguration,
        clientConfiguration: HostingClientConfiguration,
        endpoint: HostingEndpoint = .gitHubDotCom,
        sleep: @escaping Sleep = { try await Task.sleep(for: $0) }
    ) {
        self.configuration = configuration
        self.clientConfiguration = clientConfiguration
        self.endpoint = endpoint
        self.sleep = sleep
    }

    // MARK: 第一步：取码

    public func requestCode() async throws -> GitHubDeviceCode {
        struct Body: Decodable {
            var deviceCode: String?
            var userCode: String?
            var verificationUri: String?
            var expiresIn: Double?
            var interval: Int?
            var error: String?
            var errorDescription: String?
        }
        let request = HTTPRequest(
            method: "POST",
            url: endpoint.webURL.appending(path: "login/device/code"),
            headers: [
                "Accept": "application/json",
                "Content-Type": "application/x-www-form-urlencoded",
                "User-Agent": clientConfiguration.userAgent,
            ],
            body: OAuthSupport.formEncode([
                ("client_id", configuration.clientID),
                ("scope", configuration.scopes.joined(separator: " ")),
            ])
        )
        let response = try await APIRequester.perform(request, transport: clientConfiguration.transport)
        let now = clientConfiguration.now()
        guard let body = try? JSONCoding.decoder.decode(Body.self, from: response.body) else {
            if response.isSuccess { throw HostingError.decoding("device code response is not JSON") }
            throw APIRequester.error(for: response, now: now)
        }
        if let error = body.error, !error.isEmpty {
            throw HostingError.oauth(.exchangeFailed(error: error, description: body.errorDescription))
        }
        guard response.isSuccess else { throw APIRequester.error(for: response, now: now) }
        guard let deviceCode = body.deviceCode, !deviceCode.isEmpty,
              let userCode = body.userCode, !userCode.isEmpty,
              let verification = JSONCoding.url(body.verificationUri) else {
            throw HostingError.decoding("device code response is missing fields")
        }
        return GitHubDeviceCode(
            deviceCode: deviceCode,
            userCode: userCode,
            verificationURI: verification,
            expiresAt: now.addingTimeInterval(body.expiresIn ?? 900),
            interval: max(body.interval ?? Self.defaultInterval, 1)
        )
    }

    // MARK: 第二步：轮询

    /// 一次轮询回复的含义。
    enum PollOutcome: Equatable {
        case token(String)
        case pending
        /// 平台要求放慢；带平台给出的新间隔（秒），没给为 nil。
        case slowDown(interval: Int?)
        case failure(HostingError)
    }

    /// 解析一次轮询回复（GitHub 出错也回 200 + `error`）。
    static func interpretPoll(_ response: HTTPResponse, now: Date) -> PollOutcome {
        let parsed: OAuthSupport.TokenResponse
        do {
            parsed = try OAuthSupport.tokenResponse(response, now: now)
        } catch let error as HostingError {
            return .failure(error)
        } catch {
            return .failure(.decoding(String(describing: error)))
        }
        if let token = parsed.accessToken, !token.isEmpty {
            return .token(token)
        }
        let code = parsed.error ?? ""
        switch code {
        case "authorization_pending": return .pending
        case "slow_down": return .slowDown(interval: parsed.interval)
        case "expired_token": return .failure(.oauth(.expired))
        case "access_denied": return .failure(.oauth(.denied(error: code, description: parsed.errorDescription)))
        default: return .failure(.oauth(.exchangeFailed(error: code, description: parsed.errorDescription)))
        }
    }

    /// 下一次轮询的间隔：`slow_down` 时在当前间隔上加 5 秒，平台给了更大的新间隔就用它。
    static func nextInterval(after outcome: PollOutcome, current: Int) -> Int {
        guard case let .slowDown(server) = outcome else { return current }
        return max(current + slowDownIncrement, server ?? 0)
    }

    /// 轮询直到拿到 token、码过期、用户拒绝或出错。取消 Task 即停止（抛 `CancellationError`）。
    /// 先等一个间隔再发第一次请求（用户此时还没来得及授权）。
    public func pollForToken(_ code: GitHubDeviceCode) async throws -> String {
        var interval = max(code.interval, 1)
        while true {
            try await sleep(.seconds(interval))
            try Task.checkCancellation()
            if clientConfiguration.now() >= code.expiresAt {
                throw HostingError.oauth(.expired)
            }
            let request = HTTPRequest(
                method: "POST",
                url: endpoint.webURL.appending(path: "login/oauth/access_token"),
                headers: [
                    "Accept": "application/json",
                    "Content-Type": "application/x-www-form-urlencoded",
                    "User-Agent": clientConfiguration.userAgent,
                ],
                body: OAuthSupport.formEncode([
                    ("client_id", configuration.clientID),
                    ("device_code", code.deviceCode),
                    ("grant_type", Self.grantType),
                ])
            )
            let response = try await APIRequester.perform(request, transport: clientConfiguration.transport)
            let outcome = Self.interpretPoll(response, now: clientConfiguration.now())
            switch outcome {
            case let .token(token):
                return token
            case .pending, .slowDown:
                interval = Self.nextInterval(after: outcome, current: interval)
            case let .failure(error):
                throw error
            }
        }
    }
}
#endif
