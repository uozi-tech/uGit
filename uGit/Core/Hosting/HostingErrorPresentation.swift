import Foundation
import HostingKit
import UDesignKit

/// 错误旁的一键修复：按钮标题 + 在浏览器里打开的地址（组织还没批准 uGit、令牌还没做 SSO 授权）。
nonisolated struct HostingErrorFix: Equatable, Sendable {
    var title: String
    var url: URL
}

/// `HostingError` → 中文提示。HostingKit 不放面向用户的文案（同 `GitErrorPresentation`）。
enum HostingErrorPresentation {
    /// - Parameter account: 发这次请求的账号；知道时按它的登录方式（OAuth / 访问令牌）措辞，不知道时按 OAuth 登录写。
    static func message(for error: any Error, account: HostingAccount? = nil) -> String {
        if let message = (error as? TokenStoreError)?.message { return message }
        if let message = (error as? SignInInputError)?.message { return message }
        guard let hosting = error as? HostingError else {
            return GitErrorPresentation.message(for: error)
        }
        let base: String
        switch hosting {
        case .unauthorized:
            base = String(localized: "令牌无效或已过期，请重新登录。")
        case .forbidden:
            base = String(localized: "当前账号没有权限执行此操作（令牌权限不足，或组织要求 SSO 授权）。")
        case .organizationRestricted(let restriction):
            // 平台的原文是一大段英文说明，中文已经讲清原因和下一步，不再附上。
            return restrictionMessage(restriction, tokenKind: account?.tokenKind)
        case .notFound:
            base = String(localized: "找不到该资源，可能不存在，或当前账号无权访问。")
        case .rateLimited(let resetAt):
            if let resetAt {
                base = String(localized: "请求过于频繁，已被平台限流，请在 \(UFormat.time(resetAt)) 后重试。")
            } else {
                base = String(localized: "请求过于频繁，已被平台限流，请稍后再试。")
            }
        case .network:
            base = String(localized: "连接托管平台失败，请检查网络或地址。")
        case .http(let status, _) where status >= 500:
            base = String(localized: "托管平台出错（HTTP \(status)），请稍后再试。")
        case .http(let status, _):
            base = String(localized: "请求被托管平台拒绝（HTTP \(status)）。")
        case .decoding:
            base = String(localized: "托管平台返回了无法识别的内容，请确认地址是否正确、版本是否受支持。")
        case .tooManyResults:
            base = String(localized: "结果太多，请缩小范围。")
        case .oauth(.stateMismatch):
            base = String(localized: "登录回调校验失败，已拒绝。请重新发起登录。")
        case .oauth(.denied):
            base = String(localized: "已在浏览器中取消授权。")
        case .oauth(.invalidCallback):
            base = String(localized: "登录回调无效（缺少授权码）。请重新发起登录。")
        case .oauth(.exchangeFailed(let code, _)) where code == "device_flow_disabled":
            base = String(localized: "该 GitHub OAuth App 未启用设备码流程：请在 OAuth App 设置中勾选「Enable Device Flow」，或改用访问令牌登录。")
        case .oauth(.exchangeFailed(let code, _)):
            base = String(localized: "换取访问令牌失败（\(code)），请重新登录或改用访问令牌。")
        case .oauth(.expired):
            base = String(localized: "验证码已过期，请重新获取。")
        case .oauth(.timedOut):
            base = String(localized: "等待浏览器授权超时，请重新登录。")
        }
        guard let detail = hosting.serverMessage, !detail.isEmpty else { return base }
        return "\(base)\n\(detail)"
    }

    /// 组织的策略挡住了请求。OAuth 登录的账号要组织批准 uGit 这个 OAuth App；访问令牌不受这条限制管，
    /// 被挡说明组织另有限制，只能找管理员或换令牌。
    static func restrictionMessage(_ restriction: OrganizationAccessRestriction, tokenKind: HostingAccount.TokenKind?) -> String {
        let organization = restriction.organization.map { String(localized: "\($0) 组织") } ?? String(localized: "这个组织")
        switch (restriction.kind, tokenKind) {
        case (.oauthAppNotApproved, .personalAccessToken?):
            return String(localized: "\(organization)限制了第三方应用读取它的数据，当前令牌无权访问。请联系组织管理员，或改用有权限的令牌。")
        case (.oauthAppNotApproved, _):
            return String(localized: "\(organization)还没批准 uGit 读取它的数据。组织管理员批准后即可，其他成员可以在 GitHub 上申请批准。")
        case (.samlEnforced, .personalAccessToken?):
            return String(localized: "\(organization)要求 SAML 单点登录，当前令牌还没为它授权。在 GitHub 的令牌设置里为这个令牌授权该组织后即可。")
        case (.samlEnforced, .oauth?):
            return String(localized: "\(organization)要求 SAML 单点登录，uGit 的授权还没经过它的 SSO。在 GitHub 上完成 SSO 授权后即可。")
        case (.samlEnforced, nil):
            return String(localized: "\(organization)要求 SAML 单点登录，当前账号还没为它授权。在 GitHub 上完成 SSO 授权后即可。")
        }
    }

    /// 错误旁给的一键修复；只有组织的策略挡住请求、且能给出对的地址时才有。
    /// - OAuth App 未批准：只给 OAuth 登录的账号（且配置了 client id）开 `<网页>/settings/connections/applications/<client id>`，
    ///   访问令牌登录的不给（那个页面管不到令牌）；
    /// - SAML：优先用 GitHub 给的授权地址（只认账号自己的网页主机），否则令牌开令牌设置、OAuth 开组织的 SSO 登录。
    static func fix(for error: any Error, account: HostingAccount?, gitHubClientID: String?) -> HostingErrorFix? {
        guard case let .organizationRestricted(restriction)? = error as? HostingError,
              let account, account.platform != .gitea else { return nil }
        let endpoint = account.endpoint
        switch restriction.kind {
        case .oauthAppNotApproved:
            guard account.tokenKind == .oauth, let clientID = gitHubClientID, !clientID.isEmpty else { return nil }
            return HostingErrorFix(title: String(localized: "去 GitHub 批准"), url: endpoint.gitHubOAuthAppSettingsURL(clientID: clientID))
        case .samlEnforced:
            let title = String(localized: "去 GitHub 授权")
            if let url = restriction.authorizationURL, url.scheme?.lowercased() == "https",
               url.host()?.lowercased() == endpoint.webHost, url.port == endpoint.webPort {
                return HostingErrorFix(title: title, url: url)
            }
            switch account.tokenKind {
            case .personalAccessToken:
                return HostingErrorFix(title: title, url: endpoint.gitHubTokenSettingsURL)
            case .oauth:
                guard let organization = restriction.organization else { return nil }
                return HostingErrorFix(title: title, url: endpoint.gitHubOrganizationSSOURL(organization: organization))
            }
        }
    }
}
