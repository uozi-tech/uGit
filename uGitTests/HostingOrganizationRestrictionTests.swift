import Foundation
import HostingKit
import Testing
@testable import uGit

/// GitHub 组织的策略挡住请求（OAuth App 未批准、SAML SSO）：中文提示不带英文原文，按登录方式措辞；
/// 一键修复只在给得出对的地址时出现（OAuth 登录 + 配了 client id 才开 OAuth App 授权页）。
@Suite("组织访问限制：提示与一键修复")
@MainActor
struct HostingOrganizationRestrictionTests {
    static let clientID = "Ov23liTestClient"
    static let oauthMessage = "Although you appear to have the correct authorization credentials, the `nginxui` organization has enabled OAuth App access restrictions, meaning that data access to third-parties is limited. For more information on these restrictions, including how to enable this app, visit https://docs.github.com/articles/restricting-access-to-your-organization-s-data/"

    static func account(_ endpoint: HostingEndpoint = .gitHubDotCom, kind: HostingAccount.TokenKind) -> HostingAccount {
        HostingAccount(endpoint: endpoint, login: "lin.xiao", id: 1, token: "test-token-not-real", tokenKind: kind)
    }

    static func restricted(_ kind: OrganizationAccessRestriction.Kind, organization: String? = "nginxui",
                           url: String? = nil) -> HostingError {
        .organizationRestricted(OrganizationAccessRestriction(kind: kind, organization: organization,
                                                              authorizationURL: url.flatMap(URL.init(string:)), message: "raw english"))
    }

    // MARK: 文案

    @Test("OAuth App 未批准：OAuth 登录 / 不知道账号时说组织还没批准 uGit；不附英文原文")
    func oauthAppMessage() {
        let error = Self.restricted(.oauthAppNotApproved)
        let expected = "nginxui 组织还没批准 uGit 读取它的数据。组织管理员批准后即可，其他成员可以在 GitHub 上申请批准。"
        #expect(HostingErrorPresentation.message(for: error, account: Self.account(kind: .oauth)) == expected)
        #expect(HostingErrorPresentation.message(for: error) == expected)
        #expect(!HostingErrorPresentation.message(for: error).contains("raw english"))
        #expect(HostingErrorPresentation.message(for: Self.restricted(.oauthAppNotApproved, organization: nil))
                == "这个组织还没批准 uGit 读取它的数据。组织管理员批准后即可，其他成员可以在 GitHub 上申请批准。")
    }

    @Test("OAuth App 未批准 + 访问令牌：说组织限制了第三方应用，让找管理员或换令牌")
    func oauthAppMessageForToken() {
        #expect(HostingErrorPresentation.message(for: Self.restricted(.oauthAppNotApproved), account: Self.account(kind: .personalAccessToken))
                == "nginxui 组织限制了第三方应用读取它的数据，当前令牌无权访问。请联系组织管理员，或改用有权限的令牌。")
    }

    @Test("SAML：令牌 / OAuth / 不知道账号三种措辞")
    func samlMessages() {
        let error = Self.restricted(.samlEnforced, organization: "acme-corp")
        #expect(HostingErrorPresentation.message(for: error, account: Self.account(kind: .personalAccessToken))
                == "acme-corp 组织要求 SAML 单点登录，当前令牌还没为它授权。在 GitHub 的令牌设置里为这个令牌授权该组织后即可。")
        #expect(HostingErrorPresentation.message(for: error, account: Self.account(kind: .oauth))
                == "acme-corp 组织要求 SAML 单点登录，uGit 的授权还没经过它的 SSO。在 GitHub 上完成 SSO 授权后即可。")
        #expect(HostingErrorPresentation.message(for: error)
                == "acme-corp 组织要求 SAML 单点登录，当前账号还没为它授权。在 GitHub 上完成 SSO 授权后即可。")
    }

    @Test("普通 403 文案不变（仍附平台原文），也没有一键修复")
    func plainForbidden() {
        let error = HostingError.forbidden(message: "Resource not accessible by integration")
        #expect(HostingErrorPresentation.message(for: error)
                == "当前账号没有权限执行此操作（令牌权限不足，或组织要求 SSO 授权）。\nResource not accessible by integration")
        #expect(HostingErrorPresentation.fix(for: error, account: Self.account(kind: .oauth), gitHubClientID: Self.clientID) == nil)
    }

    // MARK: 一键修复的地址

    @Test("OAuth App 未批准：OAuth 登录且配了 client id → OAuth App 授权页；令牌登录、没配 client id、没有账号都不给")
    func oauthAppFix() throws {
        let error = Self.restricted(.oauthAppNotApproved)
        let fix = try #require(HostingErrorPresentation.fix(for: error, account: Self.account(kind: .oauth), gitHubClientID: Self.clientID))
        #expect(fix.title == "去 GitHub 批准")
        #expect(fix.url.absoluteString == "https://github.com/settings/connections/applications/\(Self.clientID)")
        #expect(HostingErrorPresentation.fix(for: error, account: Self.account(kind: .personalAccessToken), gitHubClientID: Self.clientID) == nil)
        #expect(HostingErrorPresentation.fix(for: error, account: Self.account(kind: .oauth), gitHubClientID: nil) == nil)
        #expect(HostingErrorPresentation.fix(for: error, account: Self.account(kind: .oauth), gitHubClientID: "") == nil)
        #expect(HostingErrorPresentation.fix(for: error, account: nil, gitHubClientID: Self.clientID) == nil)
    }

    @Test("Enterprise 按账号的网页地址拼；Gitea 账号不给")
    func enterpriseAndGitea() throws {
        let enterprise = try #require(HostingEndpoint.gitHubEnterprise("https://github.example.com"))
        let fix = HostingErrorPresentation.fix(for: Self.restricted(.oauthAppNotApproved), account: Self.account(enterprise, kind: .oauth),
                                               gitHubClientID: Self.clientID)
        #expect(fix?.url.absoluteString == "https://github.example.com/settings/connections/applications/\(Self.clientID)")
        let gitea = try #require(HostingEndpoint.gitea("https://git.example.com"))
        #expect(HostingErrorPresentation.fix(for: Self.restricted(.samlEnforced), account: Self.account(gitea, kind: .oauth),
                                             gitHubClientID: Self.clientID) == nil)
    }

    @Test("SAML：用 GitHub 给的授权地址（只认账号自己的主机）；没有时令牌开令牌设置、OAuth 开组织 SSO")
    func samlFix() throws {
        let sso = "https://github.com/orgs/acme-corp/sso?authorization_request=A1B2"
        let withURL = Self.restricted(.samlEnforced, organization: "acme-corp", url: sso)
        let token = Self.account(kind: .personalAccessToken)
        let fix = try #require(HostingErrorPresentation.fix(for: withURL, account: token, gitHubClientID: nil))
        #expect(fix.title == "去 GitHub 授权")
        #expect(fix.url.absoluteString == sso)

        let foreign = Self.restricted(.samlEnforced, organization: "acme-corp", url: "https://evil.example.com/orgs/acme-corp/sso")
        #expect(HostingErrorPresentation.fix(for: foreign, account: token, gitHubClientID: nil)?.url.absoluteString
                == "https://github.com/settings/tokens")

        let bare = Self.restricted(.samlEnforced, organization: "acme-corp")
        #expect(HostingErrorPresentation.fix(for: bare, account: token, gitHubClientID: nil)?.url.absoluteString
                == "https://github.com/settings/tokens")
        #expect(HostingErrorPresentation.fix(for: bare, account: Self.account(kind: .oauth), gitHubClientID: nil)?.url.absoluteString
                == "https://github.com/orgs/acme-corp/sso")
        #expect(HostingErrorPresentation.fix(for: Self.restricted(.samlEnforced, organization: nil), account: Self.account(kind: .oauth),
                                             gitHubClientID: nil) == nil)
    }

    // MARK: 接到界面数据上

    /// 一个 OAuth 登录的 github.com 账号（配了 client id），API 一律回组织限制 OAuth App 的 403（不联网）。
    static func restrictedHosting(_ fixture: UIFixture) throws -> HostingServices {
        let stub = HostingStub()
        let body = try JSONSerialization.data(withJSONObject: ["message": oauthMessage])
        stub.fallback { _ in (403, body) }
        let accounts = AccountStore(defaults: fixture.defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        try accounts.upsert(account(kind: .oauth))
        return HostingServices(accounts: accounts, clientConfiguration: stub.configuration,
                               oauthInfo: [GitHubOAuthSettings.clientIDKey: clientID], loadAvatarData: { _ in nil })
    }

    @Test("清理扫描：读 PR 被组织挡住 → 提醒是中文说明，分区带「去 GitHub 批准」")
    func cleanupSection() async throws {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("nginx-ui")
        try await fixture.commit(["README.md": "# nginx-ui\n"], message: "init", in: repo)
        try await fixture.git("remote", "add", "origin", "https://github.com/nginxui/nginx-ui.git", in: repo)
        let hosting = try Self.restrictedHosting(fixture)

        let target = CleanupScanService.Target(path: repo.path, title: "nginx-ui")
        let report = await CleanupScanService.scan(target, options: .init(fetch: true, pullRequests: .hosting(hosting)),
                                                   client: fixture.environment.client, fetch: CleanupScanService.noFetch)
        let message = "nginxui 组织还没批准 uGit 读取它的数据。组织管理员批准后即可，其他成员可以在 GitHub 上申请批准。"
        #expect(report.pullRequests == .failed(message))
        #expect(report.pullRequestFix?.url.absoluteString == "https://github.com/settings/connections/applications/\(Self.clientID)")

        let section = CleanupModel.section(for: report, chosenBase: nil)
        #expect(section.notices.contains(.pullRequestError))
        #expect(section.pullRequestError == message)
        #expect(section.pullRequestFix?.title == "去 GitHub 批准")
    }

    @Test("PR 页：列表读失败时带一键修复，换到已结束的筛选同样有")
    func pullRequestList() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("nginx-ui")
        try await fixture.commit(["README.md": "# nginx-ui\n"], message: "init", in: url)
        try await fixture.git("remote", "add", "origin", "https://github.com/nginxui/nginx-ui.git", in: url)
        let repository = try await fixture.openRepository(url)
        defer { repository.stop() }
        #expect(await UIProbe.waitUntil { repository.lastRefreshedAt != nil && !repository.remotes.isEmpty })
        let hosting = try Self.restrictedHosting(fixture)
        let model = hosting.model(for: repository)
        await model.syncTarget()
        #expect(model.context != nil)

        model.loadPullRequests()
        #expect(await UIProbe.waitUntil { model.pullRequestsLoaded })
        #expect(model.listedPullRequestError?.hasPrefix("nginxui 组织还没批准 uGit") == true)
        #expect(model.listedPullRequestFix?.url.absoluteString == "https://github.com/settings/connections/applications/\(Self.clientID)")

        model.pullRequestFilter = .merged
        #expect(await UIProbe.waitUntil { model.listedPullRequestsLoaded })
        #expect(model.listedPullRequestFix?.title == "去 GitHub 批准")
    }
}
