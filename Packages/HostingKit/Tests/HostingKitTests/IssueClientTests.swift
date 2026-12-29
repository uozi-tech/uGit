import Foundation
import Testing
@testable import HostingKit

/// Issue 的列表、详情、评论、新建、编辑 / 关闭；GitHub 与 Gitea 各一组，全部走 `StubServer`。
@Suite("Issue：GitHub")
struct GitHubIssueTests {
    private let repo = "/repos/octocat/Hello-World"

    private static let issue12JSON = """
    { "number": 12, "title": "崩溃：打开设置", "body": "复现步骤…", "state": "open",
      "user": { "id": 1, "login": "octocat" },
      "labels": [ { "name": "bug", "color": "D73A4A", "description": "Something isn't working" },
                  { "name": "坏颜色", "color": "zz" } ],
      "comments": 3, "html_url": "https://github.com/octocat/Hello-World/issues/12",
      "created_at": "2024-05-01T08:00:00Z", "updated_at": "2024-05-03T09:00:00Z", "closed_at": null }
    """

    private static let issuesJSON = """
    [ \(issue12JSON),
      { "number": 13, "title": "feat: 一个 PR", "state": "open", "user": { "id": 1, "login": "octocat" },
        "pull_request": { "url": "https://api.github.com/repos/octocat/Hello-World/pulls/13" },
        "created_at": "2024-05-02T08:00:00Z", "updated_at": "2024-05-02T09:00:00Z" } ]
    """

    private static func searchJSON(total: Int, items: String) -> String {
        #"{ "total_count": \#(total), "incomplete_results": false, "items": \#(items) }"#
    }

    @Test("列表默认走 search/issues：is:issue 排除 PR、按更新倒序、分页参数；「还有下一页」看 total_count")
    func list() async throws {
        let server = StubServer()
        let issue = Self.issue12JSON
        server.on("GET", "/search/issues", body: Self.searchJSON(total: 5, items: "[\(issue)]"))
        let client = TestEndpoints.gitHubClient(server)

        let page = try await client.issues(owner: "octocat", name: "Hello-World", query: IssueListQuery(state: .open), page: 2, limit: 2)
        #expect(page.issues.map(\.number) == [12])
        #expect(page.hasMore, "共 5 条，读到第 2 页第 1 条")
        let first = try #require(page.issues.first)
        #expect(first.title == "崩溃：打开设置")
        #expect(first.body == "复现步骤…")
        #expect(first.state == .open)
        #expect(first.author?.login == "octocat")
        #expect(first.labels == [HostingLabel(name: "bug", color: "d73a4a", description: "Something isn't working"),
                                 HostingLabel(name: "坏颜色")])
        #expect(first.commentCount == 3)
        #expect(first.updatedAt == Date.iso("2024-05-03T09:00:00Z"))
        #expect(first.closedAt == nil)

        let query = try #require(server.requests(to: "/search/issues").first?.query)
        #expect(query["q"] == "repo:octocat/Hello-World is:issue is:open")
        #expect(query["sort"] == "updated")
        #expect(query["order"] == "desc")
        #expect(query["per_page"] == "2")
        #expect(query["page"] == "2")
        #expect(server.requests(to: "\(repo)/issues").isEmpty)

        server.on("GET", "/search/issues", body: Self.searchJSON(total: 1, items: "[\(issue)]"))
        let short = try await client.issues(owner: "octocat", name: "Hello-World", query: IssueListQuery(state: .closed), page: 1, limit: 30)
        #expect(!short.hasMore)
        #expect(server.requests(to: "/search/issues").last?.query["q"] == "repo:octocat/Hello-World is:issue is:closed")
    }

    @Test("搜索被限流且没有关键字：退回 issues 接口（state / 按更新倒序）；PR 被滤掉，但「还有下一页」按原始条数算")
    func rateLimitedFallsBackToList() async throws {
        let server = StubServer()
        server.on("GET", "/search/issues", status: 403,
                  headers: ["Content-Type": "application/json", "x-ratelimit-remaining": "0", "x-ratelimit-reset": "1714550400"],
                  body: #"{"message":"API rate limit exceeded"}"#)
        server.on("GET", "\(repo)/issues", body: Self.issuesJSON)
        let client = TestEndpoints.gitHubClient(server)

        let page = try await client.issues(owner: "octocat", name: "Hello-World", query: IssueListQuery(state: .open), page: 2, limit: 2)
        #expect(page.issues.map(\.number) == [12])
        #expect(page.hasMore, "原始两条 = 页大小，可能还有下一页")
        let query = try #require(server.requests(to: "\(repo)/issues").first?.query)
        #expect(query["state"] == "open")
        #expect(query["sort"] == "updated")
        #expect(query["direction"] == "desc")
        #expect(query["per_page"] == "2")
        #expect(query["page"] == "2")

        // 有关键字时 issues 接口替不了搜索：限流原样抛出。
        await #expect(throws: HostingError.self) {
            _ = try await client.issues(owner: "octocat", name: "Hello-World", query: IssueListQuery(state: .open, text: "崩溃"), page: 1, limit: 30)
        }
        #expect(server.requests(to: "\(repo)/issues").count == 1)
    }

    @Test("其它错误（如 410 Gone）原样抛出，不猜成别的错误（App 按仓库的 has_issues 判断）")
    func disabled() async throws {
        let server = StubServer()
        server.on("GET", "/search/issues", status: 410, body: #"{"message":"Issues are disabled for this repo"}"#)
        await #expect(throws: HostingError.http(status: 410, message: "Issues are disabled for this repo")) {
            _ = try await TestEndpoints.gitHubClient(server).issues(owner: "octocat", name: "Hello-World", query: IssueListQuery(state: .open), page: 1, limit: 30)
        }
    }

    @Test("单个读取：号码其实是 PR 时抛 notFound")
    func single() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/issues/12", body: """
        { "number": 12, "title": "已关闭", "state": "closed", "closed_at": "2024-05-04T00:00:00Z" }
        """)
        server.on("GET", "\(repo)/issues/13", body: """
        { "number": 13, "title": "PR", "state": "open", "pull_request": {} }
        """)
        let client = TestEndpoints.gitHubClient(server)
        let closed = try await client.issue(owner: "octocat", name: "Hello-World", number: 12)
        #expect(closed.state == .closed)
        #expect(closed.closedAt == Date.iso("2024-05-04T00:00:00Z"))
        #expect(closed.body.isEmpty)
        await #expect(throws: HostingError.notFound) {
            _ = try await client.issue(owner: "octocat", name: "Hello-World", number: 13)
        }
    }

    @Test("评论：读 issues/{n}/comments 按时间排；回复只带 body")
    func comments() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/issues/12/comments", body: """
        [ { "id": 2, "body": "后", "user": { "id": 1, "login": "b" }, "created_at": "2024-05-03T00:00:00Z" },
          { "id": 1, "body": "先", "user": { "id": 2, "login": "a" }, "created_at": "2024-05-02T00:00:00Z" } ]
        """)
        server.on("POST", "\(repo)/issues/12/comments", status: 201, body: """
        { "id": 3, "body": "收到", "user": { "id": 1, "login": "octocat" }, "created_at": "2024-05-04T00:00:00Z" }
        """)
        let client = TestEndpoints.gitHubClient(server)
        let list = try await client.issueComments(owner: "octocat", name: "Hello-World", number: 12)
        #expect(list.map(\.id) == ["comment-1", "comment-2"])
        #expect(list.allSatisfy { $0.kind == .comment })

        let created = try await client.createIssueComment(owner: "octocat", name: "Hello-World", number: 12, body: "收到")
        #expect(created.id == "comment-3")
        let body = try #require(server.requests(to: "\(repo)/issues/12/comments").last?.jsonBody)
        #expect(body.count == 1)
        #expect(body["body"] as? String == "收到")
    }

    @Test("新建 POST issues；编辑 / 关闭 PATCH issues/{n} 只带给了的字段")
    func createAndUpdate() async throws {
        let server = StubServer()
        server.on("POST", "\(repo)/issues", status: 201, body: """
        { "number": 20, "title": "新问题", "body": "正文", "state": "open" }
        """)
        server.on("PATCH", "\(repo)/issues/20", body: """
        { "number": 20, "title": "新问题", "body": "正文", "state": "closed" }
        """)
        let client = TestEndpoints.gitHubClient(server)
        let created = try await client.createIssue(owner: "octocat", name: "Hello-World", CreateIssueRequest(title: "新问题", body: "正文"))
        #expect(created.number == 20)
        let createBody = try #require(server.requests(to: "\(repo)/issues").last?.jsonBody)
        #expect(createBody["title"] as? String == "新问题")
        #expect(createBody["body"] as? String == "正文")

        let closed = try await client.updateIssue(owner: "octocat", name: "Hello-World", number: 20, UpdateIssueRequest(isOpen: false))
        #expect(closed.state == .closed)
        let closeBody = try #require(server.requests(to: "\(repo)/issues/20").last?.jsonBody)
        #expect(closeBody.count == 1)
        #expect(closeBody["state"] as? String == "closed")

        _ = try await client.updateIssue(owner: "octocat", name: "Hello-World", number: 20, UpdateIssueRequest(title: "改名"))
        let renameBody = try #require(server.requests(to: "\(repo)/issues/20").last?.jsonBody)
        #expect(renameBody.count == 1)
        #expect(renameBody["title"] as? String == "改名")
    }
}

@Suite("Issue：Gitea")
struct GiteaIssueTests {
    private let repo = "/api/v1/repos/jacky/repo"

    @Test("列表：type=issues、page / limit；有 X-Total-Count 时按总数判断下一页，没有时看满没满")
    func list() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/issues", headers: ["Content-Type": "application/json", "X-Total-Count": "3"], body: """
        [ { "id": 501, "number": 7, "title": "登录失败", "body": "x", "state": "open",
            "user": { "id": 7, "login": "jacky" }, "labels": [ { "name": "bug", "color": "#ee0701" } ],
            "comments": 1, "html_url": "https://git.example.com:3000/jacky/repo/issues/7",
            "created_at": "2024-06-01T00:00:00Z", "updated_at": "2024-06-02T00:00:00Z", "pull_request": null },
          { "id": 502, "number": 8, "title": "第二个", "state": "open" } ]
        """)
        let client = TestEndpoints.giteaClient(server)
        let first = try await client.issues(owner: "jacky", name: "repo", query: IssueListQuery(state: .open), page: 1, limit: 2)
        #expect(first.issues.map(\.number) == [7, 8])
        #expect(first.issues[0].labels == [HostingLabel(name: "bug", color: "ee0701")])
        #expect(first.issues[0].author?.login == "jacky")
        #expect(first.hasMore, "共 3 条，读了 2 条")
        let query = try #require(server.requests(to: "\(repo)/issues").first?.query)
        #expect(query["type"] == "issues")
        #expect(query["state"] == "open")
        #expect(query["page"] == "1")
        #expect(query["limit"] == "2")

        let second = try await client.issues(owner: "jacky", name: "repo", query: IssueListQuery(state: .open), page: 2, limit: 2)
        #expect(!second.hasMore, "2 + 2 ≥ 3")

        server.on("GET", "\(repo)/issues", body: "[]")
        let empty = try await client.issues(owner: "jacky", name: "repo", query: IssueListQuery(state: .closed), page: 1, limit: 30)
        #expect(empty.issues.isEmpty)
        #expect(!empty.hasMore)
    }

    @Test("Issue 接口 404 照抛 notFound；单个读取是 PR 时也是 notFound")
    func notFound() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/issues", status: 404, body: "{}")
        server.on("GET", "\(repo)/issues/9", body: #"{ "id": 9, "number": 9, "title": "PR", "state": "open", "pull_request": { "merged": false } }"#)
        let client = TestEndpoints.giteaClient(server)
        await #expect(throws: HostingError.notFound) {
            _ = try await client.issues(owner: "jacky", name: "repo", query: IssueListQuery(state: .open), page: 1, limit: 30)
        }
        await #expect(throws: HostingError.notFound) {
            _ = try await client.issue(owner: "jacky", name: "repo", number: 9)
        }
    }

    @Test("评论、新建、编辑：路径与请求体；认证头是 token")
    func writes() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/issues/7/comments", body: """
        [ { "id": 31, "body": "看一下", "user": { "id": 7, "login": "jacky" }, "created_at": "2024-06-03T00:00:00Z" } ]
        """)
        server.on("POST", "\(repo)/issues/7/comments", status: 201, body: #"{ "id": 32, "body": "好", "created_at": "2024-06-04T00:00:00Z" }"#)
        server.on("POST", "\(repo)/issues", status: 201, body: #"{ "id": 600, "number": 10, "title": "新", "body": "", "state": "open" }"#)
        server.on("PATCH", "\(repo)/issues/10", body: #"{ "id": 600, "number": 10, "title": "新", "body": "", "state": "open" }"#)
        let client = TestEndpoints.giteaClient(server)

        let comments = try await client.issueComments(owner: "jacky", name: "repo", number: 7)
        #expect(comments.map(\.id) == ["comment-31"])
        let posted = try await client.createIssueComment(owner: "jacky", name: "repo", number: 7, body: "好")
        #expect(posted.body == "好")
        #expect(server.requests(to: "\(repo)/issues/7/comments").last?.header("Authorization") == "token gitea-pat")

        let created = try await client.createIssue(owner: "jacky", name: "repo", CreateIssueRequest(title: "新"))
        #expect(created.number == 10)
        #expect(server.requests(to: "\(repo)/issues").last?.jsonBody?["title"] as? String == "新")

        let reopened = try await client.updateIssue(owner: "jacky", name: "repo", number: 10, UpdateIssueRequest(body: "补充", isOpen: true))
        #expect(reopened.state == .open)
        let patch = try #require(server.requests(to: "\(repo)/issues/10").last?.jsonBody)
        #expect(patch.count == 2)
        #expect(patch["state"] as? String == "open")
        #expect(patch["body"] as? String == "补充")
    }
}
