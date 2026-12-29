import Foundation

/// 客户端每次请求前问它要 token；401 后再问一次「有没有更新的」。
///
/// PAT 与不过期的 OAuth token 不需要它（客户端直接用固定 token）；会过期的 OAuth token 用 `OAuthTokenRefresher`。
public protocol HostingTokenSource: Sendable {
    /// 当前可用的 token；临近过期时先续期。
    func currentToken() async throws -> String
    /// `rejected` 被平台以 401 拒绝后调用：返回应当重试的新 token；没有更好的 token 时返回 nil（不重试）。
    func tokenAfterRejection(_ rejected: String) async throws -> String?
}

/// 会过期的 OAuth token 的续期器（每个账号一个）：
///
/// - `currentToken()`：access token 在 `leeway` 秒内过期时先用 refresh token 续期；
/// - `tokenAfterRejection(_:)`：被拒的正是当前 token 时强制续期；当前 token 已经换过（别的请求刚续期完）则直接给新的；
/// - **单飞**：同一时刻只有一个续期请求，并发调用方共享它的结果（Gitea 开了 `INVALIDATE_REFRESH_TOKENS` 时，
///   同一个 refresh token 用两次会让第二次失败）；
/// - 续期成功后回调 `didRefresh`（App 写回钥匙串）；续期被平台拒绝（refresh token 过期 / 吊销）时抛
///   `.unauthorized`，App 据此提示重新登录。
public actor OAuthTokenRefresher: HostingTokenSource {
    public typealias Refresh = @Sendable (_ refreshToken: String) async throws -> OAuthTokenSet
    public typealias DidRefresh = @Sendable (OAuthTokenSet) async -> Void

    /// 默认提前 2 分钟续期。
    public static let defaultLeeway: TimeInterval = 120

    public private(set) var tokens: OAuthTokenSet
    private let leeway: TimeInterval
    private let now: @Sendable () -> Date
    private let refresh: Refresh
    private let didRefresh: DidRefresh
    private var inFlight: Task<OAuthTokenSet, any Error>?
    /// 已发起的续期请求数（测试用来断言单飞）。
    public private(set) var refreshCount = 0

    public init(
        tokens: OAuthTokenSet,
        leeway: TimeInterval = OAuthTokenRefresher.defaultLeeway,
        now: @escaping @Sendable () -> Date = { Date() },
        refresh: @escaping Refresh,
        didRefresh: @escaping DidRefresh = { _ in }
    ) {
        self.tokens = tokens
        self.leeway = leeway
        self.now = now
        self.refresh = refresh
        self.didRefresh = didRefresh
    }

    public func currentToken() async throws -> String {
        guard tokens.isRefreshable, tokens.isExpiring(now: now(), leeway: leeway) else {
            return tokens.accessToken
        }
        return try await refreshed().accessToken
    }

    public func tokenAfterRejection(_ rejected: String) async throws -> String? {
        if tokens.accessToken != rejected { return tokens.accessToken }
        if let inFlight { return try await inFlight.value.accessToken }
        guard tokens.isRefreshable else { return nil }
        return try await refreshed().accessToken
    }

    /// 外部（例如重新登录）换了令牌时同步进来。
    public func replace(with tokens: OAuthTokenSet) {
        self.tokens = tokens
    }

    private func refreshed() async throws -> OAuthTokenSet {
        if let inFlight { return try await inFlight.value }
        guard let refreshToken = tokens.refreshToken, !refreshToken.isEmpty else {
            throw HostingError.unauthorized(message: nil)
        }
        refreshCount += 1
        let refresh = self.refresh
        let task = Task<OAuthTokenSet, any Error> {
            do {
                var fresh = try await refresh(refreshToken)
                if !fresh.isRefreshable { fresh.refreshToken = refreshToken }
                return fresh
            } catch let HostingError.oauth(.exchangeFailed(error, description)) {
                // refresh token 被拒（过期、吊销、已用过）：等同于登录失效。
                throw HostingError.unauthorized(message: description ?? error)
            }
        }
        inFlight = task
        defer { inFlight = nil }
        let fresh = try await task.value
        tokens = fresh
        await didRefresh(fresh)
        return fresh
    }
}
