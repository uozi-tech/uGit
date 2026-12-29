import AppKit
import Foundation
import Testing
import UControlKit
@testable import uGit

/// 命令行 `cleanup-apply` 的审阅面板点了「清理」之后：留在原处显示进度，做完换成结果汇总，点「完成」才关；
/// 面板开着时自动更新不重启（否则命令行那头只收到空响应）。端到端（真 handler + 真仓库）在 `ControlCleanupApplyTests`。
@Suite("清理审阅面板：执行进度与结果")
@MainActor
struct CleanupReviewPanelTests {
    private func item(_ id: String, kind: String = "branch") -> CleanupCenter.Item {
        CleanupCenter.Item(repositoryPath: "/r", repositoryTitle: "r", item: ControlCleanupItem(
            id: id, kind: kind, name: id, path: nil, branch: nil, verdict: "safe", reasons: ["merged_ancestor"],
            uniqueCommitCount: nil, changes: nil, token: "t"))
    }

    private func result(_ id: String, kind: String = "branch", status: String, message: String? = nil, archive: String? = nil,
                        logEntry: String? = nil) -> ControlCleanupResult {
        ControlCleanupResult(repository: "/r", id: id, kind: kind, name: id, status: status, message: message, archive: archive,
                             logEntry: logEntry)
    }

    @Test("点「清理」后面板留着：执行中计进度，结束换成汇总，「完成」才关；ESC 前的拒绝路径照旧关面板")
    func phases() async throws {
        let center = CleanupCenter()
        let items = [item("branch:refs/heads/a"), item("branch:refs/heads/b"), item("worktree:/w", kind: "worktree")]
        let request = CleanupCenter.Request(id: UUID(), items: items, createdAt: Date())
        let task = Task { await center.submit(request, timeout: .seconds(30)) }
        #expect(await UIProbe.waitUntil(timeout: .seconds(5)) { !center.pending.isEmpty })
        #expect(center.holdsRelaunch)

        center.approve(request.id, selected: Set(items.prefix(2).map(\.id)))
        #expect(await task.value == .approved(Set(items.prefix(2).map(\.id))))
        #expect(center.pending.isEmpty)
        #expect(center.sessions.first?.phase == .applying)
        #expect(center.sessions.first?.approved == Set(items.prefix(2).map(\.id)), "勾选记在模型上：面板重建后仍知道哪些没勾选")
        #expect(center.applyProgress[request.id]?.total == 2)
        #expect(center.holdsRelaunch, "执行中也不能被更新重启打断")

        let cancellation = CleanupExecutor.Cancellation()
        center.beginApplying(request.id, total: 2, cancellation: cancellation)
        let target = CleanupScanService.Target(path: "/r", title: "r")
        center.record(request.id, repository: target, event: .verifying)
        #expect(center.applyProgress[request.id]?.running == ["r"])
        center.record(request.id, repository: target, event: .started(ids: ["branch:refs/heads/a"], step: .branch))
        #expect(center.applyProgress[request.id]?.step == .deleting(.branch, count: 1, name: "branch:refs/heads/a", repository: "r"))
        let deleted = CleanupExecutor.Result(id: "branch:refs/heads/a", kind: "branch", name: "a", status: .deleted)
        center.record(request.id, repository: target, event: .finished(deleted))
        center.record(request.id, repository: target, event: .finished(deleted))   // 同一项只计一次
        #expect(center.applyProgress[request.id]?.completed == 1)
        #expect(center.applyOutcomes[request.id]?[items[0].id] == .deleted)

        center.cancelApplying(request.id)
        #expect(cancellation.isCancelled)
        #expect(center.applyProgress[request.id]?.isCancelling == true)

        center.dismiss(request.id)
        #expect(center.sessions.count == 1, "执行中点「完成」/ ESC 不关面板")

        center.complete(request.id, results: [
            result("branch:refs/heads/a", status: "deleted", logEntry: "e1"),
            result("branch:refs/heads/b", status: "cancelled"),
            result("worktree:/w", kind: "worktree", status: "skipped"),
        ])
        guard case .finished(let summary) = center.sessions.first?.phase else {
            Issue.record("应换成结果汇总")
            return
        }
        #expect(summary.deleted == 1)
        #expect(summary.notStarted == 1)
        #expect(summary.skipped == 1)
        #expect(center.applyProgress[request.id] == nil)
        #expect(!center.holdsRelaunch)
        center.dismiss(request.id)
        #expect(center.sessions.isEmpty)
    }

    @Test("下一次审阅顶替还没关的结果页")
    func newRequestReplacesFinished() async throws {
        let center = CleanupCenter()
        let first = CleanupCenter.Request(id: UUID(), items: [item("branch:refs/heads/a")], createdAt: Date())
        let task = Task { await center.submit(first, timeout: .seconds(30)) }
        #expect(await UIProbe.waitUntil(timeout: .seconds(5)) { !center.pending.isEmpty })
        center.approve(first.id, selected: [first.items[0].id])
        _ = await task.value
        center.complete(first.id, results: [result("branch:refs/heads/a", status: "deleted")])

        let second = CleanupCenter.Request(id: UUID(), items: [item("branch:refs/heads/b")], createdAt: Date())
        let next = Task { await center.submit(second, timeout: .seconds(30)) }
        #expect(await UIProbe.waitUntil(timeout: .seconds(5)) { !center.pending.isEmpty })
        #expect(center.sessions.map(\.id) == [second.id])
        center.reject(second.id)
        #expect(await next.value == .rejected)
        #expect(center.sessions.isEmpty)
    }

    @Test("汇总：按状态计数、归档、清理记录；文案与命令行的 message 同一个说法")
    func summaryText() {
        let summary = CleanupCenter.Summary(results: [
            result("branch:refs/heads/a", status: "deleted", logEntry: "e1"),
            result("branch:refs/remotes/origin/a", kind: "remote_branch", status: "deleted", logEntry: "e2"),
            result("worktree:/w", kind: "worktree", status: "deleted", archive: "/archive/w"),
            result("branch:refs/heads/b", status: "stale", message: "扫描之后它又有变化"),
            result("branch:refs/heads/c", status: "failed", message: "boom"),
            result("branch:refs/heads/d", status: "skipped"),
        ])
        #expect(summary.deleted == 3)
        #expect(summary.branches == 2)
        #expect(summary.worktrees == 1)
        #expect(summary.archives == ["/archive/w"])
        #expect(summary.logEntries == ["e1", "e2"])
        #expect(summary.problemCount == 2)
        #expect(summary.outcomes[CleanupCenter.Item.key(repository: "/r", item: "branch:refs/heads/b")] == .notDeleted("扫描之后它又有变化"))
        #expect(CleanupReviewText.headline(summary) == "已清理 3 项（分支 2、工作树 1）")
        #expect(CleanupReviewText.counts(summary) == "1 项扫描后有变化，已跳过 · 1 项失败 · 1 项没有勾选")
        let hints = CleanupReviewText.restoreHints(summary)
        #expect(hints.count == 2)
        #expect(hints[0].contains("ugitctl cleanup undo"))

        let clean = CleanupCenter.Summary(results: [result("branch:refs/heads/a", status: "deleted")])
        #expect(CleanupReviewText.counts(clean) == nil)
        let cancelled = CleanupCenter.Summary(results: [result("branch:refs/heads/a", status: "cancelled")])
        #expect(CleanupReviewText.headline(cancelled) == "已取消，没有删除任何内容")
        let nothing = CleanupCenter.Summary(results: [result("branch:refs/heads/a", status: "stale")])
        #expect(CleanupReviewText.headline(nothing) == "没有删除任何内容")
    }

    @Test("自动更新重启：清理审阅还开着时推迟，用户取消后才放行")
    func updateWaitsForReview() async throws {
        let guardian = QuitGuard()
        guardian.idlePollInterval = .milliseconds(20)
        guardian.reply = { _ in }
        guardian.activate = {}
        let center = CleanupCenter()
        center.quitGuard = guardian
        #expect(guardian.postponeWhileBusy {} == false)

        let request = CleanupCenter.Request(id: UUID(), items: [item("branch:refs/heads/a")], createdAt: Date())
        let task = Task { await center.submit(request, timeout: .seconds(30)) }
        #expect(await UIProbe.waitUntil(timeout: .seconds(5)) { !center.pending.isEmpty })
        var resumed = 0
        #expect(guardian.postponeWhileBusy { resumed += 1 })
        try await Task.sleep(for: .milliseconds(150))
        #expect(resumed == 0, "面板还在等用户，不能重启")
        #expect(guardian.shouldTerminate() == .terminateNow, "只拦自动更新，不拦用户自己 ⌘Q")
        center.reject(request.id)
        _ = await task.value
        #expect(await UIProbe.waitUntil(timeout: .seconds(5)) { resumed == 1 })
    }
}
