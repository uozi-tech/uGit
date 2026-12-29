import GitKit
import Foundation
import HostingKit
import Testing
@testable import uGit

/// PR 详情的夹具：真实 git 仓库（`UIFixture` 隔离配置）、remote 指向一个 Gitea 地址、有对应账号，托管 API 全走
/// `HostingStub`（不发真实请求）。open 列表里有一个 #6。界面测试（`UITests.PullRequestDetail`）也用它。
@MainActor
final class PullRequestDetailHarness {
    static let api = "https://git.example.com:3000/api/v1/repos/jacky/repo"
    static let headSHA = "3333333333333333333333333333333333333333"

    let fixture: UIFixture
    let stub = HostingStub()
    let repository: RepositoryModel
    let hosting: HostingServices
    let model: RepositoryHostingModel
    var detail: PullRequestDetailModel { model.pullRequestDetail }

    static func pullJSON(state: String = "open", merged: Bool = false, mergeable: Bool? = true, reviewers: [String] = [], body: String = "## Summary\\n\\nFixes `foo`.") -> String {
        let requested = reviewers.map { #"{ "id": 9, "login": "\#($0)" }"# }.joined(separator: ", ")
        let mergeableField = mergeable.map { "\"mergeable\": \($0)," } ?? ""
        return """
        { "id": 902, "number": 6, "user": { "id": 7, "login": "jacky" },
          "title": "feat: 新功能", "body": "\(body)", "state": "\(state)", "merged": \(merged), \(mergeableField)
          "requested_reviewers": [\(requested)],
          "html_url": "https://git.example.com:3000/jacky/repo/pulls/6",
          "created_at": "2024-06-03T10:00:00Z", "updated_at": "2024-06-03T10:00:00Z",
          "head": { "ref": "feature/x", "sha": "\(headSHA)", "repo": null },
          "base": { "ref": "main", "sha": "2222222222222222222222222222222222222222", "repo": null } }
        """
    }

    /// 列表里一条已结束的 PR。
    static func ended(_ number: Int, merged: Bool = true) -> String {
        pullJSON(state: "closed", merged: merged).replacingOccurrences(of: "\"number\": 6", with: "\"number\": \(number)")
    }

    static let commentsJSON = """
    [ { "id": 31, "user": { "id": 7, "login": "jacky" }, "body": "先合 **main** 再说。",
        "html_url": "https://git.example.com:3000/jacky/repo/pulls/6#issuecomment-31", "created_at": "2024-06-03T11:00:00Z" } ]
    """

    static let reviewsJSON = """
    [ { "id": 13, "user": { "id": 9, "login": "reviewer" }, "state": "APPROVED", "body": "可以合了", "comments_count": 0,
        "submitted_at": "2024-06-03T14:00:00Z" } ]
    """

    init() async throws {
        fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
        try await fixture.git("remote", "add", "origin", "https://git.example.com:3000/jacky/repo.git", in: url)
        repository = try await fixture.openRepository(url)
        let repository = repository
        #expect(await UIProbe.waitUntil { repository.lastRefreshedAt != nil && !repository.remotes.isEmpty })

        // 仓库详情：允许三种合并方式，默认压缩合并；当前账号能推送。
        stub.on(Self.api, json: """
        { "id": 42, "owner": { "id": 7, "login": "jacky" }, "name": "repo", "full_name": "jacky/repo", "private": true,
          "html_url": "https://git.example.com:3000/jacky/repo", "default_branch": "main",
          "permissions": { "admin": true, "push": true, "pull": true },
          "allow_merge_commits": true, "allow_rebase": true, "allow_squash_merge": true, "default_merge_style": "squash" }
        """)
        // 列表接口不带「能否合并」，单个 PR 的接口带。
        stub.on("\(Self.api)/pulls", json: "[\(Self.pullJSON(mergeable: nil))]")
        stub.on("\(Self.api)/pulls/6", json: Self.pullJSON())
        stub.on("\(Self.api)/issues/6/comments", json: Self.commentsJSON)
        stub.on("\(Self.api)/pulls/6/reviews", json: Self.reviewsJSON)
        // 合并 / 关闭之后，客户端按 PR 自己的 ref 取头提交。
        stub.on("\(Self.api)/git/refs/pull/6/head", json: #"[{"ref": "refs/pull/6/head", "object": {"sha": "\#(Self.headSHA)"}}]"#)
        // 提交没有 CI。
        stub.fallback { request in
            request.path.contains("/commits/") ? (200, Data("[]".utf8)) : nil
        }

        let accounts = AccountStore(defaults: UserDefaults(suiteName: "uGitTests.accounts.\(UUID().uuidString)")!,
                                    tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        try accounts.upsert(HostingAccount(endpoint: .gitea("https://git.example.com:3000")!, login: "jacky", id: 7, token: "pat"))
        hosting = HostingServices(accounts: accounts, clientConfiguration: stub.configuration, oauthInfo: nil)
        model = hosting.model(for: repository)
        model.pullRequestDetail.mergeabilityRetryDelay = .milliseconds(10)
        await model.syncTarget()
        let model = model
        #expect(model.context != nil)
        #expect(await UIProbe.waitUntil { model.repositoryDetail != nil })
        model.loadPullRequests()
        #expect(await UIProbe.waitUntil { model.pullRequestsLoaded })
    }

    /// 选中 #6 并等对话、详情读完。
    func select() async {
        model.selectedPullRequestNumber = 6
        detail.show(6)
        await detail.waitForLoad()
    }

    var pullRequest: HostingPullRequest? { model.selectedPullRequest }

    func requests(_ method: String, _ suffix: String) -> [HostingStub.Request] {
        stub.requests.filter { $0.method == method && $0.url.absoluteString.hasPrefix("\(Self.api)\(suffix)") && $0.path.hasSuffix(suffix) }
    }

    func jsonBody(_ request: HostingStub.Request?) -> [String: Any]? {
        request?.body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }

    func stop() {
        repository.stop()
    }
}

@Suite("PR 详情：合并闸门")
@MainActor
struct PullRequestMergeGateTests {
    private func pullRequest(state: HostingPullRequest.State = .open, draft: Bool = false,
                             mergeability: HostingPullRequest.Mergeability? = .mergeable) -> HostingPullRequest {
        HostingPullRequest(number: 1, title: "t", state: state, isDraft: draft,
                           head: HostingPullRequestRef(ref: "feature", sha: "aaa"), base: HostingPullRequestRef(ref: "main", sha: "bbb"),
                           mergeability: mergeability)
    }

    @Test("能合并：open、平台说可合并、检查通过或没有检查、有推送权限（或不知道）")
    func allowed() {
        #expect(PullRequestMergeGate.blocker(pullRequest: pullRequest(), checks: .success, canPush: true) == nil)
        #expect(PullRequestMergeGate.blocker(pullRequest: pullRequest(), checks: nil, canPush: nil) == nil)
        #expect(PullRequestMergeGate.blocker(pullRequest: pullRequest(mergeability: nil), checks: nil, canPush: true) == nil)
    }

    @Test("拦住并说明原因：状态、权限、草稿、冲突、分支保护、落后、还在算、检查失败 / 进行中")
    func blocked() {
        typealias Gate = PullRequestMergeGate
        #expect(Gate.blocker(pullRequest: pullRequest(state: .merged), checks: .success, canPush: true) == .merged)
        #expect(Gate.blocker(pullRequest: pullRequest(state: .closed), checks: .success, canPush: true) == .closed)
        #expect(Gate.blocker(pullRequest: pullRequest(), checks: .success, canPush: false) == .noPermission)
        #expect(Gate.blocker(pullRequest: pullRequest(draft: true), checks: .success, canPush: true) == .draft)
        #expect(Gate.blocker(pullRequest: pullRequest(mergeability: .draft), checks: .success, canPush: true) == .draft)
        #expect(Gate.blocker(pullRequest: pullRequest(mergeability: .conflicting), checks: .success, canPush: true) == .conflicts)
        #expect(Gate.blocker(pullRequest: pullRequest(mergeability: .blocked), checks: .success, canPush: true) == .protection)
        #expect(Gate.blocker(pullRequest: pullRequest(mergeability: .behind), checks: .success, canPush: true) == .behind)
        #expect(Gate.blocker(pullRequest: pullRequest(mergeability: .unknown), checks: .success, canPush: true) == .computing)
        #expect(Gate.blocker(pullRequest: pullRequest(), checks: .failure, canPush: true) == .checksFailed)
        #expect(Gate.blocker(pullRequest: pullRequest(), checks: .pending, canPush: true) == .checksPending)
        // 平台说有检查没过、这边还没查到结论：按进行中拦住；查到通过了就放行。
        #expect(Gate.blocker(pullRequest: pullRequest(mergeability: .unstable), checks: nil, canPush: true) == .checksPending)
        #expect(Gate.blocker(pullRequest: pullRequest(mergeability: .unstable), checks: .success, canPush: true) == nil)
        // 冲突比检查失败更靠前：先解决冲突。
        #expect(Gate.blocker(pullRequest: pullRequest(mergeability: .conflicting), checks: .failure, canPush: true) == .conflicts)
        for blocker in [Gate.Blocker.merged, .closed, .noPermission, .draft, .conflicts, .protection, .behind, .computing, .checksFailed, .checksPending] {
            #expect(!blocker.message.isEmpty)
        }
    }

    @Test("有合并条件：要批准还没批准 → 拦住并说清差几个；能开自动合并；平台说 mergeable 也不放行（Gitea 的 mergeable 只管冲突）")
    func reviewRequired() {
        typealias Gate = PullRequestMergeGate
        let requirements = PullRequestMergeRequirements(reviewDecision: .reviewRequired, requiredApprovals: 1, viewerCanMerge: true)
        let verdict = Gate.evaluate(pullRequest: pullRequest(), requirements: requirements, checks: .success, canPush: true)
        #expect(verdict.blockers == [.reviewRequired(approvals: 0, required: 1)])
        #expect(verdict.canEnableAutoMerge)
        #expect(verdict.conditions.map(\.kind) == [.reviews, .checks, .conflicts])
        #expect(verdict.conditions[0].status == .failed)
        #expect(verdict.conditions[0].title.contains("1"))
        #expect(!Gate.Blocker.reviewRequired(approvals: 0, required: 1).message.isEmpty)
        #expect(!Gate.Blocker.reviewRequired(approvals: 0, required: nil).message.isEmpty)

        // 批准够了、必需检查都过了：放行；条件全是满足。
        let approved = PullRequestMergeRequirements(reviewDecision: .approved, requiredApprovals: 1,
                                                    approvals: [HostingUser(id: 2, login: "alice")],
                                                    requiredChecks: [.init(name: "ci", state: .success)])
        let ok = Gate.evaluate(pullRequest: pullRequest(), requirements: approved, checks: .success, canPush: true)
        #expect(ok.blocker == nil)
        #expect(!ok.canEnableAutoMerge)
        #expect(ok.conditions.allSatisfy { $0.status == .met })
    }

    @Test("有合并条件：只有必需的检查拦合并，不必需的没过只提醒；所有原因都列出、按先后排")
    func requiredChecksAndAllReasons() {
        typealias Gate = PullRequestMergeGate
        // 没有必需检查：整体失败只是提醒（GitHub unstable 本来就能合并）。
        let none = PullRequestMergeRequirements()
        let warn = Gate.evaluate(pullRequest: pullRequest(mergeability: .unstable), requirements: none, checks: .failure, canPush: true)
        #expect(warn.blocker == nil)
        #expect(warn.conditions.first { $0.kind == .checks }?.status == .warning)

        // 必需检查还没上报 + 请求修改 + 不在合并名单：三条都拦，权限排最前；不能开自动合并（权限等不来）。
        let many = PullRequestMergeRequirements(
            reviewDecision: .changesRequested,
            changesRequestedBy: [HostingUser(id: 3, login: "bob")],
            requiredChecks: [.init(name: "lint", state: nil)],
            viewerCanMerge: false
        )
        let verdict = Gate.evaluate(pullRequest: pullRequest(), requirements: many, checks: .success, canPush: true)
        #expect(verdict.blockers == [.cannotMergeIntoBranch("main"), .changesRequested(["bob"]), .checksPending])
        #expect(!verdict.canEnableAutoMerge)
        #expect(verdict.conditions.map(\.kind) == [.reviews, .checks, .conflicts, .permission])

        // 已开了自动合并：不再提供开启。
        var scheduled = PullRequestMergeRequirements(reviewDecision: .reviewRequired)
        scheduled.autoMerge = .init(method: .merge)
        #expect(!Gate.evaluate(pullRequest: pullRequest(), requirements: scheduled, checks: nil, canPush: true).canEnableAutoMerge)
        // GitHub 说不能开（仓库没允许自动合并）。
        let disallowed = PullRequestMergeRequirements(reviewDecision: .reviewRequired, viewerCanEnableAutoMerge: false)
        #expect(!Gate.evaluate(pullRequest: pullRequest(), requirements: disallowed, checks: nil, canPush: true).canEnableAutoMerge)

        // GitHub blocked、上面找不出具体原因：笼统的分支保护。
        let blocked = Gate.evaluate(pullRequest: pullRequest(mergeability: .blocked), requirements: none, checks: .success, canPush: true)
        #expect(blocked.blockers == [.protection])
        #expect(blocked.canEnableAutoMerge)
    }

    @Test("合并被平台拒绝：405 / 409 给出具体说法并附上平台原话；别的错误走通用文案")
    func mergeFailureMessages() {
        let notMergeable = PullRequestDetailModel.mergeFailureMessage(HostingError.http(status: 405, message: "User not allowed to merge PR"))
        #expect(notMergeable.contains("平台拒绝合并"))
        #expect(notMergeable.hasSuffix("User not allowed to merge PR"))
        let moved = PullRequestDetailModel.mergeFailureMessage(HostingError.http(status: 409, message: "Head branch was modified."))
        #expect(moved.contains("新提交"))
        #expect(moved.hasSuffix("Head branch was modified."))
        let forbidden = PullRequestDetailModel.mergeFailureMessage(HostingError.forbidden(message: "Resource not accessible by integration"))
        #expect(forbidden == HostingErrorPresentation.message(for: HostingError.forbidden(message: "Resource not accessible by integration")))
        #expect(forbidden.contains("Resource not accessible by integration"), "token 权限不够时平台的原话要露出来")
    }
}

/// 对话、回复、合并、关闭 / 重新打开（模型层）。真实 git + `HostingStub`，串行。
@Suite("PR 详情：对话与合并", .serialized)
@MainActor
struct PullRequestDetailModelTests {
    typealias Harness = PullRequestDetailHarness

    @Test("Gitea 的名单里还留着审查过的人：评审人显示结论；重新请求审查后显示等待审查，刷新列表也不变")
    func reviewerStatusFollowsReviews() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        harness.stub.on("\(Harness.api)/pulls", json: "[\(Harness.pullJSON(mergeable: nil, reviewers: ["reviewer"]))]")
        harness.stub.on("\(Harness.api)/pulls/6", json: Harness.pullJSON(reviewers: ["reviewer"]))
        harness.model.loadPullRequests(force: true)
        let model = harness.model
        #expect(await UIProbe.waitUntil { model.pullRequests.first?.requestedReviewers.count == 1 && !model.isLoadingPullRequests })
        #expect(harness.detail.reviewers(for: try #require(model.pullRequests.first)).map(\.status) == [.unknown], "审查记录还没读到")

        await harness.select()
        #expect(harness.detail.reviewers(for: try #require(harness.pullRequest)).map(\.status) == [.approved])

        harness.stub.on("\(Harness.api)/pulls/6/reviews", json: """
        [ { "id": 13, "user": { "id": 9, "login": "reviewer" }, "state": "APPROVED", "body": "可以合了", "comments_count": 0,
            "submitted_at": "2024-06-03T14:00:00Z" },
          { "id": 14, "user": { "id": 9, "login": "reviewer" }, "state": "REQUEST_REVIEW", "body": "", "comments_count": 0,
            "submitted_at": "2024-06-03T15:00:00Z" } ]
        """)
        harness.detail.reload()
        await harness.detail.waitForLoad()
        #expect(harness.detail.reviewers(for: try #require(harness.pullRequest)).map(\.status) == [.requested])

        // 列表接口给的名单没筛过：详情开着的这个先沿用筛过的，不闪回「批准」。
        model.applyPullRequests(model.pullRequests.map {
            var listed = $0
            listed.requestedReviewersMayIncludeReviewed = true
            return listed
        })
        #expect(harness.detail.reviewers(for: try #require(harness.pullRequest)).map(\.status) == [.requested])
        await harness.detail.waitForLoad()
        #expect(harness.detail.reviewers(for: try #require(harness.pullRequest)).map(\.status) == [.requested])
    }

    @Test("选中 PR：读对话（评论 + 审查）和单个 PR 的「能否合并」；合并方式取仓库设置，默认方式在前")
    func loadsConversationAndMergeability() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        #expect(harness.model.pullRequests.first?.mergeability == nil, "列表接口没给")

        await harness.select()
        #expect(harness.detail.thread.commentsLoad == .loaded)
        #expect(harness.detail.thread.comments.map(\.id) == ["comment-31", "review-13"])
        #expect(harness.detail.thread.comments[1].kind == .review(.approved))
        #expect(harness.pullRequest?.mergeability == .mergeable)
        #expect(!harness.detail.isLoadingDetail)
        let pullRequest = try #require(harness.pullRequest)
        #expect(harness.detail.mergeBlocker(for: pullRequest) == nil)

        #expect(harness.detail.mergeMethods == [.squash, .merge, .rebase])
        #expect(harness.detail.mergeMethod == .squash)
        harness.detail.preferredMergeMethod = .rebase
        #expect(harness.detail.mergeMethod == .rebase)

        // 同一个 PR 再 show 不重读；换成 nil 清空。
        let before = harness.requests("GET", "/issues/6/comments").count
        harness.detail.show(6)
        await harness.detail.waitForLoad()
        #expect(harness.requests("GET", "/issues/6/comments").count == before)
        harness.detail.show(nil)
        #expect(harness.detail.thread.comments.isEmpty)
        #expect(harness.detail.thread.commentsLoad == .idle)
    }

    @Test("PR 列表筛选：已合并 / 已关闭各自第一次切过去才读，切回来不重读；选中已结束的 PR 刷新后不丢")
    func listFilter() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let model = harness.model
        #expect(model.pullRequestFilter == .open)
        #expect(model.listedPullRequests.map(\.number) == [6])
        let endedLoads = { harness.stub.requests.filter { $0.url.query?.contains("state=closed") == true }.count }
        #expect(endedLoads() == 0, "没切过去就不读已结束的")

        let open = Harness.pullJSON()
        harness.stub.on("\(Harness.api)/pulls", json: "[\(Harness.ended(7)), \(Harness.ended(8, merged: false))]")
        model.pullRequestFilter = .merged
        #expect(await UIProbe.waitUntil { model.listedPullRequestsLoaded })
        #expect(model.listedPullRequests.map(\.number) == [7])
        #expect(endedLoads() == 1)
        model.pullRequestFilter = .closed
        #expect(!model.listedPullRequestsLoaded, "还没读完时不能当成空列表")
        #expect(await UIProbe.waitUntil { model.listedPullRequestsLoaded })
        #expect(model.listedPullRequests.map(\.number) == [8])
        #expect(endedLoads() == 2)
        model.pullRequestFilter = .merged
        #expect(model.listedPullRequests.map(\.number) == [7])
        #expect(endedLoads() == 2, "读过的切回来不再读")
        model.pullRequestFilter = .closed

        // 选中已结束的 #8：详情能拿到；刷新进行中的列表（不含它）后选中还在。
        model.selectedPullRequestNumber = 8
        #expect(model.selectedPullRequest?.state == .closed)
        harness.stub.on("\(Harness.api)/pulls", json: "[\(open)]")
        model.loadPullRequests(force: true)
        #expect(await UIProbe.waitUntil { !model.isLoadingPullRequests })
        #expect(model.selectedPullRequestNumber == 8)
        model.pullRequestFilter = .open
        #expect(model.listedPullRequests.map(\.number) == [6])
    }

    @Test("已结束的 PR 按页接着读：两类各翻各的；下一页按号去重并入；到底后不再发请求")
    func endedPagination() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let model = harness.model
        harness.stub.on("\(Harness.api)/pulls", json: "[\((100...149).map { Harness.ended($0) }.joined(separator: ","))]")
        model.pullRequestFilter = .merged
        #expect(await UIProbe.waitUntil { model.listedPullRequestsLoaded })
        #expect(model.listedPullRequests.count == 50)
        #expect(model.listedPullRequestsHaveMore, "首页取满了，应还有下一页")

        // 第二页：和首页重一条（翻页期间有 PR 被更新挪了位置），再加两条新的，不满一页。
        harness.stub.on("\(Harness.api)/pulls", json: "[\((149...151).map { Harness.ended($0) }.joined(separator: ","))]")
        model.loadMoreEndedPullRequests(.merged)
        #expect(await UIProbe.waitUntil { !model.endedPullRequests(.merged).list.isLoadingMore })
        #expect(model.listedPullRequests.count == 52, "同号去重")
        #expect(Set(model.listedPullRequests.map(\.number)).count == 52)
        #expect(!model.listedPullRequestsHaveMore, "不满一页即到底")
        #expect(!model.endedPullRequests(.closed).list.loaded, "另一类没动")
        let pages = harness.stub.requests
            .filter { $0.url.query?.contains("state=closed") == true }
            .compactMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "page" }?.value }
        #expect(pages == ["1", "2"])

        // 到底了再调不发请求。
        let before = harness.stub.requests.count
        model.loadMoreEndedPullRequests(.merged)
        #expect(harness.stub.requests.count == before)
    }

    @Test("详情开着的已结束 PR：刷新首页、接下一页时被列表里没筛过评审人的那份换掉后，都会重读详情筛掉审查过的人")
    func endedListKeepsReviewersFiltered() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let model = harness.model
        let eight = Harness.pullJSON(state: "closed", reviewers: ["reviewer"]).replacingOccurrences(of: "\"number\": 6", with: "\"number\": 8")
        let firstPage = "[\(([eight] + (100...148).map { Harness.ended($0, merged: false) }).joined(separator: ","))]"
        harness.stub.on("\(Harness.api)/pulls/8", json: eight)
        harness.stub.on("\(Harness.api)/pulls/8/reviews", json: Harness.reviewsJSON)
        harness.stub.on("\(Harness.api)/issues/8/comments", json: "[]")
        harness.stub.on("\(Harness.api)/pulls", json: firstPage)
        model.pullRequestFilter = .closed
        #expect(await UIProbe.waitUntil { model.listedPullRequestsLoaded })
        #expect(model.listedPullRequestsHaveMore)
        let filtered = { model.selectedPullRequest?.requestedReviewersMayIncludeReviewed == false && model.selectedPullRequest?.requestedReviewers.isEmpty == true }

        model.selectedPullRequestNumber = 8
        harness.detail.show(8)
        await harness.detail.waitForLoad()
        #expect(filtered())

        let detailReads = { harness.requests("GET", "/pulls/8").count }
        var before = detailReads()
        model.loadEndedPullRequests(.closed, force: true)
        #expect(await UIProbe.waitUntil { detailReads() > before && filtered() })

        // 翻页期间 #8 被更新，又出现在下一页里。
        before = detailReads()
        harness.stub.on("\(Harness.api)/pulls", json: "[\(eight)]")
        model.loadMoreEndedPullRequests(.closed)
        #expect(await UIProbe.waitUntil { detailReads() > before && filtered() })
    }

    @Test("读对话失败：原因（含平台原话）放进 failed，不当成「没有评论」")
    func conversationFailure() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        harness.stub.on("\(Harness.api)/issues/6/comments", status: 403, json: #"{"message":"token does not have required scope"}"#)
        await harness.select()
        guard case .failed(let message) = harness.detail.thread.commentsLoad else {
            Issue.record("应该是 failed：\(harness.detail.thread.commentsLoad)")
            return
        }
        #expect(message.contains("token does not have required scope"))
        #expect(harness.detail.thread.comments.isEmpty)
    }

    @Test("回复：发成功清空草稿并接到对话末尾；失败时草稿留着、原因露出来；草稿按 PR 号各存各的")
    func postComment() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()

        #expect(!harness.detail.thread.canPost)
        harness.detail.thread.draft = "  \n"
        #expect(!harness.detail.thread.canPost, "只有空白不能发")
        await harness.detail.thread.postComment()
        #expect(harness.requests("POST", "/issues/6/comments").isEmpty)

        // 失败：403，平台说 token 权限不够。
        harness.stub.on("\(Harness.api)/issues/6/comments", method: "POST", status: 403, json: #"{"message":"token does not have required scope: write:issue"}"#)
        harness.detail.thread.draft = "收到"
        await harness.detail.thread.postComment()
        #expect(harness.detail.thread.draft == "收到", "没发出去不清草稿")
        let failure = try #require(harness.detail.thread.postError)
        #expect(failure.contains("没有权限"))
        #expect(failure.contains("token does not have required scope: write:issue"))
        #expect(harness.detail.thread.comments.count == 2)

        // 成功。
        harness.stub.on("\(Harness.api)/issues/6/comments", method: "POST", status: 201, json: """
        { "id": 36, "user": { "id": 7, "login": "jacky" }, "body": "收到", "created_at": "2024-06-04T09:00:00Z" }
        """)
        await harness.detail.thread.postComment()
        #expect(harness.detail.thread.postError == nil)
        #expect(harness.detail.thread.draft.isEmpty)
        #expect(harness.detail.thread.comments.map(\.id) == ["comment-31", "review-13", "comment-36"])
        #expect(!harness.detail.thread.isPosting)
        let sent = try #require(harness.jsonBody(harness.requests("POST", "/issues/6/comments").last))
        #expect(sent["body"] as? String == "收到")

        // 草稿跟着 PR 号走。
        harness.detail.thread.draft = "半句话"
        harness.detail.show(7)
        #expect(harness.detail.thread.draft.isEmpty)
        harness.detail.show(6)
        #expect(harness.detail.thread.draft == "半句话")
    }

    @Test("合并：先弹确认，确认后带合并方式与看到的 head sha 发请求；合并后的 PR 留在列表里（选中着），状态变已合并")
    func merge() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        let pullRequest = try #require(harness.pullRequest)
        harness.detail.preferredMergeMethod = .rebase

        harness.detail.requestMerge(pullRequest)
        let confirmation = try #require(harness.repository.confirmation)
        #expect(confirmation.title == "合并 #6？")
        #expect(confirmation.message.contains("变基合并"))
        #expect(confirmation.message.contains("feature/x") && confirmation.message.contains("main"))
        #expect(harness.requests("POST", "/pulls/6/merge").isEmpty, "确认之前不发请求")

        // 平台上：合并成功，之后 open 列表里没有它了，单个 PR 是已合并。
        harness.stub.on("\(Harness.api)/pulls/6/merge", method: "POST", json: "")
        harness.stub.on("\(Harness.api)/pulls", json: "[]")
        harness.stub.on("\(Harness.api)/pulls/6", json: Harness.pullJSON(state: "closed", merged: true))
        harness.repository.confirmation = nil
        confirmation.action()

        let model = harness.model
        #expect(await UIProbe.waitUntil { model.selectedPullRequest?.state == .merged && model.pullRequestDetail.action == nil })
        let body = try #require(harness.jsonBody(harness.requests("POST", "/pulls/6/merge").first))
        #expect(body["Do"] as? String == "rebase")
        #expect(body["head_commit_id"] as? String == Harness.headSHA)
        #expect(harness.detail.actionError == nil)
        #expect(harness.model.operation == .succeeded("已合并 #6：feat: 新功能"))

        // 列表重读（open 为空）之后：open 列表里没有它了（标题栏下拉、助手不再把它当进行中的 PR），
        // PR 页的列表和详情栏还显示选中的这一条；合并闸门说「已合并」。
        #expect(await UIProbe.waitUntil { !model.isLoadingPullRequests })
        await harness.detail.waitForLoad()
        #expect(harness.model.pullRequests.isEmpty)
        #expect(harness.model.listedPullRequests.map(\.number) == [6])
        #expect(harness.model.selectedPullRequestNumber == 6)
        let merged = try #require(harness.pullRequest)
        #expect(harness.detail.mergeBlocker(for: merged) == .merged)
        harness.detail.requestMerge(merged)
        #expect(harness.repository.confirmation == nil, "已合并的不再弹确认")

        // 不再选中它：列表里就不显示了。
        harness.model.selectedPullRequestNumber = nil
        #expect(harness.model.listedPullRequests.isEmpty)
        harness.model.loadPullRequests(force: true)
        #expect(await UIProbe.waitUntil { !model.isLoadingPullRequests })
        #expect(harness.model.finishedPullRequest == nil)
    }

    @Test("合并被平台拒绝（405）：原因写进 actionError，PR 仍是进行中；不能合并时不弹确认")
    func mergeRejected() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        let pullRequest = try #require(harness.pullRequest)

        harness.stub.on("\(Harness.api)/pulls/6/merge", method: "POST", status: 405, json: #"{"message":"User not allowed to merge PR"}"#)
        await harness.detail.merge(pullRequest, method: .merge)
        let failure = try #require(harness.detail.actionError)
        #expect(failure.contains("平台拒绝合并"))
        #expect(failure.contains("User not allowed to merge PR"))
        #expect(harness.detail.action == nil)
        #expect(harness.pullRequest?.state == .open)
        harness.detail.dismissActionError()
        #expect(harness.detail.actionError == nil)

        // 有冲突：闸门拦住，requestMerge 不弹确认。
        await harness.detail.waitForLoad()
        harness.model.replacePullRequest({ var copy = pullRequest; copy.mergeability = .conflicting; return copy }())
        let conflicting = try #require(harness.pullRequest)
        #expect(harness.detail.mergeBlocker(for: conflicting) == .conflicts)
        harness.detail.requestMerge(conflicting)
        #expect(harness.repository.confirmation == nil)
    }

    @Test("建 PR 前比远端跟踪分支：上游相对 origin/main 没有新提交为 0，推了新提交后为 1；本地没有目标分支时比不了（nil）")
    func commitsAheadOfBase() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        let root = harness.repository.root
        let fixture = harness.fixture
        _ = try await fixture.git("update-ref", "refs/remotes/origin/main", "HEAD", in: root)
        _ = try await fixture.git("checkout", "-q", "-b", "dev", in: root)
        _ = try await fixture.git("update-ref", "refs/remotes/origin/dev", "HEAD", in: root)
        _ = try await fixture.git("branch", "-q", "--set-upstream-to=origin/dev", in: root)
        let repository = harness.repository
        repository.refreshNow()
        #expect(await UIProbe.waitUntil { repository.status?.branch.upstream == "origin/dev" })
        #expect(await harness.model.currentBranchCommitsAhead(of: "main") == 0)
        #expect(await harness.model.currentBranchCommitsAhead(of: "release") == nil, "本地没有 origin/release")

        // 本地提交了、还没推：上游没变，仍是 0（PR 比的是远端）；推上去（这里直接挪跟踪分支）后为 1。
        try await fixture.commit(["b.txt": "b\n"], message: "feat: b", in: root)
        #expect(await harness.model.currentBranchCommitsAhead(of: "main") == 0)
        _ = try await fixture.git("update-ref", "refs/remotes/origin/dev", "HEAD", in: root)
        #expect(await harness.model.currentBranchCommitsAhead(of: "main") == 1)
        #expect(PullRequestBranchDiff.noChangesMessage(head: "dev", base: "main").contains("没有新的提交"))
    }

    @Test("自动合并：Gitea 还在重新检查 PR（405 Please try again later）时等一会儿再发，检查完就安排上")
    func autoMergeWaitsWhileGiteaChecks() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        let pullRequest = try #require(harness.pullRequest)
        let path = "\(Harness.api)/pulls/6/merge"
        harness.stub.on(path, method: "POST", status: 405, json: #"{"message": "Please try again later", "url": ""}"#)
        harness.detail.mergeabilityRetryDelay = .milliseconds(300)

        let task = Task { await harness.detail.enableAutoMerge(pullRequest, method: .merge) }
        #expect(await UIProbe.waitUntil { harness.requests("POST", "/pulls/6/merge").count >= 1 })
        // Gitea 检查完了：同一个请求这回安排成功（201）。
        harness.stub.on(path, method: "POST", status: 201, json: "")
        await task.value
        #expect(harness.requests("POST", "/pulls/6/merge").count >= 2)
        #expect(harness.detail.actionError == nil)
        #expect(harness.detail.requirements?.autoMerge != nil)
        let body = try #require(harness.jsonBody(harness.requests("POST", "/pulls/6/merge").last))
        #expect(body["merge_when_checks_succeed"] as? Bool == true)
    }

    @Test("自动合并：Gitea 一直在检查，重试用完后说清是还在检查，不误报成仓库不允许")
    func autoMergeGivesUpWhileGiteaChecks() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        let pullRequest = try #require(harness.pullRequest)
        harness.stub.on("\(Harness.api)/pulls/6/merge", method: "POST", status: 405, json: #"{"message": "Please try again later"}"#)
        harness.detail.stillCheckingAttempts = 3
        await harness.detail.enableAutoMerge(pullRequest, method: .merge)
        #expect(harness.requests("POST", "/pulls/6/merge").count == 3)
        let message = try #require(harness.detail.actionError)
        #expect(message.contains("还在重新检查"))
        #expect(!message.contains("没有允许自动合并"))
        #expect(PullRequestDetailModel.isStillChecking(HostingError.http(status: 405, message: "Please try again later")))
        #expect(!PullRequestDetailModel.isStillChecking(HostingError.http(status: 405, message: "User not allowed to merge PR")))
    }

    @Test("贴图（Gitea）：先插占位、上传期间不能发送；传完占位换成图片 Markdown，图各占一行")
    func pastesImage() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        harness.stub.on("\(Harness.api)/issues/6/assets", method: "POST", status: 201, json: """
        {"id": 1, "name": "shot.png", "uuid": "u1", "browser_download_url": "https://git.example.com:3000/attachments/u1"}
        """)
        let thread = harness.detail.thread
        thread.draft = "看这里"
        let image = CommentImage(data: Data([1, 2, 3]), filename: "shot.png", contentType: "image/png")
        let caret = thread.insertImages([image], at: NSRange(location: 3, length: 0))
        #expect(thread.draft.hasPrefix("看这里\n![正在上传 shot.png…](uploading-"))
        #expect(caret == (thread.draft as NSString).length)
        #expect(thread.uploadingCount == 1)
        #expect(!thread.canPost, "图还没传完不能发")

        #expect(await UIProbe.waitUntil { thread.uploadingCount == 0 })
        #expect(thread.draft == "看这里\n![shot.png](https://git.example.com:3000/attachments/u1)")
        #expect(thread.uploadFailure == nil)
        #expect(thread.canPost)
        let upload = try #require(harness.requests("POST", "/issues/6/assets").first)
        #expect(upload.url.query()?.contains("name=shot.png") == true)
    }

    @Test("贴图失败：去掉占位、原文留着，原因写进 uploadFailure；GitHub 不让传时带上图给「到网页上贴」")
    func imageUploadFails() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        harness.stub.on("\(Harness.api)/issues/6/assets", method: "POST", status: 413, json: #"{"message": "too large"}"#)
        let thread = harness.detail.thread
        thread.draft = "前\n后"
        let image = CommentImage(data: Data([1]), filename: "big.png", contentType: "image/png")
        thread.insertImages([image], at: NSRange(location: 2, length: 0))
        #expect(await UIProbe.waitUntil { thread.uploadingCount == 0 })
        #expect(thread.draft == "前\n后")
        let failure = try #require(thread.uploadFailure)
        #expect(failure.message.contains("big.png"))
        #expect(failure.image == nil, "Gitea 的失败不给「到网页上贴」")

        let gitHub = HostingThread<HostingPullRequest>.uploadFailure(HostingError.notFound, image: image,
                                                                    webURL: URL(string: "https://github.com/o/r/pull/1"), platform: .github)
        #expect(gitHub.image == image)
        #expect(gitHub.webURL?.absoluteString == "https://github.com/o/r/pull/1")
        let enterprise = HostingThread<HostingPullRequest>.uploadFailure(CommentImageUploadError.unsupported, image: image,
                                                                        webURL: nil, platform: .githubEnterprise)
        #expect(enterprise.image == image)
    }

    @Test("关闭要确认；关闭后留在列表里、可以重新打开；重新打开不用确认")
    func closeAndReopen() async throws {
        let harness = try await Harness()
        defer { harness.stop() }
        await harness.select()
        let pullRequest = try #require(harness.pullRequest)

        harness.detail.requestClose(pullRequest)
        let confirmation = try #require(harness.repository.confirmation)
        #expect(confirmation.title == "关闭 #6？")
        #expect(harness.requests("PATCH", "/pulls/6").isEmpty)

        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", json: Harness.pullJSON(state: "closed"))
        harness.stub.on("\(Harness.api)/pulls/6", json: Harness.pullJSON(state: "closed"))
        harness.stub.on("\(Harness.api)/pulls", json: "[]")
        harness.repository.confirmation = nil
        confirmation.action()
        let model = harness.model
        #expect(await UIProbe.waitUntil { model.selectedPullRequest?.state == .closed && model.pullRequestDetail.action == nil })
        #expect(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last)?["state"] as? String == "closed")
        #expect(harness.model.operation == .succeeded("已关闭 #6"))
        #expect(await UIProbe.waitUntil { !model.isLoadingPullRequests })
        await harness.detail.waitForLoad()
        #expect(harness.model.pullRequests.isEmpty)
        #expect(harness.model.listedPullRequests.map(\.number) == [6], "关闭的 PR 选中着时不从 PR 页的列表里消失")
        let closed = try #require(harness.pullRequest)
        #expect(closed.state == .closed)
        #expect(harness.detail.mergeBlocker(for: closed) == .closed)

        // 重新打开：回到 open 列表。
        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", json: Harness.pullJSON())
        harness.stub.on("\(Harness.api)/pulls/6", json: Harness.pullJSON())
        harness.stub.on("\(Harness.api)/pulls", json: "[\(Harness.pullJSON())]")
        await harness.detail.setOpen(closed, isOpen: true)
        #expect(harness.repository.confirmation == nil)
        #expect(harness.pullRequest?.state == .open)
        #expect(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last)?["state"] as? String == "open")
        #expect(harness.model.operation == .succeeded("已重新打开 #6"))
        #expect(await UIProbe.waitUntil { !model.isLoadingPullRequests })
        #expect(harness.model.pullRequests.map(\.number) == [6])
        #expect(harness.model.finishedPullRequest == nil)

        // 关闭失败：原因露出来，状态不变。
        await harness.detail.waitForLoad()
        harness.stub.on("\(Harness.api)/pulls/6", method: "PATCH", status: 403, json: #"{"message":"user does not have write access"}"#)
        let open = try #require(harness.pullRequest)
        await harness.detail.setOpen(open, isOpen: false)
        #expect(harness.detail.actionError?.contains("user does not have write access") == true)
        #expect(harness.pullRequest?.state == .open)
    }
}
