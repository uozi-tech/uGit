import Foundation
import HostingKit
import Testing
@testable import uGit

/// Issue 页的夹具：真实 git 仓库（`UIFixture` 隔离配置），remote 指向一个 Gitea 地址、有对应账号，托管 API 全走
/// `HostingStub`。进行中有 #7、#8，已关闭有 #5。
@MainActor
final class IssuesHarness {
    static let api = "https://git.example.com:3000/api/v1/repos/jacky/repo"

    let fixture: UIFixture
    let stub = HostingStub()
    let repository: RepositoryModel
    let hosting: HostingServices
    let model: RepositoryHostingModel
    var issues: IssuesModel { model.issues }
    var detail: IssueDetailModel { model.issues.detail }

    static func issueJSON(_ number: Int, title: String, state: String = "open", author: String = "jacky",
                          body: String = "", comments: Int = 0, updated: String = "2024-06-02T00:00:00Z") -> String {
        """
        { "id": \(500 + number), "number": \(number), "title": "\(title)", "body": "\(body)", "state": "\(state)",
          "user": { "id": 7, "login": "\(author)" }, "labels": [ { "name": "bug", "color": "ee0701" } ],
          "comments": \(comments), "html_url": "https://git.example.com:3000/jacky/repo/issues/\(number)",
          "created_at": "2024-06-01T00:00:00Z", "updated_at": "\(updated)", "pull_request": null }
        """
    }

    /// 列表：按 `state` 查询参数应答（路由不看 query，用 fallback）。`hasIssues: false` 时仓库详情说关了 Issue。
    init(permissions: String = #"{ "admin": false, "push": true, "pull": true }"#, hasIssues: Bool = true) async throws {
        fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
        try await fixture.git("remote", "add", "origin", "https://git.example.com:3000/jacky/repo.git", in: url)
        repository = try await fixture.openRepository(url)
        let repository = repository
        #expect(await UIProbe.waitUntil { repository.lastRefreshedAt != nil && !repository.remotes.isEmpty })

        stub.on(Self.api, json: """
        { "id": 42, "owner": { "id": 7, "login": "jacky" }, "name": "repo", "full_name": "jacky/repo",
          "html_url": "https://git.example.com:3000/jacky/repo", "default_branch": "main", "has_issues": \(hasIssues),
          "permissions": \(permissions) }
        """)
        let openList = "[\(Self.issueJSON(7, title: "登录失败", body: "- [ ] 复现", comments: 1)), \(Self.issueJSON(8, title: "第二个", updated: "2024-06-01T12:00:00Z"))]"
        let closedList = "[\(Self.issueJSON(5, title: "旧问题", state: "closed"))]"
        stub.fallback { request in
            guard request.method == "GET", request.path == "/api/v1/repos/jacky/repo/issues" else { return nil }
            let state = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?
                .queryItems?.first { $0.name == "state" }?.value
            return (200, Data((state == "closed" ? closedList : openList).utf8))
        }
        stub.on("\(Self.api)/issues/7", json: Self.issueJSON(7, title: "登录失败", body: "- [ ] 复现", comments: 1))
        stub.on("\(Self.api)/issues/7/comments", json: """
        [ { "id": 31, "user": { "id": 7, "login": "jacky" }, "body": "我来看", "created_at": "2024-06-01T10:00:00Z" } ]
        """)

        let accounts = AccountStore(defaults: UserDefaults(suiteName: "uGitTests.accounts.\(UUID().uuidString)")!,
                                    tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        try accounts.upsert(HostingAccount(endpoint: .gitea("https://git.example.com:3000")!, login: "jacky", id: 7, token: "pat"))
        hosting = HostingServices(accounts: accounts, clientConfiguration: stub.configuration, oauthInfo: nil)
        model = hosting.model(for: repository)
        await model.syncTarget()
        let model = model
        #expect(model.context != nil)
        #expect(await UIProbe.waitUntil { model.repositoryDetail != nil })
        if hasIssues {
            model.issues.load()
            #expect(await UIProbe.waitUntil { model.issues.list(.open).loaded })
        }
    }

    /// 选中 #7 并等评论、详情读完。
    func selectSeven() async throws {
        let issue = try #require(issues.list(.open).items.first { $0.number == 7 })
        issues.select(issue)
        await detail.thread.waitForComments()
    }

    func requests(_ method: String, _ suffix: String) -> [HostingStub.Request] {
        stub.requests.filter { $0.method == method && $0.path == "/api/v1/repos/jacky/repo\(suffix)" }
    }

    func jsonBody(_ request: HostingStub.Request?) -> [String: Any]? {
        request?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func stop() {
        repository.stop()
    }
}

@Suite("Issue 页：列表与详情", .serialized)
@MainActor
struct IssuesModelTests {
    typealias Harness = IssuesHarness

    @Test("进行中默认读一页；已关闭第一次切过去才读；读过的不重读，刷新才重读")
    func listsByFilter() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let issues = harness.issues
        #expect(issues.listed.map(\.number) == [7, 8])
        #expect(issues.listed.first?.labels.first?.color == "ee0701")
        #expect(!issues.list(.open).hasMore, "不满一页、没有总数时没有下一页")
        #expect(!issues.list(.closed).loaded)
        #expect(harness.requests("GET", "/issues").count == 1)

        issues.filter = .closed
        #expect(await UIProbe.waitUntil { issues.list(.closed).loaded })
        #expect(issues.listed.map(\.number) == [5])
        #expect(harness.requests("GET", "/issues").last?.url.query()?.contains("state=closed") == true)
        #expect(harness.requests("GET", "/issues").last?.url.query()?.contains("type=issues") == true)

        issues.filter = .open
        #expect(harness.requests("GET", "/issues").count == 2, "读过的不重读")
        issues.refresh()
        #expect(await UIProbe.waitUntil { harness.requests("GET", "/issues").count == 3 })
    }

    @Test("选中 Issue：读评论与单个 Issue；回复成功后清空草稿、接到末尾、评论数加一；失败留着草稿")
    func detailAndReply() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        try await harness.selectSeven()
        let detail = harness.detail
        #expect(detail.thread.commentsLoad == .loaded)
        #expect(detail.thread.comments.map(\.id) == ["comment-31"])
        #expect(harness.requests("GET", "/issues/7").isEmpty, "列表接口给的字段已经全了，选中时不再单读这个 Issue")

        harness.stub.on("\(Harness.api)/issues/7/comments", method: "POST", status: 201, json: """
        { "id": 32, "user": { "id": 7, "login": "jacky" }, "body": "修好了", "created_at": "2024-06-03T00:00:00Z" }
        """)
        detail.thread.draft = "  修好了  "
        #expect(detail.thread.canPost)
        await detail.thread.postComment()
        #expect(detail.thread.comments.map(\.id) == ["comment-31", "comment-32"])
        #expect(detail.thread.draft.isEmpty)
        #expect(harness.issues.selectedIssue?.commentCount == 2)
        #expect(harness.jsonBody(harness.requests("POST", "/issues/7/comments").last)?["body"] as? String == "修好了")

        harness.stub.on("\(Harness.api)/issues/7/comments", method: "POST", status: 403, json: #"{"message":"no permission"}"#)
        detail.thread.draft = "再说一句"
        await detail.thread.postComment()
        #expect(detail.thread.postError != nil)
        #expect(detail.thread.draft == "再说一句", "发失败不清空草稿")

        // 草稿按 Issue 分开存：切走再回来还在。
        detail.show(8)
        #expect(detail.thread.draft.isEmpty)
        detail.show(7)
        #expect(detail.thread.draft == "再说一句")
    }

    @Test("讨论：评论数为 0 时直接显示为空（不转圈），后台照样核对；看过的条目切回来先显示上次的，后台重读后再换")
    func commentsShownWithoutWaiting() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let issues = harness.issues
        let detail = harness.detail
        harness.stub.on("\(Harness.api)/issues/8/comments", json: "[]")

        let eight = try #require(issues.list(.open).items.first { $0.number == 8 })
        issues.select(eight)
        #expect(detail.thread.commentsLoad == .loaded, "列表说没有评论：不等网络")
        await detail.thread.waitForComments()
        #expect(harness.requests("GET", "/issues/8/comments").count == 1, "后台核对一次")

        try await harness.selectSeven()
        #expect(detail.thread.comments.map(\.id) == ["comment-31"])

        // 切回 #8 再切回 #7：#7 先显示上次读到的，同时重读；这次网络失败也不把已显示的换成报错。
        issues.select(eight)
        harness.stub.on("\(Harness.api)/issues/7/comments", status: 500, json: #"{"message":"boom"}"#)
        let seven = try #require(issues.list(.open).items.first { $0.number == 7 })
        issues.select(seven)
        #expect(detail.thread.commentsLoad == .loaded)
        #expect(detail.thread.comments.map(\.id) == ["comment-31"])
        await detail.thread.waitForComments()
        #expect(harness.requests("GET", "/issues/7/comments").count == 2)
        #expect(detail.thread.commentsLoad == .loaded)
        #expect(detail.thread.comments.map(\.id) == ["comment-31"])

        // 用户点刷新：失败要报出来。
        detail.thread.reloadComments()
        await detail.thread.waitForComments()
        if case .failed = detail.thread.commentsLoad {} else { Issue.record("手动刷新失败应显示原因") }
    }

    @Test("关闭：PATCH state=closed，挪进已关闭列表；选中期间仍留在进行中列表里，选别的就不再显示；再重新打开")
    func closeAndReopen() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let issues = harness.issues
        issues.filter = .closed
        #expect(await UIProbe.waitUntil { issues.list(.closed).loaded })
        issues.filter = .open
        try await harness.selectSeven()
        let seven = try #require(issues.selectedIssue)
        #expect(harness.detail.thread.canEdit(seven))

        harness.stub.on("\(Harness.api)/issues/7", method: "PATCH", json: Harness.issueJSON(7, title: "登录失败", state: "closed"))
        await harness.detail.setOpen(seven, isOpen: false)
        #expect(harness.jsonBody(harness.requests("PATCH", "/issues/7").last)?["state"] as? String == "closed")
        #expect(harness.jsonBody(harness.requests("PATCH", "/issues/7").last)?.count == 1)
        #expect(issues.selectedIssue?.state == .closed)
        #expect(issues.list(.open).items.map(\.number) == [8])
        #expect(issues.list(.closed).items.map(\.number) == [7, 5])
        #expect(issues.listed.map(\.number) == [7, 8], "刚关闭、还选中着：留在当前列表里")

        let eight = try #require(issues.list(.open).items.first)
        issues.select(eight)
        #expect(issues.listed.map(\.number) == [8])

        let closedSeven = try #require(issues.list(.closed).items.first)
        issues.select(closedSeven)
        harness.stub.on("\(Harness.api)/issues/7", method: "PATCH", json: Harness.issueJSON(7, title: "登录失败"))
        await harness.detail.setOpen(closedSeven, isOpen: true)
        #expect(issues.list(.open).items.map(\.number) == [7, 8])
        #expect(issues.list(.closed).items.map(\.number) == [5])
    }

    @Test("新建：POST issues 带标题正文，放进进行中最前面、切到进行中并选中")
    func create() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let issues = harness.issues
        issues.filter = .closed
        harness.stub.on("\(Harness.api)/issues", method: "POST", status: 201, json: Harness.issueJSON(9, title: "新问题", body: "细节"))
        try await issues.createIssue(CreateIssueRequest(title: "新问题", body: "细节"))
        #expect(harness.requests("GET", "/issues/9/comments").isEmpty, "刚新建的讨论一定是空的，不读")
        #expect(harness.detail.thread.commentsLoad == .loaded)
        let body = try #require(harness.jsonBody(harness.requests("POST", "/issues").last))
        #expect(body["title"] as? String == "新问题")
        #expect(body["body"] as? String == "细节")
        #expect(issues.filter == .open)
        #expect(issues.list(.open).items.first?.number == 9)
        #expect(issues.selectedIssue?.number == 9)
    }

    @Test("新建时一起给标签（按 id）、负责人、里程碑")
    func createWithMetadata() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        harness.stub.on("\(Harness.api)/issues", method: "POST", status: 201, json: Harness.issueJSON(9, title: "新问题"))
        try await harness.issues.createIssue(CreateIssueRequest(
            title: "新问题",
            labels: [HostingLabel(id: 2, name: "feature")],
            assignees: ["alice"],
            milestone: 3
        ))
        let body = try #require(harness.jsonBody(harness.requests("POST", "/issues").last))
        #expect(body["labels"] as? [Int] == [2])
        #expect(body["assignees"] as? [String] == ["alice"])
        #expect(body["milestone"] as? Int == 3)
    }

    @Test("筛选：标签 / 指派给我 / 我创建的 / 关键字按 Gitea 的查询参数发；改条件清掉两类列表重读当前这类；清除后回到不带条件")
    func filters() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let issues = harness.issues
        issues.filter = .closed
        #expect(await UIProbe.waitUntil { issues.list(.closed).loaded })
        issues.filter = .open
        func lastQuery() -> [String: String] {
            let items = harness.requests("GET", "/issues").last.flatMap {
                URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems
            } ?? []
            return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { $1 })
        }
        let before = harness.requests("GET", "/issues").count

        issues.labelFilter = "bug"
        #expect(await UIProbe.waitUntil { harness.requests("GET", "/issues").count == before + 1 && issues.list(.open).loaded })
        #expect(lastQuery()["labels"] == "bug")
        #expect(lastQuery()["state"] == "open")
        #expect(!issues.list(.closed).loaded, "条件变了，另一类也作废，切过去再读")
        #expect(issues.isFiltered)

        issues.scope = .assignedToMe
        #expect(await UIProbe.waitUntil { harness.requests("GET", "/issues").count == before + 2 && issues.list(.open).loaded })
        #expect(lastQuery()["assigned_by"] == "jacky")
        #expect(lastQuery()["labels"] == "bug")

        issues.scope = .createdByMe
        #expect(await UIProbe.waitUntil { harness.requests("GET", "/issues").count == before + 3 && issues.list(.open).loaded })
        #expect(lastQuery()["created_by"] == "jacky")
        #expect(lastQuery()["assigned_by"] == nil)

        issues.searchText = "登录"
        #expect(await UIProbe.waitUntil { harness.requests("GET", "/issues").count == before + 4 && issues.list(.open).loaded })
        #expect(lastQuery()["q"] == "登录")

        issues.clearFilters()
        #expect(await UIProbe.waitUntil { harness.requests("GET", "/issues").count == before + 5 && issues.list(.open).loaded })
        #expect(!issues.isFiltered)
        #expect(lastQuery()["labels"] == nil && lastQuery()["q"] == nil && lastQuery()["created_by"] == nil)

        issues.labelFilter = "bug"
        #expect(await UIProbe.waitUntil { harness.requests("GET", "/issues").count == before + 6 })
        await issues.waitForLoad()
        issues.reset()
        #expect(issues.labelFilter == nil)
        await issues.waitForLoad()
        #expect(harness.requests("GET", "/issues").count == before + 6, "reset 清条件不触发重读")
    }

    @Test("候选项：标签 / 可指派的人 / 里程碑第一次要用时读，读过不重读，force 重读；失败可重试")
    func options() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let issues = harness.issues
        harness.stub.on("\(Harness.api)/labels", json: ##"[ { "id": 1, "name": "bug", "color": "ee0701" }, { "id": 2, "name": "feature", "color": "#00FF00" } ]"##)
        harness.stub.on("\(Harness.api)/assignees", json: #"[ { "id": 7, "login": "jacky" }, { "id": 8, "login": "alice" } ]"#)
        harness.stub.on("\(Harness.api)/milestones", status: 500, json: #"{"message":"boom"}"#)

        issues.loadLabels()
        issues.loadAssignees()
        issues.loadMilestones()
        await issues.waitForLoad()
        #expect(issues.labelOptions.items.map(\.name) == ["bug", "feature"])
        #expect(issues.labelOptions.items.last?.color == "00ff00")
        #expect(issues.assigneeOptions.items.map(\.login) == ["jacky", "alice"])
        if case .failed = issues.milestoneOptions.load {} else { Issue.record("里程碑读取失败应显示原因") }
        #expect(harness.requests("GET", "/milestones").last?.url.query()?.contains("state=open") == true)

        issues.loadLabels()
        await issues.waitForLoad()
        #expect(harness.requests("GET", "/labels").count == 1, "读过不重读")
        issues.loadLabels(force: true)
        await issues.waitForLoad()
        #expect(harness.requests("GET", "/labels").count == 2)

        harness.stub.on("\(Harness.api)/milestones", json: #"[ { "id": 3, "title": "v1.0", "state": "open" } ]"#)
        issues.loadMilestones()
        await issues.waitForLoad()
        #expect(issues.milestoneOptions.items.map(\.title) == ["v1.0"], "失败过的再打开就重读")
    }

    @Test("详情改标签 / 负责人 / 里程碑：标签走 PUT labels 再读回；负责人、里程碑一次 PATCH；清里程碑发 0；失败只标那一项")
    func editMetadata() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        try await harness.selectSeven()
        let detail = harness.detail
        let seven = try #require(harness.issues.selectedIssue)

        harness.stub.on("\(Harness.api)/issues/7/labels", method: "PUT", json: "[]")
        await detail.toggleLabel(HostingLabel(id: 2, name: "feature"), on: seven)
        // 列表里的 bug 没带 id：按名字发。
        #expect(harness.jsonBody(harness.requests("PUT", "/issues/7/labels").last)?["labels"] as? [String] == ["bug", "feature"])
        #expect(harness.requests("GET", "/issues/7").count == 1, "只改标签时 PATCH 不收，读回这个 Issue")
        #expect(harness.requests("PATCH", "/issues/7").isEmpty)
        #expect(detail.savingMetadata == nil)

        harness.stub.on("\(Harness.api)/issues/7", method: "PATCH", json: Harness.issueJSON(7, title: "登录失败"))
        await detail.toggleAssignee(HostingUser(id: 8, login: "alice"), on: seven)
        #expect(harness.jsonBody(harness.requests("PATCH", "/issues/7").last)?["assignees"] as? [String] == ["alice"])

        await detail.setMilestone(HostingMilestone(id: 3, title: "v1.0"), on: seven)
        #expect(harness.jsonBody(harness.requests("PATCH", "/issues/7").last)?["milestone"] as? Int == 3)
        var withMilestone = seven
        withMilestone.milestone = HostingMilestone(id: 3, title: "v1.0")
        await detail.setMilestone(nil, on: withMilestone)
        #expect(harness.jsonBody(harness.requests("PATCH", "/issues/7").last)?["milestone"] as? Int == 0)
        let patches = harness.requests("PATCH", "/issues/7").count
        await detail.setMilestone(nil, on: seven)
        #expect(harness.requests("PATCH", "/issues/7").count == patches, "和现在一样就不发")

        harness.stub.on("\(Harness.api)/issues/7", method: "PATCH", status: 403, json: #"{"message":"no permission"}"#)
        await detail.toggleAssignee(HostingUser(id: 8, login: "alice"), on: seven)
        #expect(detail.metadataError(for: .assignees) != nil)
        #expect(detail.metadataError(for: .labels) == nil)
        detail.dismissMetadataError()
        #expect(detail.metadataError(for: .assignees) == nil)
    }

    @Test("能不能改标签 / 负责人 / 里程碑：要有推送或管理权限；不知道权限时放行")
    func triagePermission() async throws {
        #expect(!HostingEditPermission.canTriage(permissions: HostingRepositoryPermissions(admin: false, push: false, pull: true)))
        #expect(HostingEditPermission.canTriage(permissions: HostingRepositoryPermissions(admin: false, push: true, pull: true)))
        #expect(HostingEditPermission.canTriage(permissions: nil))
        let harness = try await Harness(permissions: #"{ "admin": false, "push": false, "pull": true }"#)
        defer { harness.stop() }
        #expect(!harness.issues.canTriage)
    }

    @Test("关闭原因：Gitea 没有，带了也不发 state_reason；状态文字按原因分")
    func closeReason() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        try await harness.selectSeven()
        let seven = try #require(harness.issues.selectedIssue)
        harness.stub.on("\(Harness.api)/issues/7", method: "PATCH", json: Harness.issueJSON(7, title: "登录失败", state: "closed"))
        await harness.detail.setOpen(seven, isOpen: false, reason: .notPlanned)
        let body = try #require(harness.jsonBody(harness.requests("PATCH", "/issues/7").last))
        #expect(body["state"] as? String == "closed")
        #expect(body["state_reason"] == nil)

        let notPlanned = HostingIssue(number: 1, title: "x", state: .closed, closeReason: .notPlanned)
        #expect(notPlanned.isClosedWithoutCompletion)
        #expect(notPlanned.stateSymbol == "slash.circle")
        #expect(HostingIssue(number: 1, title: "x", state: .closed, closeReason: .completed).stateSymbol == HostingIssue.State.closed.symbol)
        #expect(!HostingIssue(number: 1, title: "x", state: .open, closeReason: .notPlanned).isClosedWithoutCompletion)
    }

    @Test("编辑：只发改了的字段；失败时对话框和草稿都留着；什么都没改就直接关掉不发请求")
    func edit() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        try await harness.selectSeven()
        let detail = harness.detail
        let seven = try #require(harness.issues.selectedIssue)

        detail.thread.beginEdit(seven)
        await detail.thread.saveEdit()
        #expect(detail.thread.editDraft == nil)
        #expect(harness.requests("PATCH", "/issues/7").isEmpty)

        detail.thread.beginEdit(seven)
        detail.thread.editDraft?.title = "  登录失败（Safari）  "
        harness.stub.on("\(Harness.api)/issues/7", method: "PATCH", status: 500, json: #"{"message":"boom"}"#)
        await detail.thread.saveEdit()
        #expect(detail.thread.editDraft?.title == "  登录失败（Safari）  ")
        #expect(detail.thread.editError != nil)

        harness.stub.on("\(Harness.api)/issues/7", method: "PATCH", json: Harness.issueJSON(7, title: "登录失败（Safari）", body: "- [ ] 复现"))
        await detail.thread.saveEdit()
        #expect(detail.thread.editDraft == nil)
        let body = try #require(harness.jsonBody(harness.requests("PATCH", "/issues/7").last))
        #expect(body.count == 1)
        #expect(body["title"] as? String == "登录失败（Safari）")
        #expect(harness.issues.selectedIssue?.title == "登录失败（Safari）")
        #expect(harness.issues.list(.open).items.first?.title == "登录失败（Safari）")
    }

    @Test("勾选正文里的任务：重读后翻转同一项写回")
    func toggleTask() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        try await harness.selectSeven()
        harness.stub.on("\(Harness.api)/issues/7", method: "PATCH", json: Harness.issueJSON(7, title: "登录失败", body: "- [x] 复现"))
        await harness.detail.thread.toggleTask(0)
        #expect(harness.jsonBody(harness.requests("PATCH", "/issues/7").last)?["body"] as? String == "- [x] 复现")
        #expect(harness.issues.selectedIssue?.body == "- [x] 复现")
        #expect(harness.detail.thread.taskError == nil)
    }

    @Test("仓库关闭了 Issue：以仓库详情的 has_issues 为准，页面显示说明，不去读列表")
    func disabled() async throws {
        let harness = try await Harness(hasIssues: false)
        defer { harness.stop() }
        #expect(harness.issues.isDisabled)
        #expect(harness.requests("GET", "/issues").isEmpty)
    }

    @Test("编辑权限：作者本人（不分大小写），或有推送 / 管理权限；权限不知道时放行")
    func editPermission() {
        let author = HostingUser(id: 1, login: "Alice")
        let readOnly = HostingRepositoryPermissions(admin: false, push: false, pull: true)
        #expect(HostingEditPermission.canEdit(author: author, login: "alice", permissions: readOnly))
        #expect(!HostingEditPermission.canEdit(author: author, login: "bob", permissions: readOnly))
        #expect(HostingEditPermission.canEdit(author: author, login: "bob", permissions: HostingRepositoryPermissions(admin: false, push: true, pull: true)))
        #expect(HostingEditPermission.canEdit(author: author, login: "bob", permissions: nil))
    }

    @Test("导航：Issue 紧跟 PR，⌘1–⌘9 各不相同")
    func navigationOrder() {
        let all = WorkspaceSection.allCases
        #expect(all.firstIndex(of: .issues) == all.firstIndex(of: .pullRequests).map { $0 + 1 })
        #expect(all.map(\.shortcut) == Array("123456789"))
    }
}
