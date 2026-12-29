import Foundation
import Testing
@testable import HostingKit

@Suite("GiteaClient")
struct GiteaClientTests {
    @Test("当前账号 + 邮箱；token 认证头；请求带非标准端口")
    func authenticatedAccount() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/user", fixture: "gitea/user.json")
        server.on("GET", "/api/v1/user/emails", fixture: "gitea/emails.json")

        let account = try await TestEndpoints.giteaClient(server, token: "pat-123").authenticatedAccount()
        #expect(account.platform == .gitea)
        #expect(account.login == "jacky")
        #expect(account.id == 7)
        #expect(account.name == "Jacky 杰")
        #expect(account.avatarURL?.absoluteString == "https://git.example.com:3000/avatars/abc123")
        #expect(account.token == "pat-123")
        #expect(account.emails.map(\.email) == ["jacky@example.com", "jacky@work.example.com"])
        #expect(account.emails[1].isVerified, "Gitea 不返回 verified 时视为已验证")
        #expect(account.isAttributable(email: "JACKY@work.example.com"))

        let request = try #require(server.requests(to: "/api/v1/user").first)
        #expect(request.header("Authorization") == "token pat-123")
        #expect(request.header("User-Agent") == "uGit/4.0.0-test")
        #expect(request.url.port == 3000)
    }

    @Test("旧版只有 username、空 full_name 与空头像")
    func legacyUser() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/user", fixture: "gitea/user-legacy.json")
        server.on("GET", "/api/v1/user/emails", status: 500, body: "oops")
        let account = try await TestEndpoints.giteaClient(server).authenticatedAccount()
        #expect(account.login == "old-style")
        #expect(account.name == nil)
        #expect(account.friendlyName == "old-style")
        #expect(account.avatarURL == nil)
        #expect(account.emails.isEmpty)
    }

    @Test("401 → unauthorized")
    func unauthorized() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/user", status: 401, fixture: "gitea/error-401.json")
        await #expect(throws: HostingError.unauthorized(message: "token is required")) {
            _ = try await TestEndpoints.giteaClient(server).authenticatedAccount()
        }
    }

    @Test("仓库列表：repos/search?uid=…&private=true，50 条一页直到短页")
    func userRepositoriesShortPage() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/user", fixture: "gitea/user.json")
        server.on("GET", "/api/v1/repos/search", query: ["page": "1"], fixture: "gitea/search-page1.json")
        server.on("GET", "/api/v1/repos/search", query: ["page": "2"], fixture: "gitea/search-page2.json")

        var pages: [[HostingRepository]] = []
        for try await page in TestEndpoints.giteaClient(server).userRepositories() {
            pages.append(page)
        }
        #expect(pages.map(\.count) == [50, 3])
        let searches = server.requests(to: "/api/v1/repos/search")
        #expect(searches.count == 2)
        #expect(searches[0].query == ["uid": "7", "private": "true", "page": "1", "limit": "50"])
        #expect(pages[0][1].isPrivate)
        #expect(pages[0][0].sshURL == "ssh://git@git.example.com:2222/jacky/repo-1.git")
    }

    @Test("服务端单页上限小于 50 时按 X-Total-Count 继续翻页")
    func userRepositoriesTotalCount() async throws {
        let server = StubServer()
        let headers = ["Content-Type": "application/json", "X-Total-Count": "35"]
        server.on("GET", "/api/v1/user", fixture: "gitea/user.json")
        server.on("GET", "/api/v1/repos/search", query: ["page": "1"], headers: headers, fixture: "gitea/search-capped-page1.json")
        server.on("GET", "/api/v1/repos/search", query: ["page": "2"], headers: headers, fixture: "gitea/search-capped-page2.json")
        let repos = try await TestEndpoints.giteaClient(server).allUserRepositories()
        #expect(repos.count == 35)
        #expect(server.requests(to: "/api/v1/repos/search").count == 2)
    }

    @Test("评论与行内评论接口不分页：超过 50 条也只请求一次，不重复")
    func commentsAreNotPaged() async throws {
        let server = StubServer()
        let pull = "/api/v1/repos/jacky/uGit/pulls/6"
        let comments = "/api/v1/repos/jacky/uGit/issues/6/comments"
        func list(_ ids: Range<Int>, _ extra: String = "") -> String {
            "[" + ids.map { #"{ "id": \#($0), "body": "c\#($0)", "created_at": "2024-06-03T11:00:00Z"\#(extra) }"# }.joined(separator: ",") + "]"
        }
        server.on("GET", comments, body: list(1000..<1120))
        server.on("GET", "\(pull)/reviews", body: #"[{ "id": 12, "state": "COMMENT", "body": "", "comments_count": 70 }]"#)
        server.on("GET", "\(pull)/reviews/12/comments", body: list(2000..<2070, #", "path": "a.swift", "position": 3"#))

        let all = try await TestEndpoints.giteaClient(server).pullRequestComments(owner: "jacky", name: "uGit", number: 6)
        #expect(all.count == 190)
        #expect(Set(all.map(\.id)).count == 190)
        for path in [comments, "\(pull)/reviews/12/comments"] {
            let requests = server.requests(to: path)
            #expect(requests.count == 1)
            #expect(requests.first?.query.isEmpty == true)
        }
    }

    @Test("服务端不理会 page、每页都给同一份时停止翻页，不重复收集", arguments: [nil, "500"])
    func stopsWhenPagesRepeat(totalCount: String?) async throws {
        let server = StubServer()
        var headers = ["Content-Type": "application/json"]
        headers["X-Total-Count"] = totalCount
        let body = "[" + (1...60).map { #"{ "id": \#($0), "name": "l\#($0)", "color": "ff0000" }"# }.joined(separator: ",") + "]"
        server.on("GET", "/api/v1/repos/jacky/uGit/labels", headers: headers, body: body)
        let labels = try await TestEndpoints.giteaClient(server).issueLabels(owner: "jacky", name: "uGit")
        #expect(labels.count == 60)
        #expect(server.requests.map { $0.query["page"] } == ["1", "2"])
    }

    @Test("仓库详情：fork parent、权限、空默认分支回落 main")
    func repositoryDetail() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit", fixture: "gitea/repo.json")
        let repo = try await TestEndpoints.giteaClient(server).repository(owner: "jacky", name: "uGit")
        #expect(repo.fullName == "jacky/uGit")
        #expect(repo.isPrivate)
        #expect(repo.isFork)
        #expect(!repo.hasIssues)
        #expect(repo.defaultBranch == "native")
        #expect(repo.cloneURL?.absoluteString == "https://git.example.com:3000/jacky/uGit.git")
        #expect(repo.sshURL == "ssh://git@git.example.com:2222/jacky/uGit.git")
        #expect(repo.permissions == HostingRepositoryPermissions(admin: true, push: true, pull: true))
        #expect(repo.pushedAt == Date.iso("2024-06-01T04:30:00Z"))
        let parent = try #require(repo.parent)
        #expect(parent.fullName == "uApps/uGit")
        #expect(parent.defaultBranch == "main")
    }

    @Test("open PR：page/limit 翻页")
    func openPullRequests() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls", query: ["page": "1"], fixture: "gitea/pulls-open-page1.json")
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls", query: ["page": "2"], fixture: "gitea/pulls-open-page2.json")
        let prs = try await TestEndpoints.giteaClient(server).openPullRequests(owner: "jacky", name: "uGit")
        #expect(prs.count == 52)
        #expect(prs.first?.number == 1)
        #expect(server.requests.allSatisfy { $0.query["state"] == "open" && $0.query["limit"] == "50" })
    }

    @Test("仓库关闭 PR 功能（404）时 open PR 为空")
    func openPullRequestsDisabled() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls", status: 404, fixture: "gitea/error-404.json")
        #expect(try await TestEndpoints.giteaClient(server).openPullRequests(owner: "jacky", name: "uGit").isEmpty)
    }

    @Test("更新过的 PR：sort=recentupdate，早于 since 的过滤掉，短页即停")
    func updatedPullRequests() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls", fixture: "gitea/pulls-updated.json")
        server.on("GET", "/api/v1/repos/jacky/uGit/git/refs/pull/8/head", body: Self.refs([8: "8888"]))
        let prs = try await TestEndpoints.giteaClient(server).pullRequests(owner: "jacky", name: "uGit", updatedSince: Date.iso("2024-06-01T00:00:00Z"))
        #expect(prs.map(\.number) == [9, 8])
        #expect(prs[1].state == .closed)
        let query = try #require(server.requests.first?.query)
        #expect(query["state"] == "all")
        #expect(query["sort"] == "recentupdate")
        #expect(server.requests(to: "/api/v1/repos/jacky/uGit/pulls").count == 1)
        #expect(prs[1].head.sha == "8888", "已结束的 PR 换成它自己的头提交")

        await #expect(throws: HostingError.tooManyResults(limit: 2)) {
            _ = try await TestEndpoints.giteaClient(server).pullRequests(owner: "jacky", name: "uGit", updatedSince: .distantPast, maxResults: 2)
        }
    }

    @Test("单个 PR：merged=true → merged；head 仓库为 null")
    func pullRequest() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls/5", fixture: "gitea/pull.json")
        server.on("GET", "/api/v1/repos/jacky/uGit/git/refs/pull/5/head", body: Self.refs([5: "5555"]))
        let pr = try await TestEndpoints.giteaClient(server).pullRequest(owner: "jacky", name: "uGit", number: 5)
        #expect(pr.number == 5)
        #expect(pr.state == .merged)
        #expect(pr.title == "WIP: 托管平台")
        #expect(pr.head.repository == nil)
        #expect(pr.base.repository?.fullName == "jacky/uGit")
        #expect(pr.updatedAt == Date.iso("2024-06-02T02:00:00Z"))
    }

    @Test("创建 PR：标题正文来自表单，不发 draft；number 缺失时用 index")
    func createPullRequest() async throws {
        let server = StubServer()
        server.on("POST", "/api/v1/repos/jacky/uGit/pulls", status: 201, fixture: "gitea/pull-created.json")
        let pr = try await TestEndpoints.giteaClient(server).createPullRequest(
            owner: "jacky",
            name: "uGit",
            CreatePullRequestRequest(base: "native", head: "feature/x", title: "feat: 新功能", body: "正文", isDraft: true)
        )
        #expect(pr.number == 6)
        #expect(pr.state == .open)
        let body = try #require(server.requests.first?.jsonBody)
        #expect(Set(body.keys) == ["base", "head", "title", "body"])
        #expect(body["title"] as? String == "feat: 新功能")
        #expect(body["body"] as? String == "正文")
    }

    @Test("创建 PR 冲突（409）")
    func createPullRequestConflict() async throws {
        let server = StubServer()
        server.on("POST", "/api/v1/repos/jacky/uGit/pulls", status: 409, fixture: "gitea/error-409.json")
        await #expect {
            _ = try await TestEndpoints.giteaClient(server).createPullRequest(owner: "jacky", name: "uGit", CreatePullRequestRequest(base: "native", head: "feature/x", title: "t"))
        } throws: { error in
            (error as? HostingError)?.reason == .rejected
        }
    }

    // MARK: CI

    @Test("CI：按 context 去重取最新，warning 视为 failure，整体 failure")
    func commitStatus() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/commits/feature%2Fx/statuses", fixture: "gitea/statuses.json")
        let summary = try #require(try await TestEndpoints.giteaClient(server).commitStatus(owner: "jacky", name: "uGit", ref: "feature/x"))
        #expect(summary.checks.map(\.name) == ["ci/drone", "lint", "deploy"])
        #expect(summary.checks.map(\.state) == [.success, .failure, .pending])
        #expect(summary.checks[0].description == "Build succeeded (rerun)")
        #expect(summary.checks[0].targetURL?.absoluteString == "https://drone.example.com/1/2")
        #expect(summary.checks[1].rawState == "warning")
        #expect(summary.checks[1].targetURL == nil)
        #expect(summary.state == .failure)
        let query = try #require(server.requests.first?.query)
        #expect(query["sort"] == "recentupdate")
        #expect(query["limit"] == "100")
    }

    @Test("CI：Gitea Actions 写的 target_url 是站内相对路径，按实例网页根补全成完整地址（否则系统打开时报 -50）")
    func commitStatusRelativeTargetURL() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/commits/abc/statuses", body: """
        [ { "id": 2, "status": "failure", "context": "CI / verify (push)", "description": "Canceled after 0s",
            "target_url": "/jacky/uGit/actions/runs/12/jobs/0", "updated_at": "2024-06-01T10:00:00Z" },
          { "id": 1, "status": "success", "context": "relative-no-slash", "target_url": "jacky/uGit/actions/runs/11",
            "updated_at": "2024-06-01T09:00:00Z" } ]
        """)
        let summary = try #require(try await TestEndpoints.giteaClient(server).commitStatus(owner: "jacky", name: "uGit", ref: "abc"))
        let urls = Dictionary(uniqueKeysWithValues: summary.checks.map { ($0.name, $0.targetURL?.absoluteString) })
        #expect(urls["CI / verify (push)"] == "https://git.example.com:3000/jacky/uGit/actions/runs/12/jobs/0")
        #expect(urls["relative-no-slash"] == "https://git.example.com:3000/jacky/uGit/actions/runs/11")
    }

    @Test("相对地址按网页根补全：子路径部署、已有 scheme 原样、解析不出 http(s) 时为 nil")
    func relativeURLResolution() {
        let base = URL(string: "https://example.com/gitea/")!
        // Gitea 装在子路径下时，它给的站内路径自带子路径。
        #expect(JSONCoding.url("/gitea/o/r/actions/runs/1", relativeTo: base)?.absoluteString == "https://example.com/gitea/o/r/actions/runs/1")
        #expect(JSONCoding.url("o/r/actions/runs/1", relativeTo: base)?.absoluteString == "https://example.com/gitea/o/r/actions/runs/1")
        #expect(JSONCoding.url("https://ci.example.com/1", relativeTo: base)?.absoluteString == "https://ci.example.com/1")
        #expect(JSONCoding.url("", relativeTo: base) == nil)
        #expect(JSONCoding.url(nil, relativeTo: base) == nil)
    }

    @Test("CI：旧字段 state；较新的 pending 覆盖旧 success；空 context 按 id 各自保留")
    func commitStatusPending() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/commits/abc/statuses", fixture: "gitea/statuses-pending.json")
        let summary = try #require(try await TestEndpoints.giteaClient(server).commitStatus(owner: "jacky", name: "uGit", ref: "abc"))
        #expect(summary.checks.map(\.description) == ["running", "no context A", "no context B"])
        #expect(summary.state == .pending)
    }

    @Test("CI：没有任何 status 时为 nil（ref 不是 sha，不去查 Actions 运行）")
    func commitStatusEmpty() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/commits/feature%2Fx/statuses", body: "[]")
        #expect(try await TestEndpoints.giteaClient(server).commitStatus(owner: "jacky", name: "uGit", ref: "feature/x") == nil)
        #expect(server.requests.count == 1)
    }

    @Test("CI：没有 status 时查 Actions 运行（workflow_dispatch / schedule 不写 status）；同一工作流取最新，按 sha 过滤")
    func commitStatusFallsBackToActionRuns() async throws {
        let sha = "b62f6df3a1c2e4d5f60718293a4b5c6d7e8f9012"
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/commits/\(sha)/statuses", body: "[]")
        server.on("GET", "/api/v1/repos/jacky/uGit/actions/runs", fixture: "gitea/action-runs.json")
        let summary = try #require(try await TestEndpoints.giteaClient(server).commitStatus(owner: "jacky", name: "uGit", ref: sha))
        #expect(summary.checks.map(\.name) == ["CI", "nightly.yaml"])
        #expect(summary.checks.map(\.state) == [.success, .pending])
        #expect(summary.checks[0].targetURL?.absoluteString == "https://git.example.com/jacky/uGit/actions/runs/42")
        #expect(summary.checks[0].appName == "Gitea Actions")
        #expect(summary.state == .pending)
        let query = try #require(server.requests.last?.query)
        #expect(query["head_sha"] == sha)
    }

    @Test("CI：旧版 Gitea 没有 actions/runs（404）或没权限（403）时当作没有 CI")
    func commitStatusActionRunsUnavailable() async throws {
        for status in [404, 403] {
            let server = StubServer()
            server.on("GET", "/api/v1/repos/jacky/uGit/commits/abc1234/statuses", body: "[]")
            server.on("GET", "/api/v1/repos/jacky/uGit/actions/runs", status: status, fixture: "gitea/error-404.json")
            #expect(try await TestEndpoints.giteaClient(server).commitStatus(owner: "jacky", name: "uGit", ref: "abc1234") == nil)
        }
    }

    // MARK: 其它

    @Test("按 login 查用户（头像）；404 返回 nil")
    func userLookup() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/users/alice", fixture: "gitea/user-lookup.json")
        server.on("GET", "/api/v1/users/ghost", status: 404, fixture: "gitea/error-404.json")
        let client = TestEndpoints.giteaClient(server)
        let alice = try #require(try await client.user(login: "alice"))
        #expect(alice.avatarURL?.absoluteString == "https://git.example.com:3000/avatars/alice")
        #expect(try await client.user(login: "ghost") == nil)
    }

    @Test("组织、发布仓库、fork")
    func organizationsCreateFork() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/user/orgs", query: ["page": "1"], fixture: "gitea/orgs.json")
        server.on("POST", "/api/v1/orgs/uozi/repos", status: 201, fixture: "gitea/repo.json")
        server.on("POST", "/api/v1/repos/uApps/uGit/forks", status: 202, fixture: "gitea/repo.json")
        let client = TestEndpoints.giteaClient(server)

        let orgs = try await client.organizations()
        #expect(orgs == [HostingUser(id: 3, login: "uozi", name: "UOZI", avatarURL: URL(string: "https://git.example.com:3000/avatars/org3"), kind: .organization)])

        _ = try await client.createRepository(CreateRepositoryRequest(name: "new", isPrivate: false, organization: "uozi"))
        let body = try #require(server.requests(to: "/api/v1/orgs/uozi/repos").first?.jsonBody)
        #expect(body["private"] as? Bool == false)

        let fork = try await client.fork(owner: "uApps", name: "uGit")
        #expect(fork.parent?.fullName == "uApps/uGit")
    }

    @Test("已结束的 PR：state=closed&sort=recentupdate 一页；merged 区分已合并 / 已关闭；PR 功能关闭（404）时为空")
    func closedPullRequests() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls", fixture: "gitea/pulls-closed.json")
        server.on("GET", "/api/v1/repos/jacky/uGit/git/refs/pull", body: Self.refs([5: "5555", 6: "6666"]))
        let prs = try await TestEndpoints.giteaClient(server).closedPullRequests(owner: "jacky", name: "uGit", page: 1, limit: 30)
        #expect(prs.map(\.state) == [.merged, .closed])
        let query = try #require(server.requests.first?.query)
        #expect(query["state"] == "closed")
        #expect(query["sort"] == "recentupdate")
        #expect(query["limit"] == "30")
        #expect(query["page"] == "1")

        let disabled = StubServer()
        disabled.on("GET", "/api/v1/repos/jacky/uGit/pulls", status: 404, fixture: "gitea/error-404.json")
        #expect(try await TestEndpoints.giteaClient(disabled).closedPullRequests(owner: "jacky", name: "uGit", page: 1, limit: 30).isEmpty)
    }

    // MARK: 已结束的 PR 的两端

    private static func refs(_ heads: [Int: String]) -> String {
        let items = heads.sorted { $0.key < $1.key }.map {
            #"{"ref": "refs/pull/\#($0.key)/head", "url": "", "object": {"type": "commit", "sha": "\#($0.value)", "url": ""}}"#
        }
        return "[\(items.joined(separator: ","))]"
    }

    /// `dev` → `main` 的 PR：接口给的 head.sha / base.sha 是两个分支现在的 tip。
    private static func pull(_ number: Int, state: String, merged: Bool = false, headRef: String = "dev", mergeBase: String? = "fork") -> String {
        """
        {"id": \(number), "number": \(number), "title": "Dev", "state": "\(state)", "merged": \(merged),
         "merge_base": \(mergeBase.map { "\"\($0)\"" } ?? "null"),
         "head": {"ref": "\(headRef)", "sha": "dev-now"}, "base": {"ref": "main", "sha": "main-now"}}
        """
    }

    @Test("已结束的 PR：head 换成 refs/pull/N/head、base 换成分叉点；open 的不动；源分支已删的本来就对；没有 ref 的置空")
    func endedPullRequestEnds() async throws {
        let server = StubServer()
        let list = [Self.pull(1, state: "open"), Self.pull(2, state: "closed", merged: true), Self.pull(3, state: "closed"),
                    Self.pull(4, state: "closed", merged: true, headRef: "refs/pull/4/head"),
                    Self.pull(5, state: "closed", merged: true, mergeBase: nil)]
        server.on("GET", "/api/v1/repos/o/r/pulls", body: "[\(list.joined(separator: ","))]")
        // 21 与 2 前缀相同，不能认错。
        server.on("GET", "/api/v1/repos/o/r/git/refs/pull", body: Self.refs([1: "h1", 2: "h2", 21: "h21", 3: "h3"]))
        let prs = try await TestEndpoints.giteaClient(server).closedPullRequests(owner: "o", name: "r", page: 1, limit: 30)
        #expect(prs.map(\.head.sha) == ["dev-now", "h2", "h3", "dev-now", ""])
        #expect(prs.map(\.base.sha) == ["main-now", "fork", "fork", "fork", "main-now"])
        #expect(server.requests(to: "/api/v1/repos/o/r/git/refs/pull").count == 1, "多条只查一次")
    }

    @Test("open 的、源分支已删的 PR 不多发请求；单个 PR 只查自己的 ref，按前缀带出来的别的 PR 不认")
    func endedPullRequestLookups() async throws {
        let server = StubServer()
        let client = TestEndpoints.giteaClient(server)
        server.on("GET", "/api/v1/repos/o/r/pulls/1", body: Self.pull(1, state: "open"))
        server.on("GET", "/api/v1/repos/o/r/pulls/4", body: Self.pull(4, state: "closed", merged: true, headRef: "refs/pull/4/head"))
        #expect(try await client.pullRequest(owner: "o", name: "r", number: 1).head.sha == "dev-now")
        #expect(try await client.pullRequest(owner: "o", name: "r", number: 4).head.sha == "dev-now")
        #expect(server.requests.count == 2)

        server.on("GET", "/api/v1/repos/o/r/pulls/2", body: Self.pull(2, state: "closed", merged: true))
        server.on("GET", "/api/v1/repos/o/r/git/refs/pull/2/head", body: Self.refs([2: "h2"]))
        #expect(try await client.pullRequest(owner: "o", name: "r", number: 2).head.sha == "h2")
    }

    @Test("查不到头提交（没有权限 / 没有这个 ref / 服务端出错 / 断网）：置空，不留分支现在的 tip，也不算读 PR 失败", arguments: [403, 404, 500])
    func endedPullRequestHeadUnavailable(status: Int) async throws {
        let server = StubServer()
        let client = TestEndpoints.giteaClient(server)
        server.on("GET", "/api/v1/repos/o/r/pulls/2", body: Self.pull(2, state: "closed", merged: true))
        server.on("GET", "/api/v1/repos/o/r/git/refs/pull/2/head", status: status, body: #"{"message": "x"}"#)
        #expect(try await client.pullRequest(owner: "o", name: "r", number: 2).head.sha == "")

        server.fail("GET", "/api/v1/repos/o/r/git/refs/pull/2/head", with: .timedOut)
        #expect(try await client.pullRequest(owner: "o", name: "r", number: 2).state == .merged)
        // 关闭 PR 已经成功：补查失败不算操作失败。
        server.on("PATCH", "/api/v1/repos/o/r/pulls/2", body: Self.pull(2, state: "closed"))
        let closed = try await client.setPullRequestOpen(owner: "o", name: "r", number: 2, isOpen: false)
        #expect(closed.state == .closed && closed.head.sha == "")
    }
}
