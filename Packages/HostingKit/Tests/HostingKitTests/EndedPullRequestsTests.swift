import Foundation
import Testing
@testable import HostingKit

@Suite("已合并 / 已关闭的 PR 分开读")
struct EndedPullRequestsTests {
    // MARK: GitHub

    private static func node(_ number: Int, state: String = "CLOSED", author: String = #"{"__typename": "User", "login": "jacky", "avatarUrl": "https://a.example.com/7", "databaseId": 7}"#,
                             headRepository: String = "null") -> String {
        """
        {"number": \(number), "title": "T\(number)", "body": "正文", "state": "\(state)", "isDraft": false, "url": "https://github.com/o/r/pull/\(number)",
         "createdAt": "2026-12-01T10:00:00Z", "updatedAt": "2026-12-02T10:00:00Z", "mergedAt": \(state == "MERGED" ? "\"2026-12-02T10:00:00Z\"" : "null"),
         "headRefName": "feature", "headRefOid": "head\(number)", "baseRefName": "main", "baseRefOid": "base\(number)",
         "author": \(author), "headRepository": \(headRepository),
         "reviewRequests": {"nodes": [{"requestedReviewer": {"__typename": "User", "login": "bob", "avatarUrl": null, "databaseId": 9}},
                                      {"requestedReviewer": {"__typename": "Team"}}]}}
        """
    }

    private static func connection(_ nodes: [String], next: String? = nil) -> String {
        """
        {"data": {"repository": {"pullRequests": {
          "pageInfo": {"hasNextPage": \(next != nil), "endCursor": \(next.map { "\"\($0)\"" } ?? "null")},
          "nodes": [\(nodes.joined(separator: ","))]}}}}
        """
    }

    @Test("GitHub：GraphQL 按状态直接查，一次一页，游标原样接上")
    func gitHubPages() async throws {
        let server = StubServer()
        let client = TestEndpoints.gitHubClient(server)
        server.on("POST", "/graphql", body: Self.connection([Self.node(8)], next: "CUR1"))
        let first = try await client.endedPullRequests(owner: "o", name: "r", state: .closed, after: nil)
        #expect(first.pullRequests.map(\.number) == [8])
        #expect(first.nextCursor == "CUR1")
        let body = try #require(server.requests.first?.jsonBody)
        let query = try #require(body["query"] as? String)
        #expect(query.contains("states: CLOSED"))
        #expect(query.contains("field: UPDATED_AT, direction: DESC"))
        #expect(body["variables"] as? [String: String] == ["owner": "o", "name": "r"])

        server.on("POST", "/graphql", body: Self.connection([Self.node(7, state: "MERGED")]))
        let second = try await client.endedPullRequests(owner: "o", name: "r", state: .merged, after: "CUR1")
        #expect(second.pullRequests.map(\.state) == [.merged])
        #expect(second.nextCursor == nil, "hasNextPage 为 false 即到底")
        let next = try #require(server.requests.last?.jsonBody)
        #expect((next["query"] as? String)?.contains("states: MERGED") == true)
        #expect((next["variables"] as? [String: String])?["after"] == "CUR1")
        #expect(server.requests.count == 2)
    }

    @Test("GitHub：字段与 REST 对齐（机器人带 [bot]、克隆地址带 .git、团队评审人不算、fork 删了为 nil）")
    func gitHubModel() async throws {
        let server = StubServer()
        let repository = """
        {"name": "r", "nameWithOwner": "fork/r", "url": "https://github.com/fork/r", "sshUrl": "git@github.com:fork/r.git", "isPrivate": false,
         "isFork": true, "isArchived": false, "defaultBranchRef": {"name": "dev"}, "owner": {"__typename": "Organization", "login": "fork", "avatarUrl": null}}
        """
        server.on("POST", "/graphql", body: Self.connection([
            Self.node(1, state: "MERGED", headRepository: repository),
            Self.node(2, author: #"{"__typename": "Bot", "login": "renovate", "avatarUrl": null}"#),
            Self.node(3, author: "null"),
        ]))
        let list = try await TestEndpoints.gitHubClient(server).endedPullRequests(owner: "o", name: "r", state: .merged, after: nil).pullRequests
        let first = try #require(list.first)
        #expect(first.author?.id == 7)
        #expect(first.body == "正文")
        #expect(first.mergedAt != nil && first.updatedAt != nil && first.createdAt != nil)
        #expect(first.htmlURL?.absoluteString == "https://github.com/o/r/pull/1")
        #expect(first.head.ref == "feature" && first.head.sha == "head1")
        #expect(first.base.ref == "main" && first.base.sha == "base1")
        #expect(first.head.repository?.fullName == "fork/r")
        #expect(first.head.repository?.cloneURL?.absoluteString == "https://github.com/fork/r.git")
        #expect(first.head.repository?.defaultBranch == "dev")
        #expect(first.head.repository?.isFork == true)
        #expect(first.requestedReviewers.map(\.login) == ["bob"])
        #expect(list[1].author?.login == "renovate[bot]")
        #expect(list[1].author?.kind == .bot)
        #expect(list[1].head.repository == nil)
        #expect(list[2].author == nil)
    }

    @Test("GitHub：GraphQL 用不了时退回 REST，只留要的那一类，后面的页接着走 REST")
    func gitHubFallback() async throws {
        let server = StubServer()
        let client = TestEndpoints.gitHubClient(server)
        server.on("POST", "/graphql", body: #"{"errors":[{"message":"Field 'isDraft' doesn't exist on type 'PullRequest'"}]}"#)
        let items = (1...100).map { number in
            """
            {"number": \(number), "title": "T", "state": "closed", "merged_at": \(number == 100 ? "null" : "\"2026-12-02T10:00:00Z\""),
             "head": {"ref": "f", "sha": "h"}, "base": {"ref": "main", "sha": "b"}}
            """
        }
        server.on("GET", "/repos/o/r/pulls", query: ["page": "1"], body: "[\(items.joined(separator: ","))]")
        server.on("GET", "/repos/o/r/pulls", query: ["page": "2"], body: "[]")
        let first = try await client.endedPullRequests(owner: "o", name: "r", state: .closed, after: nil)
        #expect(first.pullRequests.map(\.number) == [100])
        #expect(server.requests.last?.query["per_page"] == "100")
        let second = try await client.endedPullRequests(owner: "o", name: "r", state: .closed, after: try #require(first.nextCursor))
        #expect(second == HostingPullRequestPage(pullRequests: []))
        #expect(server.requests(to: "/graphql").count == 1, "后面的页不再试 GraphQL")
    }

    @Test("GitHub：登录失效、限流、组织策略不退回 REST，原样抛出")
    func gitHubNoFallback() async throws {
        let bodies = [
            #"{"errors":[{"type":"RATE_LIMITED","message":"API rate limit exceeded"}]}"#,
            #"{"data":{"repository":null},"errors":[{"type":"NOT_FOUND","message":"Could not resolve to a Repository"}]}"#,
            #"{"data":{"repository":null},"errors":[{"type":"FORBIDDEN","message":"Although you appear to have the correct authorization credentials, the `nginxui` organization has enabled OAuth App access restrictions."}]}"#,
        ]
        for body in bodies {
            let server = StubServer()
            server.on("POST", "/graphql", body: body)
            await #expect(throws: HostingError.self) {
                try await TestEndpoints.gitHubClient(server).endedPullRequests(owner: "o", name: "r", state: .closed, after: nil)
            }
            #expect(server.requests.count == 1)
        }
    }

    // MARK: Gitea

    private static let pulls = "/api/v1/repos/o/r/pulls"
    private static let refs = "/api/v1/repos/o/r/git/refs/pull"

    private static func gitea(_ numbers: ClosedRange<Int>, closed: Set<Int> = []) -> String {
        "[" + numbers.map {
            """
            {"id": \($0), "number": \($0), "title": "T", "state": "closed", "merged": \(!closed.contains($0)), "merge_base": "fork",
             "head": {"ref": "dev", "sha": "now"}, "base": {"ref": "main", "sha": "now"}}
            """
        }.joined(separator: ",") + "]"
    }

    @Test("Gitea：每页读 50 条再分；这一页没有要的那一类时返回空页带游标，也不补查头提交")
    func giteaPages() async throws {
        let server = StubServer()
        let client = TestEndpoints.giteaClient(server)
        server.on("GET", Self.pulls, query: ["page": "1"], body: Self.gitea(1...50))
        server.on("GET", Self.pulls, query: ["page": "2"], body: Self.gitea(51...60, closed: [55, 56]))
        server.on("GET", Self.refs, body: #"[{"ref": "refs/pull/55/head", "object": {"sha": "h55"}}, {"ref": "refs/pull/56/head", "object": {"sha": "h56"}}]"#)
        let first = try await client.endedPullRequests(owner: "o", name: "r", state: .closed, after: nil)
        #expect(first.pullRequests.isEmpty)
        let query = try #require(server.requests.first?.query)
        #expect(query["state"] == "closed" && query["sort"] == "recentupdate" && query["limit"] == "50")
        #expect(server.requests(to: Self.refs).isEmpty)

        let second = try await client.endedPullRequests(owner: "o", name: "r", state: .closed, after: try #require(first.nextCursor))
        #expect(second.pullRequests.map(\.number) == [55, 56])
        #expect(second.pullRequests.map(\.head.sha) == ["h55", "h56"])
        #expect(second.nextCursor == nil, "没有总数时，不满一页即到底")
    }

    @Test("Gitea：有 X-Total-Count 时按总数判断到底（服务端每页上限小于 50、最后一页正好满）")
    func giteaTotalCount() async throws {
        let server = StubServer()
        let client = TestEndpoints.giteaClient(server)
        let headers = ["Content-Type": "application/json", "X-Total-Count": "60"]
        server.on("GET", Self.pulls, query: ["page": "1"], headers: headers, body: Self.gitea(1...30))
        server.on("GET", Self.pulls, query: ["page": "2"], headers: headers, body: Self.gitea(31...60))
        let first = try await client.endedPullRequests(owner: "o", name: "r", state: .closed, after: nil)
        let second = try await client.endedPullRequests(owner: "o", name: "r", state: .closed, after: try #require(first.nextCursor))
        #expect(second.nextCursor == nil)
    }

    @Test("Gitea：仓库关了 PR 功能（404）时为空且到底")
    func giteaDisabled() async throws {
        let server = StubServer()
        server.on("GET", Self.pulls, status: 404, fixture: "gitea/error-404.json")
        let page = try await TestEndpoints.giteaClient(server).endedPullRequests(owner: "o", name: "r", state: .merged, after: nil)
        #expect(page == HostingPullRequestPage(pullRequests: []))
    }
}
