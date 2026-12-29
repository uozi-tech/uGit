import Foundation
import Testing
@testable import HostingKit

/// 组织的策略挡住请求（OAuth App access restrictions / SAML SSO）：REST 403 与 GraphQL `FORBIDDEN` 都认成
/// `.organizationRestricted`，组织名从消息或 SSO 地址里取。
@Suite("组织访问限制")
struct OrganizationAccessRestrictionTests {
    private static let oauthMessage = "Although you appear to have the correct authorization credentials, the `nginxui` organization has enabled OAuth App access restrictions, meaning that data access to third-parties is limited. For more information on these restrictions, including how to enable this app, visit https://docs.github.com/articles/restricting-access-to-your-organization-s-data/"
    private static let samlMessage = "Resource protected by organization SAML enforcement. You must grant your Personal Access token access to this organization."
    private static let ssoURL = "https://github.com/orgs/acme-corp/sso?authorization_request=A1B2C3"

    private func classify(_ status: Int, headers: [String: String] = [:], fixture: String) -> HostingError {
        APIRequester.error(for: HTTPResponse(statusCode: status, headers: headers, body: Fixture.data(fixture)), now: Date())
    }

    @Test("REST 403：组织限制了 OAuth App → organizationRestricted，取出反引号里的组织名，仍算无权限")
    func restOAuthApp() {
        let error = classify(403, headers: ["X-RateLimit-Remaining": "4999"], fixture: "github/error-oauth-app-restricted.json")
        #expect(error == .organizationRestricted(OrganizationAccessRestriction(
            kind: .oauthAppNotApproved, organization: "nginxui", message: Self.oauthMessage)))
        #expect(error.reason == .permission)
        #expect(!error.isRetryable)
        #expect(error.serverMessage == Self.oauthMessage)
    }

    @Test("REST 403：X-GitHub-SSO: required 带授权地址 → SAML，组织名取自地址")
    func restSAMLHeader() throws {
        let error = classify(403, headers: ["X-GitHub-SSO": "required; url=\(Self.ssoURL)"], fixture: "github/error-saml-enforced.json")
        guard case let .organizationRestricted(restriction) = error else {
            Issue.record("应为 .organizationRestricted，实际 \(error)")
            return
        }
        #expect(restriction.kind == .samlEnforced)
        #expect(restriction.organization == "acme-corp")
        #expect(restriction.authorizationURL?.absoluteString == Self.ssoURL)
        #expect(error.reason == .permission)
    }

    @Test("REST 403：只有 SAML 的消息、没有头 → SAML，没有地址也没有组织名")
    func restSAMLMessageOnly() {
        let error = classify(403, fixture: "github/error-saml-enforced.json")
        #expect(error == .organizationRestricted(OrganizationAccessRestriction(kind: .samlEnforced, message: Self.samlMessage)))
    }

    @Test("普通 403、限流的 403 不受影响；列表接口的 partial-results 头不算被挡")
    func unrelated() {
        #expect(classify(403, fixture: "github/error-forbidden.json") == .forbidden(message: "Resource not accessible by integration"))
        #expect(classify(403, headers: ["X-GitHub-SSO": "partial-results; organizations=21955855,20582480"],
                         fixture: "github/error-forbidden.json") == .forbidden(message: "Resource not accessible by integration"))
        #expect(classify(403, headers: ["X-RateLimit-Remaining": "0"], fixture: "github/error-oauth-app-restricted.json").reason == .rateLimited)
        #expect(OrganizationAccessRestriction.detect(message: nil) == nil)
        #expect(OrganizationAccessRestriction.detect(message: "Must have admin rights to Repository.") == nil)
    }

    @Test("GraphQL FORBIDDEN：OAuth App 限制按消息认；saml_failure 认成 SAML；其余照旧 forbidden")
    func graphQL() throws {
        let decoder = JSONCoding.decoder
        func errors(_ json: String) throws -> [GitHubDTO.GraphQLError] {
            try decoder.decode(GitHubDTO.GraphQLResponse<GitHubDTO.RollupRepository>.self, from: Data(json.utf8)).errors ?? []
        }
        let oauth = try errors(#"{"data":{"repository":null},"errors":[{"type":"FORBIDDEN","path":["repository"],"extensions":{"saml_failure":false},"message":"Although you appear to have the correct authorization credentials, the `nginxui` organization has enabled OAuth App access restrictions, meaning that data access to third-parties is limited."}]}"#)
        guard case let .organizationRestricted(restriction) = GitHubClient.graphQLError(oauth) else {
            Issue.record("应为 .organizationRestricted")
            return
        }
        #expect(restriction.kind == .oauthAppNotApproved)
        #expect(restriction.organization == "nginxui")

        let saml = try errors(#"{"data":{"repository":null},"errors":[{"type":"FORBIDDEN","path":["repository"],"extensions":{"saml_failure":true},"message":"`acme-corp` forbids access via a personal access token (classic). Please use a GitHub App, OAuth App, or a personal access token with fine-grained permissions."}]}"#)
        guard case let .organizationRestricted(samlRestriction) = GitHubClient.graphQLError(saml) else {
            Issue.record("应为 .organizationRestricted")
            return
        }
        #expect(samlRestriction.kind == .samlEnforced)
        #expect(samlRestriction.organization == "acme-corp")
        #expect(samlRestriction.authorizationURL == nil)

        let plain = try errors(#"{"errors":[{"type":"FORBIDDEN","message":"Resource not accessible by integration"}]}"#)
        #expect(GitHubClient.graphQLError(plain) == .forbidden(message: "Resource not accessible by integration"))
    }

    @Test("组织名：只取 login 允许的字符；SSO 地址里 /orgs/<org>/")
    func organizationName() throws {
        #expect(OrganizationAccessRestriction.backtickedName(in: "the `uozi-tech` organization") == "uozi-tech")
        #expect(OrganizationAccessRestriction.backtickedName(in: "the `two words` organization") == nil)
        #expect(OrganizationAccessRestriction.backtickedName(in: "no backticks") == nil)
        #expect(OrganizationAccessRestriction.backtickedName(in: "unclosed `nginxui") == nil)
        #expect(OrganizationAccessRestriction.organization(inSSOURL: try #require(URL(string: Self.ssoURL))) == "acme-corp")
        #expect(OrganizationAccessRestriction.organization(inSSOURL: try #require(URL(string: "https://github.com/settings/tokens"))) == nil)
    }

    @Test("GraphQL 被组织挡住时不退回逐个 REST")
    func noRESTFallback() async throws {
        let server = StubServer()
        server.on("POST", "/graphql", body: #"{"data":{"repository":null},"errors":[{"type":"FORBIDDEN","message":"Although you appear to have the correct authorization credentials, the `nginxui` organization has enabled OAuth App access restrictions."}]}"#)
        let sha = String(repeating: "a", count: 40)
        let results = await TestEndpoints.gitHubClient(server).commitStatuses(owner: "nginxui", name: "nginx-ui", refs: [sha])
        #expect(throws: HostingError.self) { try results[sha]?.get() }
        #expect(server.requests.count == 1)
    }

    @Test("设置页地址按账号的网页地址拼（含 Enterprise）")
    func settingsURLs() throws {
        let dotCom = HostingEndpoint.gitHubDotCom
        #expect(dotCom.gitHubOAuthAppSettingsURL(clientID: "Ov23liAbc").absoluteString
                == "https://github.com/settings/connections/applications/Ov23liAbc")
        #expect(dotCom.gitHubTokenSettingsURL.absoluteString == "https://github.com/settings/tokens")
        #expect(dotCom.gitHubOrganizationSSOURL(organization: "acme-corp").absoluteString == "https://github.com/orgs/acme-corp/sso")
        let enterprise = try #require(HostingEndpoint.gitHubEnterprise("https://github.example.com:8443"))
        #expect(enterprise.gitHubOAuthAppSettingsURL(clientID: "abc").absoluteString
                == "https://github.example.com:8443/settings/connections/applications/abc")
        let cloud = try #require(HostingEndpoint.gitHubEnterprise("https://acme.ghe.com"))
        #expect(cloud.gitHubTokenSettingsURL.absoluteString == "https://acme.ghe.com/settings/tokens")
    }
}
