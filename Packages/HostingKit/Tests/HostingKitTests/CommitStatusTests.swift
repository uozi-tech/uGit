import Synchronization
import Foundation
import Testing
@testable import HostingKit

@Suite("CI 状态映射与合并")
struct CommitStatusTests {
    @Test("commit status 映射", arguments: [
        ("success", CommitCheckState.success),
        ("pending", .pending),
        ("failure", .failure),
        ("error", .failure),
        ("warning", .failure),
        ("SUCCESS", .success),
        ("something-new", .failure),
    ])
    func statusState(raw: String, expected: CommitCheckState) {
        #expect(CommitStatusMapping.statusState(raw) == expected)
    }

    @Test("check run 映射", arguments: [
        ("queued", nil, CommitCheckState.pending),
        ("in_progress", nil, .pending),
        ("waiting", nil, .pending),
        ("completed", nil, .pending),
        ("completed", "success", .success),
        ("completed", "neutral", .success),
        ("completed", "skipped", .success),
        ("completed", "failure", .failure),
        ("completed", "action_required", .failure),
        ("completed", "timed_out", .failure),
        ("completed", "cancelled", .failure),
        ("completed", "stale", .failure),
        ("completed", "startup_failure", .failure),
        ("completed", "brand_new", .pending),
    ] as [(String, String?, CommitCheckState)])
    func checkRunState(status: String, conclusion: String?, expected: CommitCheckState) {
        #expect(CommitStatusMapping.checkRunState(status: status, conclusion: conclusion) == expected)
    }

    private func check(_ state: CommitCheckState) -> CommitCheck {
        CommitCheck(source: .status, name: state.rawValue, state: state, rawState: state.rawValue)
    }

    @Test("合并优先级 failure > pending > success；空列表为 nil")
    func combining() {
        #expect(CommitStatusSummary.combining([]) == nil)
        #expect(CommitStatusSummary.combining([check(.success)])?.state == .success)
        #expect(CommitStatusSummary.combining([check(.success), check(.pending)])?.state == .pending)
        #expect(CommitStatusSummary.combining([check(.pending), check(.failure), check(.success)])?.state == .failure)
        #expect(CommitStatusSummary.combining([check(.success), check(.success)])?.state == .success)
    }

    @Test("计数")
    func counts() throws {
        let summary = try #require(CommitStatusSummary.combining([check(.success), check(.failure), check(.failure)]))
        #expect(summary.counts == [.success: 1, .failure: 2])
    }

    private func run(_ id: Int64, _ name: String, suite: Int64, prs: Int = 0) -> GitHubDTO.CheckRun {
        GitHubDTO.CheckRun(
            id: id, name: name, status: "completed", conclusion: "success",
            checkSuite: .init(id: suite),
            pullRequests: Array(repeating: .init(number: 1), count: prs)
        )
    }

    @Test("GitHub check run 去重：同名取 suite 最新，push 与 PR 触发分开")
    func latestCheckRuns() {
        let runs = [
            run(1, "build", suite: 5),
            run(2, "build", suite: 9),
            run(3, "build", suite: 7),
            run(4, "build", suite: 1, prs: 1),
            run(5, "test", suite: 9),
            run(6, "test", suite: 9),
        ]
        #expect(GitHubClient.latestCheckRuns(runs).map(\.id) == [2, 4, 6])
    }

    @Test("Gitea 去重：时间不可比较时比 id")
    func giteaDedupeById() {
        let statuses = [
            GiteaDTO.CommitStatus(id: 3, context: "ci", status: "failure"),
            GiteaDTO.CommitStatus(id: 9, context: "ci", status: "success"),
            GiteaDTO.CommitStatus(id: 4, context: "ci", status: "pending"),
        ]
        #expect(GiteaClient.latestStatusesByContext(statuses).map(\.id) == [9])
    }
}

@Suite("CI 批量查询：逐个并发的默认实现")
struct CommitStatusFanOutTests {
    @Test("去重、并发不超过上限、全部回来一起返回，各 sha 的错误互不影响")
    func fanOut() async throws {
        let running = Mutex((now: 0, max: 0, calls: [String]()))
        let results = await CommitStatusBatch.fanOut(["a", "b", "a", "bad", "c", "d"], limit: 2) { ref in
            running.withLock { $0.now += 1; $0.max = max($0.max, $0.now); $0.calls.append(ref) }
            try? await Task.sleep(for: .milliseconds(10))
            running.withLock { $0.now -= 1 }
            if ref == "bad" { throw HostingError.notFound }
            return CommitStatusSummary.combining([CommitCheck(source: .status, name: "ci", state: .success, rawState: "success")])
        }
        let state = running.withLock { $0 }
        #expect(state.calls.sorted() == ["a", "b", "bad", "c", "d"])
        #expect(state.max <= 2)
        #expect(Set(results.keys) == ["a", "b", "bad", "c", "d"])
        #expect(try results["a"]?.get()?.state == .success)
        #expect(throws: HostingError.notFound) { try results["bad"]?.get() }
    }

    @Test("GraphQL 的 EXPECTED（要求但还没上报）算进行中")
    func expectedIsPending() {
        #expect(CommitStatusMapping.statusState("EXPECTED".lowercased()) == .pending)
    }
}
