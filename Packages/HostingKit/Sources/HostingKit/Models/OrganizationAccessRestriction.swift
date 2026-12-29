import Foundation

/// GitHub 组织的策略挡住了这次请求：账号已登录、令牌本身也对，但组织不放行（`HostingError.organizationRestricted`）。
///
/// 两种形态（GitHub 文档「About OAuth App access restrictions」「Authorizing a personal access token for use with SAML
/// single sign-on」）：
/// - 组织开了 OAuth App access restrictions、还没批准这个 OAuth App：REST 403 与 GraphQL `FORBIDDEN` 的消息都是
///   "Although you appear to have the correct authorization credentials, the \`<org>\` organization has enabled OAuth App
///   access restrictions, …"；没有专门的响应头，只能认消息里的这句。
/// - 组织要求 SAML SSO、令牌还没为它授权：REST 带 `X-GitHub-SSO: required; url=<授权地址>`，消息是
///   "Resource protected by organization SAML enforcement. …"；GraphQL 的错误带 `extensions.saml_failure: true`。
public struct OrganizationAccessRestriction: Sendable, Hashable {
    public enum Kind: Sendable, Hashable {
        /// 组织限制了 OAuth App 访问，还没批准这个 App。
        case oauthAppNotApproved
        /// 组织要求 SAML SSO，令牌还没为它授权。
        case samlEnforced
    }

    public var kind: Kind
    /// 组织的 login（消息里反引号括起来的名字，或 SSO 地址里 `/orgs/<org>/`）；认不出时为 nil。
    public var organization: String?
    /// GitHub 给的 SSO 授权地址（REST 的 `X-GitHub-SSO: required; url=…`）；GraphQL 没有。
    public var authorizationURL: URL?
    /// 平台的原始说明（英文）。
    public var message: String?

    public init(kind: Kind, organization: String? = nil, authorizationURL: URL? = nil, message: String? = nil) {
        self.kind = kind
        self.organization = organization
        self.authorizationURL = authorizationURL
        self.message = message
    }

    /// 从 403 / GraphQL `FORBIDDEN` 认出组织策略；不是这两种时为 nil（照旧当普通的无权限）。
    /// - Parameters:
    ///   - message: 平台的说明（REST 的 `message`、GraphQL 错误的 `message`）。
    ///   - ssoHeader: REST 的 `X-GitHub-SSO` 头。
    ///   - samlFailure: GraphQL 错误的 `extensions.saml_failure`。
    static func detect(message: String?, ssoHeader: String? = nil, samlFailure: Bool = false) -> OrganizationAccessRestriction? {
        let sso = ssoHeader.flatMap(SSOHeader.init)
        let mentionsSAML = message?.range(of: "SAML enforcement", options: .caseInsensitive) != nil
        if sso?.isRequired == true || samlFailure || mentionsSAML {
            let url = sso?.url
            return OrganizationAccessRestriction(
                kind: .samlEnforced,
                organization: url.flatMap { organization(inSSOURL: $0) } ?? message.flatMap { backtickedName(in: $0) },
                authorizationURL: url,
                message: message
            )
        }
        if let message, message.range(of: "OAuth App access restrictions", options: .caseInsensitive) != nil {
            return OrganizationAccessRestriction(kind: .oauthAppNotApproved, organization: backtickedName(in: message), message: message)
        }
        return nil
    }

    /// 消息里第一个反引号括起来的名字（GitHub 用它写组织 login）。只接受 login 允许的字符。
    static func backtickedName(in message: String) -> String? {
        guard let open = message.firstIndex(of: "`") else { return nil }
        let rest = message[message.index(after: open)...]
        guard let close = rest.firstIndex(of: "`") else { return nil }
        let name = String(rest[..<close])
        return isLogin(name) ? name : nil
    }

    /// `https://github.com/orgs/<org>/sso?authorization_request=…` 里的 `<org>`。
    static func organization(inSSOURL url: URL) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let index = parts.firstIndex(of: "orgs"), index + 1 < parts.count else { return nil }
        let name = parts[index + 1]
        return isLogin(name) ? name : nil
    }

    private static func isLogin(_ text: String) -> Bool {
        !text.isEmpty && text.count <= 100
            && text.unicodeScalars.allSatisfy { CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_" || $0 == "." }
    }

    /// `X-GitHub-SSO: required; url=<地址>`（列表接口还有 `partial-results; organizations=…`，那种不算被挡）。
    private struct SSOHeader {
        var isRequired: Bool
        var url: URL?

        init?(_ value: String) {
            let parts = value.split(separator: ";").map { $0.trimmingCharacters(in: .whitespaces) }
            guard let first = parts.first, !first.isEmpty else { return nil }
            isRequired = first.lowercased() == "required"
            url = parts.dropFirst().lazy
                .first { $0.lowercased().hasPrefix("url=") }
                .flatMap { URL(string: String($0.dropFirst(4))) }
                .flatMap { $0.scheme?.lowercased() == "https" || $0.scheme?.lowercased() == "http" ? $0 : nil }
        }
    }
}
