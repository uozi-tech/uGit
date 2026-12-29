import Foundation
import Synchronization
import Testing
@testable import HostingKit

/// 从 tolo 搬来的 PR 工作台。三个平台逐项对照（结果和发出的请求）在 tolo 的 `TestKernelPullRequestsMatchGo`，这里守住规则本身。
@Suite("PR 工作台")
struct PullRequestWorkbenchTests {
    private static let head = String(repeating: "a1", count: 20)

    private final class Table: PullRequestTransport, Sendable {
        let answers: [String: String]
        let calls = Mutex<[PullRequestCall]>([])
        init(_ answers: [String: String]) { self.answers = answers }

        func send(_ call: PullRequestCall) async throws -> PullRequestReply {
            calls.withLock { $0.append(call) }
            let path = call.url.replacingOccurrences(of: "https://h/api", with: "").split(separator: "?")[0]
            guard let answer = answers["\(call.method) \(path)"] else { return PullRequestReply(status: 404, body: Data()) }
            return PullRequestReply(status: 200, body: Data(answer.utf8))
        }

        var writes: [String] { calls.withLock { $0.filter { $0.method != "GET" }.map { "\($0.method) \($0.url) \(String(decoding: $0.body ?? Data(), as: UTF8.self))" } } }
    }

    private func workbench(_ host: PullRequestHost, _ table: Table) -> PullRequestWorkbench {
        PullRequestWorkbench(host: host, base: "https://h/api", repository: "/r", owner: "team", name: "repo", isAuthenticated: true, transport: table)
    }

    private func gitea(author: Int = 2, title: String = "t", state: String = "open", extra: [String: String] = [:]) -> Table {
        Table([
            "GET /user": #"{"id":1,"login":"me"}"#,
            "GET /r": #"{"id":9,"permissions":{"push":true},"allow_rebase":false}"#,
            "GET /r/pulls/7": #"{"number":7,"title":"\#(title)","state":"\#(state)","user":{"id":\#(author)},"head":{"sha":"\#(Self.head)"}}"#,
            "POST /r/pulls/7/merge": "", "POST /r/pulls/7/reviews": "{}",
        ].merging(extra) { $1 })
    }

    private func action(_ name: String, head: String = PullRequestWorkbenchTests.head, _ change: (inout PullRequestAction) -> Void = { _ in }) -> PullRequestAction {
        var action = PullRequestAction(
            target: PullRequestTarget(origin: "https://h/api", repository: "team/repo", repoId: 9, number: 7, headSha: head, actorId: 1, actor: "me"), action: name
        )
        change(&action)
        return action
    }

    @Test("能做什么：自己的 PR 不能批准，草稿不能合并，已关闭的什么都不能做")
    func capabilities() async throws {
        let normal = try await workbench(.gitea, gitea()).detail(number: 7, preferredMergeMethod: "rebase")
        #expect(normal.canReview && normal.canRequestChanges && normal.canMerge && normal.canClose)
        #expect(normal.mergeMethods == ["squash", "merge"])
        #expect(normal.mergeMethod == "squash", "首选的方式不可用时退到第一个")
        let own = try await workbench(.gitea, gitea(author: 1)).detail(number: 7, preferredMergeMethod: "")
        #expect(!own.canReview && !own.canRequestChanges && own.canMerge)
        let draft = try await workbench(.gitea, gitea(title: "WIP: t")).detail(number: 7, preferredMergeMethod: "")
        #expect(draft.draft && !draft.canMerge && draft.canClose)
        let closed = try await workbench(.gitea, gitea(state: "closed")).detail(number: 7, preferredMergeMethod: "")
        #expect(closed.state == "closed" && !closed.canReview && !closed.canMerge && !closed.canClose)
    }

    @Test("写之前核对目标：提交变了、方式不可用、平台没有的 PR 都不发写请求")
    func refusesStaleTargets() async throws {
        let table = gitea()
        let workbench = workbench(.gitea, table)
        for refused in [
            action("merge", head: String(repeating: "b", count: 40)), action("merge") { $0.mergeMethod = "rebase" },
            action("merge") { $0.expectedHeadSha = "x" }, action("submit_review"), action("nothing"), action("comment"),
        ] {
            await #expect(throws: PullRequestFailure.self) { try await workbench.perform(refused, preferredMergeMethod: "") }
        }
        #expect(table.writes.isEmpty)
        try await workbench.perform(action("merge"), preferredMergeMethod: "merge")
        #expect(table.writes == [#"POST https://h/api/r/pulls/7/merge {"Do":"merge","head_commit_id":"\#(Self.head)"}"#])
    }

    @Test("批量评审：旧侧与新侧的行号")
    func submitsReview() async throws {
        let table = gitea()
        try await workbench(.gitea, table).perform(action("submit_review") {
            $0.event = "approve"
            $0.comments = [.init(path: "a", side: "old", line: 3, body: "x"), .init(path: "b", line: 4, body: "y")]
        }, preferredMergeMethod: "")
        let body = try #require(table.calls.withLock { $0.last?.body })
        let sent = try JSON(data: body)
        #expect(sent["event"].string == "APPROVED")
        #expect(sent["comments"].array.map { [$0["old_position"].int, $0["new_position"].int] } == [[3, 0], [0, 4]])
    }

    @Test("Gitea 评审结论只看每个人最后一次表态")
    func giteaDecision() async throws {
        let table = gitea(extra: ["GET /r/pulls/7/reviews": #"[{"state":"REQUEST_CHANGES","user":{"login":"a"}},{"state":"APPROVED","user":{"login":"a"}},{"state":"REQUEST_CHANGES","dismissed":true,"user":{"login":"b"}}]"#])
        #expect(try await workbench(.gitea, table).giteaReviewDecision(7) == "approved")
    }

    @Test("文字规则：截断不劈开字，危险链接去掉，路径编码")
    func textRules() {
        let long = String(repeating: "长", count: 7000).eventBody
        #expect(long.hasSuffix("长…") && long.utf8.count <= 20_003)
        #expect("短".eventBody == "短")
        #expect("javascript:alert(1)".webLink.isEmpty && "/x".webLink.isEmpty && " https://h/a ".webLink == "https://h/a")
        #expect("a/b c#图".pathEscaped == "a%2Fb%20c%23%E5%9B%BE")
        #expect(CheckRules.summary([]) == "none")
    }

    // MARK: 检查

    private func gitHub(_ extra: [String: String]) -> Table {
        Table([
            "GET /user": #"{"id":1,"login":"me"}"#, "GET /r": #"{"id":9,"permissions":{"push":true}}"#,
            "GET /r/pulls/7": #"{"number":7,"title":"t","state":"open","mergeable":false,"user":{"id":2},"head":{"ref":"x","sha":"\#(Self.head)"},"base":{"ref":"main"}}"#,
        ].merging(extra) { $1 })
    }

    @Test("只知道是哪次运行时，取里面第一个失败的任务")
    func logOfARun() async throws {
        let table = gitHub([
            "GET /r/actions/runs/5/jobs": #"{"jobs":[{"id":1,"status":"completed","conclusion":"success"},{"id":2,"name":"unit","status":"completed","conclusion":"failure"}]}"#,
            "GET /r/actions/jobs/2/logs": "\u{1B}[31mbad\u{1B}[0m\r\n\n",
        ])
        let log = try await workbench(.github, table).checkLog(number: 7, PullRequestCheckRequest(detailsUrl: "https://github.com/a/b/actions/runs/5"))
        #expect(log.available && log.log == "bad" && log.lineCount == 1 && log.jobId == "2" && log.checkName == "unit")
        #expect(table.calls.withLock { $0.last?.cache } == .logTail)
        let missing = try await workbench(.github, gitHub([:])).checkLog(number: 7, PullRequestCheckRequest(jobId: "9"))
        #expect(!missing.available && !missing.reason.isEmpty)
    }

    @Test("日志只留最后 150 行")
    func logTail() {
        let tail = CheckLogText.tail((1...200).map { "line \($0)\n" }.joined())
        #expect(tail.lines == 150 && tail.truncated && tail.text.hasPrefix("line 51\n") && tail.text.hasSuffix("line 200"))
        #expect(CheckLogText.tail(" \n\n").text.isEmpty)
    }

    @Test("重跑：同一次运行只重跑一回；Gitea 不支持")
    func rerun() async throws {
        let table = gitHub([
            "GET /r/commits/\(Self.head)/check-runs": #"{"check_runs":[{"status":"completed","conclusion":"failure","details_url":"https://h/actions/runs/5/job/1"},{"status":"completed","conclusion":"timed_out","details_url":"https://h/actions/runs/5/job/2"},{"status":"completed","conclusion":"success","details_url":"https://h/actions/runs/6/job/3"}]}"#,
            "POST /r/actions/runs/5/rerun-failed-jobs": "",
        ])
        let result = try await workbench(.github, table).rerunFailedChecks(number: 7, runId: "")
        #expect(result.ok && result.runId == "5" && table.writes.count == 1)
        #expect(try await !workbench(.gitea, gitea()).rerunFailedChecks(number: 7, runId: "").supported)
    }

    @Test("能不能合并、转正和自动合并")
    func mergeability() async throws {
        let detail = try await workbench(.github, gitHub([:])).detail(number: 7, preferredMergeMethod: "")
        #expect(detail.mergeable == "conflicting" && detail.canAutoMerge && !detail.canMarkReady && detail.headBranch == "x" && detail.baseBranch == "main")
        let draft = try await workbench(.gitea, gitea(title: "WIP: t")).detail(number: 7, preferredMergeMethod: "")
        #expect(draft.canMarkReady && !draft.canAutoMerge && draft.mergeable == "unknown")
        let table = gitea(title: "WIP: t", extra: ["PATCH /r/pulls/7": "{}"])
        try await workbench(.gitea, table).perform(action("mark_ready"), preferredMergeMethod: "")
        #expect(table.writes == [#"PATCH https://h/api/r/pulls/7 {"title":"t"}"#])
        await #expect(throws: PullRequestFailure("Auto-merge unavailable")) {
            try await self.workbench(.gitea, self.gitea()).perform(self.action("enable_auto_merge"), preferredMergeMethod: "")
        }
    }
}
