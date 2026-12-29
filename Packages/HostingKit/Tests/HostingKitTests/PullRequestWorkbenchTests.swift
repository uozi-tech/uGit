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
}
