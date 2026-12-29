import Foundation

/// 托管平台调用的错误。HostingKit 不放面向用户的文案：App 按 `reason` 分类给出中文提示。
public enum HostingError: Error, Sendable, Hashable {
    /// 401：token 无效、过期或被吊销。
    case unauthorized(message: String?)
    /// 403（非限流）：token 权限不足、仓库禁止访问、SSO 未授权等。
    case forbidden(message: String?)
    /// 403 / GraphQL `FORBIDDEN`，且是 GitHub 组织的策略挡住的：组织还没批准这个 OAuth App，或要求 SAML SSO 授权。
    /// 归类同 `forbidden`（`reason == .permission`），App 据它给一键去批准 / 授权的入口。
    case organizationRestricted(OrganizationAccessRestriction)
    /// 404：资源不存在，或当前账号看不到（私有仓库对无权限账号也返回 404）。
    case notFound
    /// 触发限流。`resetAt` 来自 `x-ratelimit-reset` 或 `retry-after`，未知时为 nil。
    case rateLimited(resetAt: Date?)
    /// 其它非 2xx。`message` 取自响应 JSON 的 `message` 字段。
    case http(status: Int, message: String?)
    /// 响应体不是预期的 JSON。
    case decoding(String)
    /// 连接失败、超时、TLS 错误等，没拿到 HTTP 响应。
    case network(String)
    /// 「更新过的 PR」超过上限；调用方应退回到拉全部 open PR。
    case tooManyResults(limit: Int)
    /// OAuth 登录失败（GitHub 设备码流程、Gitea 浏览器授权）。
    case oauth(OAuthFailure)

    public enum OAuthFailure: Sendable, Hashable {
        /// 回调里的 state 与发起时不一致（可能是伪造回调，必须拒绝）。
        case stateMismatch
        /// 用户在网页上拒绝授权（`error=access_denied`）或授权页回调带了其它错误。
        case denied(error: String, description: String?)
        /// 回调缺 `code`，或格式不对。
        case invalidCallback
        /// 换 token / 续期失败（例如 `bad_verification_code`、`invalid_grant`、`device_flow_disabled`）。
        case exchangeFailed(error: String, description: String?)
        /// 设备码已过期（`expired_token`，或超过 `expires_in` 还没授权），需要重新获取。
        case expired
        /// 等浏览器回调超时（用户没完成授权，或授权页报错没能回调）。
        case timedOut
    }

    /// 面向用户的错误分类，App 据此选文案与恢复动作。
    public enum Reason: Sendable, Hashable {
        /// 需要重新登录。
        case authentication
        /// 已登录但没有权限。
        case permission
        case notFound
        /// 稍后重试。
        case rateLimited
        /// 网络问题，可重试。
        case network
        /// 平台返回 5xx，可重试。
        case server
        /// 请求被平台拒绝（4xx，例如创建 PR 时分支不存在、PR 已存在）。
        case rejected
        /// 响应不符合预期（版本不兼容、代理返回 HTML 等）。
        case unexpectedResponse
        /// OAuth 登录失败或被取消。
        case signInFailed
    }

    public var reason: Reason {
        switch self {
        case .unauthorized: .authentication
        case .forbidden, .organizationRestricted: .permission
        case .notFound: .notFound
        case .rateLimited: .rateLimited
        case .network: .network
        case let .http(status, _): status >= 500 ? .server : .rejected
        case .decoding: .unexpectedResponse
        case .tooManyResults: .unexpectedResponse
        case .oauth: .signInFailed
        }
    }

    /// 是否值得自动 / 手动重试。
    public var isRetryable: Bool {
        switch reason {
        case .network, .server, .rateLimited: true
        default: false
        }
    }

    /// 平台返回的原始说明（可能是英文），App 可作为详情附在中文提示后面。
    public var serverMessage: String? {
        switch self {
        case let .unauthorized(message), let .forbidden(message): message
        case let .organizationRestricted(restriction): restriction.message
        case let .http(_, message): message
        case let .decoding(detail), let .network(detail): detail
        case let .oauth(.denied(_, description)), let .oauth(.exchangeFailed(_, description)): description
        default: nil
        }
    }
}
