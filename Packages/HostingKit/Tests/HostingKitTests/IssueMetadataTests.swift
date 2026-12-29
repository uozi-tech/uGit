import Foundation
import Testing
@testable import HostingKit

/// Issue 的筛选 / 搜索、标签、负责人、里程碑、关闭原因；GitHub 与 Gitea 各一组，全部走 `StubServer`。
@Suite("Issue 元数据：GitHub")
struct GitHubIssueMetadataTests {
    private let repo = "/repos/octocat/Hello-World"

    private static let issueJSON = """
    { "number": 12, "title": "崩溃", "state": "closed", "state_reason": "not_planned",
      "labels": [ { "id": 208045946, "name": "bug", "color": "d73a4a" } ],
      "assignees": [ { "id": 1, "login": "octocat" }, { "id": 2, "login": "hubot" } ],
      "milestone": { "id": 1002604, "number": 3, "title": "v1.0", "state": "open", "due_on": "2024-07-01T07:00:00Z" } }
    """

    @Test("解码负责人、里程碑（用 number）、关闭原因")
    func decode() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/issues/12", body: Self.issueJSON)
        let issue = try await TestEndpoints.gitHubClient(server).issue(owner: "octocat", name: "Hello-World", number: 12)
        #expect(issue.assignees.map(\.login) == ["octocat", "hubot"])
        #expect(issue.milestone == HostingMilestone(id: 3, title: "v1.0", isOpen: true, dueOn: Date.iso("2024-07-01T07:00:00Z")))
        #expect(issue.closeReason == .notPlanned)
        #expect(issue.labels.first?.id == 208045946)
    }

    @Test("筛选：标签 / 负责人 / 作者 / 关键字都写进 search/issues 的 q；限流退回 issues 接口时换成 labels / assignee / creator")
    func filtersAndSearch() async throws {
        let server = StubServer()
        server.on("GET", "/search/issues", body: #"{ "total_count": 31, "items": [ { "number": 5, "title": "搜到的", "state": "open" } ] }"#)
        let client = TestEndpoints.gitHubClient(server)

        let query = IssueListQuery(state: .open, labels: ["bug", "good first issue"], assignee: "octocat", author: "hubot")
        _ = try await client.issues(owner: "octocat", name: "Hello-World", query: query, page: 1, limit: 30)
        #expect(server.requests(to: "/search/issues").last?.query["q"]
            == #"repo:octocat/Hello-World is:issue is:open label:"bug" label:"good first issue" assignee:octocat author:hubot"#)

        var search = query
        search.text = "  崩溃  "
        let page = try await client.issues(owner: "octocat", name: "Hello-World", query: search, page: 1, limit: 30)
        #expect(page.issues.map(\.number) == [5])
        #expect(page.hasMore, "共 31 条，读了 1 条")
        let q = try #require(server.requests(to: "/search/issues").last?.query)
        #expect(q["q"] == #"repo:octocat/Hello-World is:issue is:open label:"bug" label:"good first issue" assignee:octocat author:hubot 崩溃"#)
        #expect(q["sort"] == "updated")
        #expect(q["order"] == "desc")

        server.on("GET", "/search/issues", status: 403, headers: ["Content-Type": "application/json", "retry-after": "30"],
                  body: #"{"message":"You have exceeded a secondary rate limit"}"#)
        server.on("GET", "\(repo)/issues", body: "[]")
        _ = try await client.issues(owner: "octocat", name: "Hello-World", query: query, page: 1, limit: 30)
        let list = try #require(server.requests(to: "\(repo)/issues").last?.query)
        #expect(list["labels"] == "bug,good first issue")
        #expect(list["assignee"] == "octocat")
        #expect(list["creator"] == "hubot")
    }

    @Test("选项：仓库标签、可指派的人、进行中的里程碑")
    func options() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/labels", body: #"[ { "id": 1, "name": "bug", "color": "d73a4a", "description": "坏了" } ]"#)
        server.on("GET", "\(repo)/assignees", body: #"[ { "id": 1, "login": "octocat" } ]"#)
        server.on("GET", "\(repo)/milestones", body: #"[ { "number": 3, "title": "v1.0", "state": "open" } ]"#)
        let client = TestEndpoints.gitHubClient(server)
        #expect(try await client.issueLabels(owner: "octocat", name: "Hello-World") == [HostingLabel(id: 1, name: "bug", color: "d73a4a", description: "坏了")])
        #expect(try await client.assigneeCandidates(owner: "octocat", name: "Hello-World").map(\.login) == ["octocat"])
        #expect(try await client.milestones(owner: "octocat", name: "Hello-World") == [HostingMilestone(id: 3, title: "v1.0")])
        #expect(server.requests(to: "\(repo)/milestones").last?.query["state"] == "open")
    }

    @Test("改：一次 PATCH 带标签名、负责人、里程碑 number；清里程碑发 null；关闭可带原因")
    func update() async throws {
        let server = StubServer()
        server.on("PATCH", "\(repo)/issues/12", body: Self.issueJSON)
        let client = TestEndpoints.gitHubClient(server)

        _ = try await client.updateIssue(owner: "octocat", name: "Hello-World", number: 12, UpdateIssueRequest(
            labels: [HostingLabel(id: 1, name: "bug")], assignees: ["octocat"], milestone: .set(3)))
        let set = try #require(server.requests(to: "\(repo)/issues/12").last?.jsonBody)
        #expect(set["labels"] as? [String] == ["bug"])
        #expect(set["assignees"] as? [String] == ["octocat"])
        #expect(set["milestone"] as? Int == 3)
        #expect(set.count == 3)

        _ = try await client.updateIssue(owner: "octocat", name: "Hello-World", number: 12, UpdateIssueRequest(milestone: .clear))
        let cleared = try #require(server.requests(to: "\(repo)/issues/12").last?.jsonBody)
        #expect(cleared.count == 1)
        #expect(cleared["milestone"] is NSNull, "清掉里程碑要明确发 null")

        _ = try await client.updateIssue(owner: "octocat", name: "Hello-World", number: 12, UpdateIssueRequest(isOpen: false, closeReason: .notPlanned))
        let closed = try #require(server.requests(to: "\(repo)/issues/12").last?.jsonBody)
        #expect(closed["state"] as? String == "closed")
        #expect(closed["state_reason"] as? String == "not_planned")

        _ = try await client.updateIssue(owner: "octocat", name: "Hello-World", number: 12, UpdateIssueRequest(isOpen: true, closeReason: .completed))
        #expect(server.requests(to: "\(repo)/issues/12").last?.jsonBody?["state_reason"] == nil, "重新打开不带关闭原因")
    }

    @Test("新建：标签按名字、负责人、里程碑一起发；没给的不发")
    func create() async throws {
        let server = StubServer()
        server.on("POST", "\(repo)/issues", status: 201, body: #"{ "number": 20, "title": "新", "state": "open" }"#)
        let client = TestEndpoints.gitHubClient(server)
        _ = try await client.createIssue(owner: "octocat", name: "Hello-World", CreateIssueRequest(
            title: "新", labels: [HostingLabel(name: "bug")], assignees: ["octocat"], milestone: 3))
        let body = try #require(server.requests(to: "\(repo)/issues").last?.jsonBody)
        #expect(body["labels"] as? [String] == ["bug"])
        #expect(body["assignees"] as? [String] == ["octocat"])
        #expect(body["milestone"] as? Int == 3)

        _ = try await client.createIssue(owner: "octocat", name: "Hello-World", CreateIssueRequest(title: "新"))
        let plain = try #require(server.requests(to: "\(repo)/issues").last?.jsonBody)
        #expect(Set(plain.keys) == ["title", "body"])
    }
}

@Suite("Issue 元数据：Gitea")
struct GiteaIssueMetadataTests {
    private let repo = "/api/v1/repos/jacky/repo"

    private static let issueJSON = """
    { "id": 507, "number": 7, "title": "登录失败", "state": "open",
      "labels": [ { "id": 11, "name": "bug", "color": "ee0701" } ],
      "assignees": [ { "id": 7, "login": "jacky" } ],
      "milestone": { "id": 4, "title": "v2", "state": "open", "due_on": null } }
    """

    @Test("解码负责人、里程碑（用 id）、标签 id；没有关闭原因")
    func decode() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/issues/7", body: Self.issueJSON)
        let issue = try await TestEndpoints.giteaClient(server).issue(owner: "jacky", name: "repo", number: 7)
        #expect(issue.assignees.map(\.login) == ["jacky"])
        #expect(issue.milestone == HostingMilestone(id: 4, title: "v2"))
        #expect(issue.labels == [HostingLabel(id: 11, name: "bug", color: "ee0701")])
        #expect(issue.closeReason == nil)
    }

    @Test("筛选：labels（名字）/ assigned_by / created_by / q")
    func filters() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/issues", body: "[]")
        let query = IssueListQuery(state: .closed, labels: ["bug", "ui"], assignee: "jacky", author: "alex", text: "登录")
        _ = try await TestEndpoints.giteaClient(server).issues(owner: "jacky", name: "repo", query: query, page: 1, limit: 30)
        let q = try #require(server.requests(to: "\(repo)/issues").last?.query)
        #expect(q["state"] == "closed")
        #expect(q["type"] == "issues")
        #expect(q["labels"] == "bug,ui")
        #expect(q["assigned_by"] == "jacky")
        #expect(q["created_by"] == "alex")
        #expect(q["q"] == "登录")
    }

    @Test("选项：标签、可指派的人、进行中的里程碑")
    func options() async throws {
        let server = StubServer()
        server.on("GET", "\(repo)/labels", body: ##"[ { "id": 11, "name": "bug", "color": "#ee0701" } ]"##)
        server.on("GET", "\(repo)/assignees", body: #"[ { "id": 7, "login": "jacky" } ]"#)
        server.on("GET", "\(repo)/milestones", body: #"[ { "id": 4, "title": "v2", "state": "open" } ]"#)
        let client = TestEndpoints.giteaClient(server)
        #expect(try await client.issueLabels(owner: "jacky", name: "repo") == [HostingLabel(id: 11, name: "bug", color: "ee0701")])
        #expect(try await client.assigneeCandidates(owner: "jacky", name: "repo").map(\.login) == ["jacky"])
        #expect(try await client.milestones(owner: "jacky", name: "repo") == [HostingMilestone(id: 4, title: "v2")])
        #expect(server.requests(to: "\(repo)/milestones").last?.query["state"] == "open")
    }

    @Test("改：标签走 PUT labels（按 id），负责人与里程碑一次 PATCH；清里程碑发 0；只改标签时重读 Issue")
    func update() async throws {
        let server = StubServer()
        server.on("PUT", "\(repo)/issues/7/labels", body: #"[ { "id": 11, "name": "bug" } ]"#)
        server.on("PATCH", "\(repo)/issues/7", body: Self.issueJSON)
        server.on("GET", "\(repo)/issues/7", body: Self.issueJSON)
        let client = TestEndpoints.giteaClient(server)

        _ = try await client.updateIssue(owner: "jacky", name: "repo", number: 7, UpdateIssueRequest(
            labels: [HostingLabel(id: 11, name: "bug")], assignees: ["jacky"], milestone: .clear))
        #expect(server.requests(to: "\(repo)/issues/7/labels").last?.jsonBody?["labels"] as? [Int] == [11])
        let patch = try #require(server.requests(to: "\(repo)/issues/7").last(where: { $0.method == "PATCH" })?.jsonBody)
        #expect(patch["assignees"] as? [String] == ["jacky"])
        #expect(patch["milestone"] as? Int == 0)
        #expect(patch.count == 2)

        let patches = server.requests(to: "\(repo)/issues/7").filter { $0.method == "PATCH" }.count
        _ = try await client.updateIssue(owner: "jacky", name: "repo", number: 7, UpdateIssueRequest(labels: [HostingLabel(name: "新标签")]))
        #expect(server.requests(to: "\(repo)/issues/7/labels").last?.jsonBody?["labels"] as? [String] == ["新标签"], "没有 id 时按名字")
        #expect(server.requests(to: "\(repo)/issues/7").filter { $0.method == "PATCH" }.count == patches, "只改标签不发 PATCH")
        #expect(server.requests(to: "\(repo)/issues/7").last?.method == "GET")

        _ = try await client.updateIssue(owner: "jacky", name: "repo", number: 7, UpdateIssueRequest(isOpen: false, closeReason: .notPlanned))
        let close = try #require(server.requests(to: "\(repo)/issues/7").last?.jsonBody)
        #expect(close["state"] as? String == "closed")
        #expect(close["state_reason"] == nil, "Gitea 没有关闭原因")
    }

    @Test("新建：标签按 id，负责人、里程碑 id 一起发")
    func create() async throws {
        let server = StubServer()
        server.on("POST", "\(repo)/issues", status: 201, body: Self.issueJSON)
        _ = try await TestEndpoints.giteaClient(server).createIssue(owner: "jacky", name: "repo", CreateIssueRequest(
            title: "登录失败", labels: [HostingLabel(id: 11, name: "bug")], assignees: ["jacky"], milestone: 4))
        let body = try #require(server.requests(to: "\(repo)/issues").last?.jsonBody)
        #expect(body["labels"] as? [Int] == [11])
        #expect(body["assignees"] as? [String] == ["jacky"])
        #expect(body["milestone"] as? Int == 4)
    }
}
