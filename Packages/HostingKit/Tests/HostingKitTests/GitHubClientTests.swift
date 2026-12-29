import Foundation
import Testing
@testable import HostingKit

@Suite("GitHubClient")
struct GitHubClientTests {
    private let json = ["Content-Type": "application/json"]

    @Test("当前账号 + 邮箱；Bearer 认证与 User-Agent")
    func authenticatedAccount() async throws {
        let server = StubServer()
        server.on("GET", "/user", fixture: "github/user.json")
        server.on("GET", "/user/emails", fixture: "github/emails.json")

        let account = try await TestEndpoints.gitHubClient(server, token: "gho_abc").authenticatedAccount()
        #expect(account.login == "octocat")
        #expect(account.id == 583231)
        #expect(account.name == "The Octocat")
        #expect(account.avatarURL?.absoluteString == "https://avatars.githubusercontent.com/u/583231?v=4")
        #expect(account.token == "gho_abc")
        #expect(account.endpoint == .gitHubDotCom)
        #expect(account.emails.count == 3)
        #expect(account.emails[0] == HostingEmail(email: "octocat@github.com", isVerified: true, isPrimary: true, visibility: .public))
        #expect(account.emails[2].isVerified == false)

        let request = try #require(server.requests(to: "/user").first)
        #expect(request.header("Authorization") == "Bearer gho_abc")
        #expect(request.header("User-Agent") == "uGit/4.0.0-test")
        #expect(request.header("Accept") == "application/vnd.github+json")
    }

    @Test("邮箱接口失败不影响登录")
    func emailsFailureTolerated() async throws {
        let server = StubServer()
        server.on("GET", "/user", fixture: "github/user.json")
        server.on("GET", "/user/emails", status: 404, fixture: "github/error-not-found.json")
        let account = try await TestEndpoints.gitHubClient(server).authenticatedAccount()
        #expect(account.emails.isEmpty)
    }

    @Test("token 无效抛 unauthorized")
    func badCredentials() async throws {
        let server = StubServer()
        server.on("GET", "/user", status: 401, fixture: "github/error-bad-credentials.json")
        await #expect(throws: HostingError.unauthorized(message: "Bad credentials")) {
            _ = try await TestEndpoints.gitHubClient(server).authenticatedAccount()
        }
    }

    @Test("仓库列表按 Link 头逐页推送，过滤 owner 为 null 的仓库，不跟随跨域链接")
    func userRepositoriesPaging() async throws {
        let server = StubServer()
        server.on("GET", "/user/repos", headers: json.merging(["Link": #"<https://api.github.com/user/repos?per_page=100&page=2>; rel="next""#]) { $1 }, fixture: "github/repos-page1.json")
        server.on("GET", "/user/repos", query: ["page": "2"], headers: json.merging(["Link": #"<https://evil.example.com/user/repos?page=3>; rel="next""#]) { $1 }, fixture: "github/repos-page2.json")

        var pages: [[HostingRepository]] = []
        for try await page in TestEndpoints.gitHubClient(server).userRepositories() {
            pages.append(page)
        }
        #expect(pages.count == 2)
        #expect(pages[0].map(\.fullName) == ["octocat/Hello-World", "github/secret"])
        #expect(pages[1].map(\.fullName) == ["octocat/Spoon-Knife"])
        #expect(server.requests.count == 2)
        #expect(server.requests[0].query["per_page"] == "100")

        let secret = pages[0][1]
        #expect(secret.isPrivate)
        #expect(secret.isArchived)
        #expect(secret.owner.kind == .organization)
        #expect(secret.pushedAt == JSONCoding.date("2024-02-01T08:00:00.123Z"))
        #expect(secret.sshURL == "git@github.com:github/secret.git")
    }

    @Test("仓库详情：parent 与 permissions")
    func repositoryDetail() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World", fixture: "github/repo-detail.json")
        let repo = try await TestEndpoints.gitHubClient(server).repository(owner: "octocat", name: "Hello-World")
        #expect(repo.fullName == "octocat/Hello-World")
        #expect(repo.isFork)
        #expect(repo.defaultBranch == "master")
        #expect(repo.cloneURL?.absoluteString == "https://github.com/octocat/Hello-World.git")
        #expect(repo.htmlURL?.absoluteString == "https://github.com/octocat/Hello-World")
        #expect(repo.permissions == HostingRepositoryPermissions(admin: false, push: true, pull: true))
        let parent = try #require(repo.parent)
        #expect(parent.fullName == "upstream/Hello-World")
        #expect(parent.owner.kind == .organization)
        #expect(parent.parent == nil)
    }

    @Test("仓库不存在抛 notFound")
    func repositoryNotFound() async throws {
        let server = StubServer()
        server.on("GET", "/repos/a/b", status: 404, fixture: "github/error-not-found.json")
        await #expect(throws: HostingError.notFound) {
            _ = try await TestEndpoints.gitHubClient(server).repository(owner: "a", name: "b")
        }
    }

    @Test("Enterprise 请求走 <origin>/api/v3")
    func enterpriseBaseURL() async throws {
        let server = StubServer()
        server.on("GET", "/api/v3/repos/octocat/Hello-World", fixture: "github/repo-detail.json")
        let client = TestEndpoints.gitHubClient(server, endpoint: TestEndpoints.ghes)
        _ = try await client.repository(owner: "octocat", name: "Hello-World")
        #expect(server.requests.first?.url.host() == "github.corp.example.com")
    }

    @Test("open PR 全部分页取回")
    func openPullRequests() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/pulls", headers: json.merging(["Link": #"<https://api.github.com/repos/o/r/pulls?state=open&per_page=100&page=2>; rel="next""#]) { $1 }, fixture: "github/pulls-open-page1.json")
        server.on("GET", "/repos/o/r/pulls", query: ["page": "2"], fixture: "github/pulls-open-page2.json")
        let prs = try await TestEndpoints.gitHubClient(server).openPullRequests(owner: "o", name: "r")
        #expect(prs.map(\.number) == [3, 2, 1])
        #expect(server.requests[0].query["state"] == "open")
        #expect(prs[0].body == "")
        #expect(prs[0].head.ref == "topic-3")
        #expect(prs[0].head.repository == nil)
    }

    @Test("更新过的 PR：倒序翻页，最后一条早于 since 即停，并按 since 过滤")
    func updatedPullRequests() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/pulls", headers: json.merging(["Link": #"<https://api.github.com/repos/o/r/pulls?state=all&sort=updated&direction=desc&per_page=10&page=2>; rel="next""#]) { $1 }, fixture: "github/pulls-updated-page1.json")
        server.on("GET", "/repos/o/r/pulls", query: ["page": "2"], headers: json.merging(["Link": #"<https://api.github.com/repos/o/r/pulls?state=all&sort=updated&direction=desc&per_page=10&page=3>; rel="next""#]) { $1 }, fixture: "github/pulls-updated-page2.json")

        let since = Date.iso("2024-06-01T00:00:00Z")
        let prs = try await TestEndpoints.gitHubClient(server).pullRequests(owner: "o", name: "r", updatedSince: since)
        #expect(prs.map(\.number) == [10, 9, 8, 7])
        #expect(prs[2].state == .closed)
        #expect(server.requests.count == 2, "第 2 页最后一条早于 since，不应再请求第 3 页")
        let first = server.requests[0].query
        #expect(first["sort"] == "updated")
        #expect(first["direction"] == "desc")
        #expect(first["state"] == "all")
        #expect(first["per_page"] == "10")
    }

    @Test("更新过的 PR 超过上限抛 tooManyResults")
    func updatedPullRequestsLimit() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/pulls", headers: json.merging(["Link": #"<https://api.github.com/repos/o/r/pulls?page=2>; rel="next""#]) { $1 }, fixture: "github/pulls-updated-page1.json")
        await #expect(throws: HostingError.tooManyResults(limit: 2)) {
            _ = try await TestEndpoints.gitHubClient(server).pullRequests(owner: "o", name: "r", updatedSince: .distantPast, maxResults: 2)
        }
    }

    @Test("单个 PR：merged_at 有值即 merged，head 来自 fork")
    func pullRequest() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World/pulls/1347", fixture: "github/pull.json")
        let pr = try await TestEndpoints.gitHubClient(server).pullRequest(owner: "octocat", name: "Hello-World", number: 1347)
        #expect(pr.number == 1347)
        #expect(pr.state == .merged)
        #expect(pr.title == "Amazing new feature")
        #expect(pr.author?.login == "octocat")
        #expect(pr.head.repository?.fullName == "contributor/Hello-World")
        #expect(pr.base.ref == "master")
        #expect(pr.htmlURL?.absoluteString == "https://github.com/octocat/Hello-World/pull/1347")
        #expect(pr.mergedAt == Date.iso("2011-01-26T19:01:12Z"))
    }

    @Test("创建 PR：请求体字段与草稿")
    func createPullRequest() async throws {
        let server = StubServer()
        server.on("POST", "/repos/octocat/Hello-World/pulls", status: 201, fixture: "github/pull-created.json")
        let pr = try await TestEndpoints.gitHubClient(server).createPullRequest(
            owner: "octocat",
            name: "Hello-World",
            CreatePullRequestRequest(base: "main", head: "feature/x", title: "feat: 新功能", body: "正文", isDraft: true)
        )
        #expect(pr.number == 1348)
        #expect(pr.isDraft)
        let body = try #require(server.requests.first?.jsonBody)
        #expect(body["base"] as? String == "main")
        #expect(body["head"] as? String == "feature/x")
        #expect(body["title"] as? String == "feat: 新功能")
        #expect(body["body"] as? String == "正文")
        #expect(body["draft"] as? Bool == true)
        #expect(server.requests.first?.header("Content-Type") == "application/json")
    }

    @Test("创建 PR 失败：422 带具体原因")
    func createPullRequestValidation() async throws {
        let server = StubServer()
        server.on("POST", "/repos/o/r/pulls", status: 422, fixture: "github/error-validation.json")
        await #expect(throws: HostingError.http(status: 422, message: "Validation Failed: A pull request already exists for octocat:feature/x.")) {
            _ = try await TestEndpoints.gitHubClient(server).createPullRequest(owner: "o", name: "r", CreatePullRequestRequest(base: "main", head: "feature/x", title: "t"))
        }
    }

    // MARK: CI

    @Test("CI：statuses 与 check runs 合并，同名 check run 只留最新，failure 优先")
    func commitStatusMerged() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/commits/feature%2Fx/status", fixture: "github/combined-status.json")
        server.on("GET", "/repos/o/r/commits/feature%2Fx/check-runs", fixture: "github/check-runs.json")

        let summary = try #require(try await TestEndpoints.gitHubClient(server).commitStatus(owner: "o", name: "r", ref: "feature/x"))
        #expect(summary.state == .failure)
        #expect(summary.checks.map(\.name) == ["ci/jenkins", "security/scan", "build", "lint", "deploy"])
        #expect(summary.checks.map(\.state) == [.success, .failure, .success, .success, .pending])

        let scan = summary.checks[1]
        #expect(scan.source == .status)
        #expect(scan.rawState == "error")
        #expect(scan.targetURL == nil)

        let build = summary.checks[2]
        #expect(build.source == .checkRun)
        #expect(build.description == "Rerun passed")
        #expect(build.appName == "GitHub Actions")
        #expect(build.targetURL?.absoluteString == "https://github.com/octocat/Hello-World/runs/101")
        #expect(build.completedAt == Date.iso("2024-05-01T11:03:00Z"))

        #expect(summary.checks[3].rawState == "skipped")
        #expect(summary.checks[3].targetURL?.absoluteString == "https://example.com/details/102", "html_url 为空时用 details_url")
        #expect(summary.counts[.success] == 3)
        #expect(server.requests.allSatisfy { $0.query["per_page"] == "100" })
    }

    @Test("CI：都为空时返回 nil")
    func commitStatusEmpty() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/commits/abc/status", fixture: "github/combined-status-empty.json")
        server.on("GET", "/repos/o/r/commits/abc/check-runs", fixture: "github/check-runs-empty.json")
        #expect(try await TestEndpoints.gitHubClient(server).commitStatus(owner: "o", name: "r", ref: "abc") == nil)
    }

    @Test("CI：check runs 无权限（403）时仍用 statuses")
    func commitStatusCheckRunsForbidden() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/commits/abc/status", fixture: "github/combined-status.json")
        server.on("GET", "/repos/o/r/commits/abc/check-runs", status: 403, fixture: "github/error-forbidden.json")
        let summary = try #require(try await TestEndpoints.gitHubClient(server).commitStatus(owner: "o", name: "r", ref: "abc"))
        #expect(summary.checks.count == 2)
        #expect(summary.state == .failure)
    }

    @Test("CI：两边都失败时抛错")
    func commitStatusBothFail() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/commits/abc/status", status: 404, fixture: "github/error-not-found.json")
        server.on("GET", "/repos/o/r/commits/abc/check-runs", status: 404, fixture: "github/error-not-found.json")
        await #expect(throws: HostingError.notFound) {
            _ = try await TestEndpoints.gitHubClient(server).commitStatus(owner: "o", name: "r", ref: "abc")
        }
    }

    @Test("CI：任一边 401 / 限流都直接抛出")
    func commitStatusAuthFailurePropagates() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/commits/abc/status", fixture: "github/combined-status.json")
        server.on("GET", "/repos/o/r/commits/abc/check-runs", status: 401, fixture: "github/error-bad-credentials.json")
        await #expect(throws: HostingError.unauthorized(message: "Bad credentials")) {
            _ = try await TestEndpoints.gitHubClient(server).commitStatus(owner: "o", name: "r", ref: "abc")
        }

        let limited = StubServer()
        limited.on("GET", "/repos/o/r/commits/abc/status", status: 403, headers: ["x-ratelimit-remaining": "0", "x-ratelimit-reset": "1717203600"], fixture: "github/error-rate-limit.json")
        limited.on("GET", "/repos/o/r/commits/abc/check-runs", fixture: "github/check-runs.json")
        await #expect(throws: HostingError.rateLimited(resetAt: Date(timeIntervalSince1970: 1_717_203_600))) {
            _ = try await TestEndpoints.gitHubClient(limited).commitStatus(owner: "o", name: "r", ref: "abc")
        }
    }

    // MARK: 其它

    @Test("按 login 查用户；不存在返回 nil")
    func userLookup() async throws {
        let server = StubServer()
        server.on("GET", "/users/hubot", fixture: "github/user-lookup.json")
        server.on("GET", "/users/nobody", status: 404, fixture: "github/error-not-found.json")
        let client = TestEndpoints.gitHubClient(server)
        let hubot = try #require(try await client.user(login: "hubot"))
        #expect(hubot.kind == .bot)
        #expect(hubot.name == nil)
        #expect(try await client.user(login: "nobody") == nil)
    }

    @Test("fork")
    func fork() async throws {
        let server = StubServer()
        server.on("POST", "/repos/upstream/Hello-World/forks", status: 202, fixture: "github/repo-detail.json")
        let repo = try await TestEndpoints.gitHubClient(server).fork(owner: "upstream", name: "Hello-World")
        #expect(repo.fullName == "octocat/Hello-World")
        #expect(server.requests.first?.method == "POST")
    }

    @Test("组织列表与在组织下发布仓库")
    func organizationsAndCreateRepository() async throws {
        let server = StubServer()
        server.on("GET", "/user/orgs", fixture: "github/orgs.json")
        server.on("POST", "/orgs/github/repos", status: 201, fixture: "github/repo-detail.json")
        server.on("POST", "/user/repos", status: 201, fixture: "github/repo-detail.json")
        let client = TestEndpoints.gitHubClient(server)

        let orgs = try await client.organizations()
        #expect(orgs.map(\.login) == ["github"])
        #expect(orgs[0].kind == .organization)

        _ = try await client.createRepository(CreateRepositoryRequest(name: "new", description: "d", isPrivate: true, organization: "github"))
        let body = try #require(server.requests(to: "/orgs/github/repos").first?.jsonBody)
        #expect(body["name"] as? String == "new")
        #expect(body["private"] as? Bool == true)
        #expect(body["description"] as? String == "d")

        _ = try await client.createRepository(CreateRepositoryRequest(name: "mine"))
        #expect(server.requests(to: "/user/repos").count == 1)
    }

    @Test("HostingClients 按平台选择实现")
    func factory() {
        let config = HostingClientConfiguration(transport: ScriptedTransport([]), appVersion: "1")
        #expect(HostingClients.client(endpoint: .gitHubDotCom, token: "", configuration: config) is GitHubClient)
        #expect(HostingClients.client(endpoint: TestEndpoints.ghes, token: "", configuration: config) is GitHubClient)
        #expect(HostingClients.client(endpoint: TestEndpoints.gitea, token: "", configuration: config) is GiteaClient)
    }

    @Test("已结束的 PR：state=closed、按更新倒序按页取；merged_at 区分已合并 / 已关闭")
    func closedPullRequests() async throws {
        let server = StubServer()
        server.on("GET", "/repos/o/r/pulls", fixture: "github/pulls-closed.json")
        let prs = try await TestEndpoints.gitHubClient(server).closedPullRequests(owner: "o", name: "r", page: 2, limit: 30)
        #expect(prs.map(\.state) == [.merged, .closed])
        let query = try #require(server.requests.first?.query)
        #expect(query["state"] == "closed")
        #expect(query["sort"] == "updated")
        #expect(query["direction"] == "desc")
        #expect(query["per_page"] == "30")
        #expect(query["page"] == "2")
    }
}

@Suite("GitHub：CI 批量查询（GraphQL）")
struct GitHubCommitStatusBatchTests {
    static let a = String(repeating: "a", count: 40)
    static let b = String(repeating: "b", count: 40)
    static let c = String(repeating: "c", count: 40)

    static let d = String(repeating: "d", count: 40)
    static let e = String(repeating: "e", count: 40)
    static let f = String(repeating: "f", count: 40)

    @Test("完整 sha 一次 GraphQL 只查总结论；分支名等 ref 逐个走 REST（带明细）")
    func graphQLBatch() async throws {
        let server = StubServer()
        server.on("POST", "/graphql", fixture: "github/graphql-rollups.json")
        server.on("GET", "/repos/o/r/commits/feature%2Fx/status", fixture: "github/combined-status.json")
        server.on("GET", "/repos/o/r/commits/feature%2Fx/check-runs", fixture: "github/check-runs.json")

        let refs = [Self.a, Self.b, Self.a, Self.c, Self.d, Self.e, Self.f, "feature/x"]
        let results = await TestEndpoints.gitHubClient(server).commitStatuses(owner: "o", name: "r", refs: refs)
        #expect(server.requests(to: "/graphql").count == 1)
        #expect(server.requests.count == 3, "1 个 GraphQL + feature/x 的 2 个 REST")

        let request = try #require(server.requests(to: "/graphql").first)
        let variables = request.jsonBody?["variables"] as? [String: String]
        #expect(variables == ["owner": "o", "name": "r"])
        let query = try #require(request.jsonBody?["query"] as? String)
        #expect(query.contains("c0: object(oid: \"\(Self.a)\")"))
        #expect(query.contains("c5: object(oid: \"\(Self.f)\")"))
        #expect(query.contains("statusCheckRollup { state }"))
        #expect(!query.contains("contexts"), "列表只要总结论，不取每项检查")
        #expect(!query.contains("feature"))

        #expect(try results[Self.a]?.get() == .stateOnly(.failure))
        #expect(try results[Self.a]?.get()?.checksIncluded == false)
        #expect(try results[Self.b]?.get() == .some(nil), "没有任何检查")
        #expect(try results[Self.c]?.get() == .some(nil), "查不到的提交当作没有检查")
        #expect(try results[Self.d]?.get()?.state == .pending, "EXPECTED：要求了但还没上报")
        #expect(try results[Self.e]?.get()?.state == .success)
        #expect(try results[Self.f]?.get()?.state == .failure, "ERROR")

        let rest = try #require(try results["feature/x"]?.get())
        #expect(rest.checksIncluded)
        #expect(rest.checks.count == 5)
        #expect(results.count == 7)
    }

    @Test("旧数据没有 checksIncluded 时按完整明细解码")
    func summaryDecodesWithoutFlag() throws {
        let json = Data(#"{"state":"success","checks":[]}"#.utf8)
        #expect(try JSONDecoder().decode(CommitStatusSummary.self, from: json).checksIncluded)
    }

    @Test("GraphQL 不可用时退回逐个 REST")
    func fallsBackToREST() async throws {
        let server = StubServer()
        server.on("POST", "/graphql", body: #"{"errors":[{"message":"Field 'statusCheckRollup' doesn't exist on type 'Commit'"}]}"#)
        server.on("GET", "/repos/o/r/commits/\(Self.a)/status", fixture: "github/combined-status.json")
        server.on("GET", "/repos/o/r/commits/\(Self.a)/check-runs", fixture: "github/check-runs.json")
        let results = await TestEndpoints.gitHubClient(server).commitStatuses(owner: "o", name: "r", refs: [Self.a])
        #expect(try results[Self.a]?.get()?.checks.count == 5)
        #expect(server.requests(to: "/repos/o/r/commits/\(Self.a)/status").count == 1)
    }

    @Test("401 / 限流交给调用方，不退回 REST")
    func authAndRateLimitPropagate() async throws {
        let unauthorized = StubServer()
        unauthorized.on("POST", "/graphql", status: 401, fixture: "github/error-bad-credentials.json")
        let denied = await TestEndpoints.gitHubClient(unauthorized).commitStatuses(owner: "o", name: "r", refs: [Self.a, Self.b])
        #expect(throws: HostingError.unauthorized(message: "Bad credentials")) { try denied[Self.a]?.get() }
        #expect(throws: HostingError.unauthorized(message: "Bad credentials")) { try denied[Self.b]?.get() }
        #expect(unauthorized.requests.count == 1)

        let limited = StubServer()
        limited.on("POST", "/graphql", body: #"{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}"#)
        let throttled = await TestEndpoints.gitHubClient(limited).commitStatuses(owner: "o", name: "r", refs: [Self.a])
        #expect(throws: HostingError.rateLimited(resetAt: nil)) { try throttled[Self.a]?.get() }
        #expect(limited.requests.count == 1)
    }

    @Test("Enterprise Server 的 GraphQL 在 <origin>/api/graphql")
    func enterpriseGraphQLURL() async throws {
        let server = StubServer()
        server.on("POST", "/api/graphql", fixture: "github/graphql-rollups.json")
        let results = await TestEndpoints.gitHubClient(server, endpoint: TestEndpoints.ghes).commitStatuses(owner: "o", name: "r", refs: [Self.a])
        #expect(try results[Self.a]?.get()?.state == .failure)
        #expect(HostingEndpoint.gitHubDotCom.gitHubGraphQLURL.absoluteString == "https://api.github.com/graphql")
        #expect(HostingEndpoint.gitHubEnterprise("https://acme.ghe.com")?.gitHubGraphQLURL.absoluteString == "https://api.acme.ghe.com/graphql")
    }
}
