import Foundation
import Testing
@testable import HostingKit

/// 合并条件（审查、必需检查、合并权限、自动合并）：GitHub 与 Gitea 对齐成同一份 `PullRequestMergeRequirements`。
@Suite("PR 合并条件")
struct PullRequestMergeRequirementsTests {
    private static let head = "3333333333333333333333333333333333333333"

    private static func pull(number: Int = 6, base: String = "main") -> HostingPullRequest {
        HostingPullRequest(
            number: number, title: "t", body: "", state: .open, isDraft: false, author: nil,
            head: HostingPullRequestRef(ref: "dev", sha: head),
            base: HostingPullRequestRef(ref: base, sha: "2222222222222222222222222222222222222222")
        )
    }

    // MARK: Gitea

    @Test("Gitea：要 1 个批准、还没有人批准 → reviewRequired；必需检查按 glob 匹配；读到 user_can_merge")
    func giteaReviewRequired() async throws {
        let server = StubServer()
        let repo = "/api/v1/repos/uApps/uGit"
        server.on("GET", "\(repo)/branches/release/1.x", body: """
        {"name": "release/1.x", "protected": true, "required_approvals": 1, "enable_status_check": true,
         "status_check_contexts": ["continuous-integration/*", "lint"], "user_can_merge": true, "user_can_push": false}
        """)
        server.on("GET", "\(repo)/pulls/6/reviews", body: """
        [{"id": 1, "state": "COMMENT", "official": true, "user": {"id": 2, "login": "alice"}},
         {"id": 2, "state": "APPROVED", "official": false, "user": {"id": 3, "login": "bob"}}]
        """)
        server.on("GET", "\(repo)/issues/6/timeline", body: "[]")
        server.on("GET", "\(repo)/commits/\(Self.head)/statuses", body: """
        [{"id": 1, "context": "continuous-integration/telemetry/push/api", "status": "success"}]
        """)
        let requirements = try await TestEndpoints.giteaClient(server)
            .pullRequestMergeRequirements(owner: "uApps", name: "uGit", pullRequest: Self.pull(base: "release/1.x"))

        #expect(requirements.reviewDecision == .reviewRequired)
        #expect(requirements.requiredApprovals == 1)
        // 非官方的批准不算。
        #expect(requirements.approvals.isEmpty)
        #expect(requirements.requiredChecks == [
            .init(name: "continuous-integration/telemetry/push/api", state: .success),
            .init(name: "lint", state: nil),
        ])
        #expect(requirements.requiredChecksState == .pending)
        #expect(requirements.viewerCanMerge == true)
        #expect(requirements.autoMerge == nil)
    }

    @Test("Gitea：每人只看最后一次表态；驳回的不算；批准够数 → approved；请求修改只列人")
    func giteaLatestOpinion() {
        func review(_ id: Int64, _ state: String, _ login: String, dismissed: Bool = false) -> GiteaDTO.Review {
            GiteaDTO.Review(id: id, user: .init(id: id, login: login), state: state, dismissed: dismissed, official: true)
        }
        let branch = GiteaDTO.Branch(protected: true, requiredApprovals: 2, enableStatusCheck: false, userCanMerge: true)
        let requirements = GiteaClient.mergeRequirements(
            branch: branch,
            reviews: [
                review(1, "REQUEST_CHANGES", "alice"),
                review(4, "APPROVED", "alice"),
                review(2, "APPROVED", "bob"),
                review(3, "APPROVED", "carol", dismissed: true),
                review(5, "REQUEST_CHANGES", "dave"),
            ],
            timeline: [],
            checks: nil
        )
        #expect(requirements.approvals.map(\.login) == ["alice", "bob"])
        #expect(requirements.reviewDecision == .approved)
        #expect(requirements.changesRequestedBy.map(\.login) == ["dave"])
        #expect(requirements.requiredChecks.isEmpty)
    }

    @Test("Gitea：分支没保护 → 没有审查要求和必需检查；时间线最后一条决定自动合并")
    func giteaUnprotectedAndAutoMerge() {
        let unprotected = GiteaDTO.Branch(protected: false, requiredApprovals: 3, enableStatusCheck: true, statusCheckContexts: ["x"])
        let scheduled = GiteaDTO.TimelineEvent(type: "pull_scheduled_merge", user: .init(id: 7, login: "jacky"), createdAt: "2026-11-25T08:00:00Z")
        let cancelled = GiteaDTO.TimelineEvent(type: "pull_cancel_scheduled_merge", user: .init(id: 7, login: "jacky"))
        let comment = GiteaDTO.TimelineEvent(type: "comment")

        let on = GiteaClient.mergeRequirements(branch: unprotected, reviews: [], timeline: [cancelled, scheduled, comment], checks: nil)
        #expect(on.reviewDecision == nil)
        #expect(on.requiredApprovals == nil)
        #expect(on.requiredChecks.isEmpty)
        #expect(on.autoMerge?.enabledBy?.login == "jacky")
        #expect(on.autoMerge?.enabledAt == .iso("2026-11-25T08:00:00Z"))

        let off = GiteaClient.mergeRequirements(branch: nil, reviews: [], timeline: [scheduled, cancelled], checks: nil)
        #expect(off.autoMerge == nil)
        #expect(off.viewerCanMerge == nil)
    }

    @Test("Gitea：分支接口 403 时当作不知道保护规则；401 照常抛")
    func giteaBranchUnreadable() async throws {
        let server = StubServer()
        let repo = "/api/v1/repos/uApps/uGit"
        server.on("GET", "\(repo)/branches/main", status: 403, body: #"{"message": "forbidden"}"#)
        server.on("GET", "\(repo)/pulls/6/reviews", body: "[]")
        server.on("GET", "\(repo)/issues/6/timeline", body: "[]")
        server.on("GET", "\(repo)/commits/\(Self.head)/statuses", body: "[]")
        server.on("GET", "\(repo)/actions/runs", body: #"{"workflow_runs": []}"#)
        let client = TestEndpoints.giteaClient(server)
        let requirements = try await client.pullRequestMergeRequirements(owner: "uApps", name: "uGit", pullRequest: Self.pull())
        #expect(requirements == PullRequestMergeRequirements())

        server.on("GET", "\(repo)/pulls/6/reviews", status: 401, body: #"{"message": "token expired"}"#)
        await #expect(throws: HostingError.self) {
            _ = try await client.pullRequestMergeRequirements(owner: "uApps", name: "uGit", pullRequest: Self.pull())
        }
    }

    @Test("Gitea 自动合并：merge 接口带 merge_when_checks_succeed，201 是已安排、200 是直接合并；取消走 DELETE")
    func giteaAutoMerge() async throws {
        let server = StubServer()
        let path = "/api/v1/repos/uApps/uGit/pulls/6/merge"
        server.on("POST", path, status: 201)
        let client = TestEndpoints.giteaClient(server)
        let request = MergePullRequestRequest(method: .squash, expectedHeadSHA: Self.head)
        #expect(try await client.enableAutoMerge(owner: "uApps", name: "uGit", number: 6, request) == .scheduled)
        let body = try #require(server.requests(to: path).first?.body)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["merge_when_checks_succeed"] as? Bool == true)
        #expect(json["Do"] as? String == "squash")
        #expect(json["head_commit_id"] as? String == Self.head)

        server.on("POST", path, status: 200)
        #expect(try await client.enableAutoMerge(owner: "uApps", name: "uGit", number: 6, request) == .merged)

        server.on("DELETE", path, status: 204)
        try await client.disableAutoMerge(owner: "uApps", name: "uGit", number: 6)
        #expect(server.requests(to: path).last?.method == "DELETE")
    }

    // MARK: GitHub

    @Test("GitHub：reviewDecision、最新表态、只取 isRequired 的检查、自动合并都对齐进来")
    func gitHubRequirements() async throws {
        let server = StubServer()
        server.on("POST", "/graphql", body: """
        {"data": {"repository": {"pullRequest": {
          "reviewDecision": "REVIEW_REQUIRED",
          "viewerCanEnableAutoMerge": true,
          "autoMergeRequest": {"enabledAt": "2026-11-25T08:00:00Z", "mergeMethod": "SQUASH", "enabledBy": {"login": "octocat", "avatarUrl": null}},
          "latestOpinionatedReviews": {"nodes": [
            {"state": "APPROVED", "author": {"login": "hubot"}},
            {"state": "CHANGES_REQUESTED", "author": {"login": "monalisa"}}
          ]},
          "commits": {"nodes": [{"commit": {"statusCheckRollup": {"contexts": {"nodes": [
            {"__typename": "CheckRun", "name": "build", "status": "COMPLETED", "conclusion": "SUCCESS", "isRequired": true},
            {"__typename": "CheckRun", "name": "lint", "status": "IN_PROGRESS", "conclusion": null, "isRequired": false},
            {"__typename": "StatusContext", "context": "ci/legacy", "state": "FAILURE", "isRequired": true}
          ]}}}}]}
        }}}}
        """)
        let requirements = try await TestEndpoints.gitHubClient(server)
            .pullRequestMergeRequirements(owner: "octocat", name: "Hello-World", pullRequest: Self.pull(number: 1347))

        #expect(requirements.reviewDecision == .reviewRequired)
        #expect(requirements.requiredApprovals == nil)
        #expect(requirements.approvals.map(\.login) == ["hubot"])
        #expect(requirements.changesRequestedBy.map(\.login) == ["monalisa"])
        #expect(requirements.requiredChecks == [.init(name: "build", state: .success), .init(name: "ci/legacy", state: .failure)])
        #expect(requirements.requiredChecksState == .failure)
        #expect(requirements.autoMerge == .init(method: .squash, enabledBy: HostingUser(id: 0, login: "octocat"), enabledAt: .iso("2026-11-25T08:00:00Z")))
        #expect(requirements.viewerCanEnableAutoMerge == true)
        let query = try #require(server.requests(to: "/graphql").first?.body).string
        #expect(query.contains("pullRequest(number: 1347)"))
        #expect(query.contains("isRequired(pullRequestNumber: 1347)"))
    }

    @Test("GitHub 自动合并：先查 node id 再发 enablePullRequestAutoMerge；变更的 errors 当作平台拒绝（422，带原话）")
    func gitHubAutoMerge() async throws {
        let server = StubServer()
        server.on("POST", "/graphql", body: #"{"data": {"repository": {"pullRequest": {"id": "PR_kwDO"}}}}"#)
        let client = TestEndpoints.gitHubClient(server)
        // 同一路由按顺序回两次不方便：node id 与变更都回同一个 JSON，变更只看有没有 errors。
        #expect(try await client.enableAutoMerge(owner: "octocat", name: "Hello-World", number: 1347,
                                                 MergePullRequestRequest(method: .rebase, expectedHeadSHA: Self.head)) == .scheduled)
        let mutation = try #require(server.requests(to: "/graphql").last?.body)
        let json = try #require(JSONSerialization.jsonObject(with: mutation) as? [String: Any])
        let variables = try #require(json["variables"] as? [String: String])
        #expect(variables == ["id": "PR_kwDO", "method": "REBASE", "oid": Self.head])
        #expect((json["query"] as? String)?.contains("enablePullRequestAutoMerge") == true)

        server.on("POST", "/graphql", body: """
        {"data": {"repository": {"pullRequest": {"id": "PR_kwDO"}}},
         "errors": [{"type": "UNPROCESSABLE", "message": "Auto merge is not allowed for this repository"}]}
        """)
        do {
            try await client.disableAutoMerge(owner: "octocat", name: "Hello-World", number: 1347)
            Issue.record("应当抛错")
        } catch HostingError.http(let status, let message) {
            #expect(status == 422)
            #expect(message == "Auto merge is not allowed for this repository")
        }
    }
}

private extension Data {
    var string: String { String(decoding: self, as: UTF8.self) }
}
