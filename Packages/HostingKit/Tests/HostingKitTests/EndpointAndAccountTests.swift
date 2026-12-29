import Foundation
import Testing
@testable import HostingKit

@Suite("端点归一化")
struct HostingEndpointTests {
    @Test("github.com 固定地址")
    func dotCom() {
        let endpoint = HostingEndpoint.gitHubDotCom
        #expect(endpoint.platform == .github)
        #expect(endpoint.endpointString == "https://api.github.com")
        #expect(endpoint.webURL.absoluteString == "https://github.com")
        #expect(endpoint.webHost == "github.com")
        #expect(endpoint.webPort == nil)
    }

    @Test("Gitea 归一化为 <origin>/api/v1 并保留非标准端口", arguments: [
        ("https://git.example.com:3000", "https://git.example.com:3000/api/v1", "https://git.example.com:3000"),
        ("https://git.example.com:3000/api/v1", "https://git.example.com:3000/api/v1", "https://git.example.com:3000"),
        ("https://git.example.com:3000/api/v1/", "https://git.example.com:3000/api/v1", "https://git.example.com:3000"),
        ("https://Git.Example.com:3000/jacky/uGit?tab=1#readme", "https://git.example.com:3000/api/v1", "https://git.example.com:3000"),
        ("git.example.com:3000", "https://git.example.com:3000/api/v1", "https://git.example.com:3000"),
        ("https://git.example.com:443", "https://git.example.com/api/v1", "https://git.example.com"),
        ("http://192.168.1.10:80/", "http://192.168.1.10/api/v1", "http://192.168.1.10"),
        ("http://192.168.1.10:8080", "http://192.168.1.10:8080/api/v1", "http://192.168.1.10:8080"),
    ])
    func gitea(input: String, api: String, web: String) throws {
        let endpoint = try #require(HostingEndpoint.gitea(input))
        #expect(endpoint.platform == .gitea)
        #expect(endpoint.endpointString == api)
        #expect(endpoint.webURL.absoluteString == web)
    }

    @Test("Gitea 端口进入 webPort，供账号匹配使用")
    func giteaPort() throws {
        let endpoint = try #require(HostingEndpoint.gitea("https://git.example.com:3000"))
        #expect(endpoint.webHost == "git.example.com")
        #expect(endpoint.webPort == 3000)
    }

    @Test("非法输入返回 nil", arguments: ["", "   ", "ftp://host", "ssh://git@host/x", "https://"])
    func invalid(input: String) {
        #expect(HostingEndpoint.gitea(input) == nil)
        #expect(HostingEndpoint.gitHubEnterprise(input) == nil)
    }

    @Test("GitHub Enterprise Server：<origin>/api/v3")
    func enterpriseServer() throws {
        let endpoint = try #require(HostingEndpoint.gitHubEnterprise("https://github.corp.example.com/org/repo"))
        #expect(endpoint.platform == .githubEnterprise)
        #expect(endpoint.endpointString == "https://github.corp.example.com/api/v3")
        #expect(endpoint.webURL.absoluteString == "https://github.corp.example.com")

        let withPort = try #require(HostingEndpoint.gitHubEnterprise("github.corp.example.com:8443"))
        #expect(withPort.endpointString == "https://github.corp.example.com:8443/api/v3")
    }

    @Test("GHE.com 云实例：api.<tenant>.ghe.com")
    func gheDotCom() throws {
        let endpoint = try #require(HostingEndpoint.gitHubEnterprise("https://acme.ghe.com"))
        #expect(endpoint.endpointString == "https://api.acme.ghe.com")
        #expect(endpoint.webURL.absoluteString == "https://acme.ghe.com")
        #expect(HostingEndpoint.gitHubEnterprise("https://api.acme.ghe.com") == endpoint)
    }

    @Test("把 github.com 当 Enterprise 输入时返回 github.com")
    func enterpriseIsDotCom() {
        #expect(HostingEndpoint.gitHubEnterprise("https://github.com") == .gitHubDotCom)
        #expect(HostingEndpoint.gitHubEnterprise("api.github.com") == .gitHubDotCom)
    }

    @Test("从 Electron 版持久化的 endpoint 字符串迁移")
    func storedEndpoint() throws {
        #expect(HostingEndpoint(storedEndpoint: "https://api.github.com", isGitea: false) == .gitHubDotCom)
        let ghes = try #require(HostingEndpoint(storedEndpoint: "https://github.corp.example.com/api/v3", isGitea: false))
        #expect(ghes.platform == .githubEnterprise)
        #expect(ghes.endpointString == "https://github.corp.example.com/api/v3")
        let gitea = try #require(HostingEndpoint(storedEndpoint: "https://git.example.com:3000/api/v1", isGitea: true))
        #expect(gitea.endpointString == "https://git.example.com:3000/api/v1")
        #expect(gitea.webPort == 3000)
    }

    @Test("Keychain 服务名与 Electron 版一致")
    func keychainService() throws {
        #expect(HostingEndpoint.gitHubDotCom.keychainService() == "uGit - https://api.github.com")
        let gitea = try #require(HostingEndpoint.gitea("https://git.example.com:3000"))
        #expect(gitea.keychainService() == "uGit - https://git.example.com:3000/api/v1")
        #expect(gitea.keychainService(isDevelopmentBuild: true) == "uGit Dev - https://git.example.com:3000/api/v1")
    }

    @Test("端点 Codable 往返")
    func codable() throws {
        let endpoint = try #require(HostingEndpoint.gitea("https://git.example.com:3000"))
        let data = try JSONEncoder().encode(endpoint)
        #expect(try JSONDecoder().decode(HostingEndpoint.self, from: data) == endpoint)
    }
}

@Suite("账号模型")
struct HostingAccountTests {
    let account = HostingAccount(
        endpoint: .gitHubDotCom,
        login: "Octocat",
        id: 583231,
        name: "  ",
        avatarURL: URL(string: "https://avatars.githubusercontent.com/u/583231"),
        emails: [
            HostingEmail(email: "octo@github.com", isVerified: true, isPrimary: true),
            HostingEmail(email: "unverified@example.com", isVerified: false),
        ],
        token: "secret-token"
    )

    @Test("Codable 不写 token，解码后 token 为空")
    func codableOmitsToken() throws {
        let data = try JSONEncoder().encode(account)
        let json = try #require(String(data: data, encoding: .utf8))
        #expect(!json.contains("secret-token"))
        let decoded = try JSONDecoder().decode(HostingAccount.self, from: data)
        #expect(decoded.token == "")
        #expect(decoded.withToken("secret-token") == account)
    }

    @Test("token 种类与过期时间随资料保存；旧数据没有这两个字段时按 PAT 读")
    func tokenKind() throws {
        var oauth = account
        oauth.tokenKind = .oauth
        oauth.tokenExpiresAt = Date(timeIntervalSince1970: 1_800_000_000)
        let decoded = try JSONDecoder().decode(HostingAccount.self, from: JSONEncoder().encode(oauth))
        #expect(decoded.tokenKind == .oauth)
        #expect(decoded.tokenExpiresAt == oauth.tokenExpiresAt)

        let legacy = #"{"endpoint":{"platform":"gitea","apiURL":"https://git.example.com/api/v1","webURL":"https://git.example.com"},"login":"jacky","id":7,"emails":[]}"#
        let old = try JSONDecoder().decode(HostingAccount.self, from: Data(legacy.utf8))
        #expect(old.tokenKind == .personalAccessToken)
        #expect(old.tokenExpiresAt == nil)
    }

    @Test("friendlyName 在 name 为空白时退回 login")
    func friendlyName() {
        #expect(account.friendlyName == "Octocat")
        var named = account
        named.name = "The Octocat"
        #expect(named.friendlyName == "The Octocat")
    }

    @Test("邮箱归属：已验证邮箱与 GitHub 隐私邮箱", arguments: [
        ("octo@github.com", true),
        ("OCTO@GitHub.com", true),
        ("unverified@example.com", false),
        ("583231+octocat@users.noreply.github.com", true),
        ("octocat@users.noreply.github.com", true),
        ("1+octocat@users.noreply.github.com", false),
        ("someone@else.com", false),
    ])
    func attributable(email: String, expected: Bool) {
        #expect(account.isAttributable(email: email) == expected)
    }

    @Test("Enterprise 隐私邮箱域名用实例 host；Gitea 没有隐私邮箱")
    func stealthHost() throws {
        let ghes = HostingAccount(endpoint: TestEndpoints.ghes, login: "me", id: 9, token: "t")
        #expect(ghes.isAttributable(email: "9+me@users.noreply.github.corp.example.com"))
        #expect(!ghes.isAttributable(email: "9+me@users.noreply.github.com"))
        let gitea = HostingAccount(endpoint: TestEndpoints.gitea, login: "me", id: 9, token: "t")
        #expect(gitea.stealthEmailHost == nil)
        #expect(!gitea.isAttributable(email: "me@users.noreply.github.com"))
    }
}

@Suite("模型持久化")
struct ModelCodableTests {
    @Test("仓库（含 parent）与 PR Codable 往返，供 App 缓存")
    func roundTrip() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World", fixture: "github/repo-detail.json")
        server.on("GET", "/repos/octocat/Hello-World/pulls/1347", fixture: "github/pull.json")
        let client = TestEndpoints.gitHubClient(server)
        let repo = try await client.repository(owner: "octocat", name: "Hello-World")
        let pr = try await client.pullRequest(owner: "octocat", name: "Hello-World", number: 1347)

        let decodedRepo = try JSONDecoder().decode(HostingRepository.self, from: JSONEncoder().encode(repo))
        #expect(decodedRepo == repo)
        #expect(decodedRepo.parent?.fullName == "upstream/Hello-World")
        let decodedPR = try JSONDecoder().decode(HostingPullRequest.self, from: JSONEncoder().encode(pr))
        #expect(decodedPR == pr)
    }
}
