import AppKit
import Foundation
import GitKit
import Synchronization
import Testing
@testable import uGit

/// 执行清理的进度、取消与批量（docs/branch-cleanup.md §3.1）：事件逐项、按顺序；失败逐项报；批量与逐个删的结果一样；
/// 取消停在安全点（正在推送的那一批做完，没开始的不动）；窗口里合并上屏、取消后的总结。
@Suite("清理：执行进度与取消", .serialized)
@MainActor
struct CleanupApplyProgressTests {
    /// 线程安全的事件记录（进度回调不在主线程上也能记）。
    nonisolated final class Recorder: Sendable {
        private let events = Mutex<[(job: Int, event: CleanupExecutor.Event)]>([])

        func record(_ job: Int, _ event: CleanupExecutor.Event) { events.withLock { $0.append((job, event)) } }

        func events(job: Int) -> [CleanupExecutor.Event] { events.withLock { $0.filter { $0.job == job }.map(\.event) } }

        var all: [CleanupExecutor.Event] { events.withLock { $0.map(\.event) } }
    }

    private struct Shape {
        var local = 0
        var remote = 0
        var worktrees = 0
        /// update 钩子拒掉这个远端分支（逐项拒绝）。
        var rejectedRemote: String?
        /// 每次推送在远端先等这么久（模拟慢网络，让推送停在半路）。
        var pushDelay: Double?
    }

    /// 一个仓库：`local` 个已合并的本地分支（`local/topic-NNN`）、`remote` 个已合并的远端分支（`remote/topic-NNN`，
    /// 远端是本地裸仓库）、`worktrees` 个干净的工作树（分支 `wt/N`，带 node_modules 忽略目录）。
    private func makeRepository(_ fixture: UIFixture, _ name: String, _ shape: Shape) async throws -> (repo: URL, origin: URL) {
        let repo = try await fixture.makeRepository(name)
        try await fixture.commit(["README.md": "\(name)\n", ".gitignore": "node_modules/\n"], message: "init", in: repo)
        let origin = fixture.scratch.appendingPathComponent("\(name)-origin.git", isDirectory: true)
        try await fixture.git("init", "--quiet", "--bare", "--initial-branch=main", origin.path, in: repo)
        try await fixture.git("remote", "add", "origin", origin.path, in: repo)
        let refspecs = ["main:refs/heads/main"] + (0..<shape.remote).map { String(format: "main:refs/heads/remote/topic-%03d", $0) }
        _ = try await fixture.environment.runner.run(["push", "--quiet", "origin"] + refspecs, in: repo)
        try await fixture.git("fetch", "--quiet", "origin", in: repo)
        try await fixture.git("remote", "set-head", "origin", "main", in: repo)
        let head = try await fixture.git("rev-parse", "HEAD", in: repo)
        let stdin = (0..<shape.local).map { String(format: "create refs/heads/local/topic-%03d \(head)\n", $0) }.joined()
        if !stdin.isEmpty {
            _ = try await fixture.environment.runner.run(["update-ref", "--stdin"], in: repo, options: GitRunOptions(standardInput: Data(stdin.utf8)))
        }
        for index in 0..<shape.worktrees {
            let path = fixture.scratch.appendingPathComponent("\(name)-wt-\(index)", isDirectory: true)
            try await fixture.git("worktree", "add", "--quiet", "-b", "wt/\(index)", path.path, "main", in: repo)
            let modules = path.appendingPathComponent("node_modules/pkg", isDirectory: true)
            try FileManager.default.createDirectory(at: modules, withIntermediateDirectories: true)
            try Data("x\n".utf8).write(to: modules.appendingPathComponent("index.js"))
        }
        if let rejected = shape.rejectedRemote {
            let hook = origin.appendingPathComponent("hooks/update")
            try "#!/bin/sh\n[ \"$1\" = \"refs/heads/\(rejected)\" ] && { echo \"\(rejected) is protected\" >&2; exit 1; }\nexit 0\n"
                .write(to: hook, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        }
        if let delay = shape.pushDelay {
            try await fixture.git("config", "remote.origin.receivepack", "sleep \(delay); git-receive-pack", in: repo)
        }
        return (repo, origin)
    }

    /// 扫一遍，取可清理的项（同窗口的默认勾选）。
    private func jobs(_ fixture: UIFixture, _ repositories: [URL]) async -> [CleanupExecutor.Job] {
        var jobs: [CleanupExecutor.Job] = []
        for repo in repositories {
            let target = CleanupScanService.Target(path: repo.path, title: repo.lastPathComponent)
            let report = await CleanupScanService.scan(target, options: CleanupScanService.Options(includeRemoteBranches: true),
                                                       client: fixture.environment.client, fetch: CleanupScanService.noFetch)
            let snapshot = ControlCleanup.snapshot(report)
            let safe = snapshot.items.filter { $0.verdict == "safe" }
            jobs.append(CleanupExecutor.Job(selections: safe.map { .init(id: $0.id, token: $0.token) }, target: target, base: snapshot.base))
        }
        return jobs
    }

    private func store(_ fixture: UIFixture) -> CleanupStore {
        CleanupStore(directory: fixture.scratch.appendingPathComponent("cleanup-store", isDirectory: true),
                     trashDirectory: fixture.scratch.appendingPathComponent("Trash", isDirectory: true))
    }

    private func applyAll(_ fixture: UIFixture, _ jobs: [CleanupExecutor.Job], store: CleanupStore, tuning: CleanupExecutor.Tuning = .standard,
                          cancellation: CleanupExecutor.Cancellation? = nil, recorder: Recorder) async -> [[CleanupExecutor.Result]] {
        await CleanupExecutor.applyAll(
            jobs, inUsePaths: [], client: fixture.environment.client, store: store, network: .direct,
            baseChoices: CleanupBaseChoices(defaults: UserDefaults(suiteName: "uGitTests.\(UUID().uuidString)")!),
            tuning: tuning, cancellation: cancellation,
            progress: { job, event in recorder.record(job, event) },
            run: { _, _, work in await work() }
        )
    }

    private func refs(_ fixture: UIFixture, _ repository: URL, _ prefix: String) async throws -> [String] {
        try await fixture.git("for-each-ref", "--format=%(refname)", prefix, in: repository).split(separator: "\n").map(String.init)
    }

    private func waitUntil(timeout: Duration = .seconds(20), _ condition: @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while !condition(), clock.now < deadline { try? await Task.sleep(for: .milliseconds(10)) }
    }

    // MARK: - 执行器

    @Test("进度：每项 finished 一次；复核 → 工作树 → prune → 本地分支 → 远端分支；复核时变了的先报；远端拒的那一项逐项报失败；两个仓库各报各的")
    func eventsAreCompleteAndOrdered() async throws {
        let fixture = try UIFixture()
        let a = try await makeRepository(fixture, "alpha", Shape(local: 5, remote: 4, worktrees: 1, rejectedRemote: "remote/topic-001"))
        let b = try await makeRepository(fixture, "beta", Shape(local: 3))
        var jobs = await jobs(fixture, [a.repo, b.repo])
        // alpha 里有一项的指纹对不上（扫描之后又变了）。
        let staleID = "branch:refs/heads/local/topic-004"
        let staleIndex = try #require(jobs[0].selections.firstIndex { $0.id == staleID })
        jobs[0].selections[staleIndex].token = "changed-since-scan"
        #expect(jobs[0].selections.count == 5 + 4 + 2)  // 本地 5 + 远端 4 + 工作树与它的分支
        #expect(jobs[1].selections.count == 3)

        let recorder = Recorder()
        let results = await applyAll(fixture, jobs, store: store(fixture), recorder: recorder)

        for (index, job) in jobs.enumerated() {
            let events = recorder.events(job: index)
            #expect(events.first == .verifying)
            let finished = events.compactMap { event -> CleanupExecutor.Result? in
                if case .finished(let result) = event { return result }
                return nil
            }
            #expect(finished.count == job.selections.count, "每项恰好报一次")
            #expect(Set(finished.map(\.id)) == Set(job.selections.map(\.id)))
            #expect(Set(results[index].map(\.id)) == Set(job.selections.map(\.id)))
            // 每个执行了的项，先 started 后 finished。
            var started: Set<String> = []
            for event in events {
                switch event {
                case .started(let ids, _): started.formUnion(ids)
                case .finished(let result) where result.status != .stale:
                    #expect(started.contains(result.id), "\(result.id) 没报开始就报了结果")
                default: break
                }
            }
        }

        let alpha = recorder.events(job: 0)
        // 复核时变了的项在任何删除开始之前就报了。
        let staleAt = try #require(alpha.firstIndex { if case .finished(let r) = $0 { return r.id == staleID && r.status == .stale }; return false })
        let firstStart = try #require(alpha.firstIndex { if case .started = $0 { return true }; return false })
        #expect(staleAt < firstStart)
        // 步骤顺序：工作树 → prune → 本地分支 → 远端分支。
        func rank(_ event: CleanupExecutor.Event) -> Int? {
            switch event {
            case .started(_, .worktree): 0
            case .pruning: 1
            case .started(_, .directory): 2
            case .started(_, .branch): 3
            case .started(_, .remoteBranch): 4
            default: nil
            }
        }
        let ranks = alpha.compactMap(rank)
        #expect(ranks == ranks.sorted(), "\(ranks)")
        #expect(ranks.contains(1), "删了工作树之后要 prune")
        // 本地分支一批（含工作树的分支 wt/0），远端分支一批 + 被拒那一项逐个重试。
        let branchStarts = alpha.compactMap { event -> [String]? in if case .started(let ids, .branch) = event { return ids }; return nil }
        #expect(branchStarts.map(\.count) == [5])
        let remoteStarts = alpha.compactMap { event -> [String]? in
            if case .started(let ids, .remoteBranch(remote: "origin")) = event { return ids }
            return nil
        }
        #expect(remoteStarts.map(\.count) == [4, 1])
        #expect(remoteStarts.last == ["branch:refs/remotes/origin/remote/topic-001"])

        let byID = Dictionary(uniqueKeysWithValues: results[0].map { ($0.id, $0) })
        #expect(byID["branch:refs/remotes/origin/remote/topic-001"]?.status == .failed)
        #expect(byID["branch:refs/remotes/origin/remote/topic-001"]?.message?.contains("protected") == true,
                "\(byID["branch:refs/remotes/origin/remote/topic-001"]?.message ?? "-")")
        #expect(byID[staleID]?.status == .stale)
        #expect(results[0].filter { $0.status == .deleted }.count == 5 + 4 + 2 - 2)
        #expect(results[1].allSatisfy { $0.status == .deleted })
        #expect(try await refs(fixture, a.origin, "refs/heads") == ["refs/heads/main", "refs/heads/remote/topic-001"])
        #expect(try await refs(fixture, a.repo, "refs/heads") == ["refs/heads/local/topic-004", "refs/heads/main"])
    }

    @Test("批量与逐个删删掉的引用一样，逐项结果一样（含远端拒掉的那一项）")
    func batchedMatchesSerial() async throws {
        var outcomes: [[String: CleanupExecutor.Status]] = []
        var remaining: [[String]] = []
        for tuning in [CleanupExecutor.Tuning.serial, .standard] {
            let fixture = try UIFixture()
            let a = try await makeRepository(fixture, "alpha", Shape(local: 30, remote: 25, worktrees: 2, rejectedRemote: "remote/topic-007"))
            let b = try await makeRepository(fixture, "beta", Shape(local: 7, remote: 3))
            let jobs = await jobs(fixture, [a.repo, b.repo])
            let perJob = await applyAll(fixture, jobs, store: store(fixture), tuning: tuning, recorder: Recorder())
            var statuses: [String: CleanupExecutor.Status] = [:]
            for (index, results) in perJob.enumerated() {
                // 工作树的 id 带临时目录的路径：换成占位，两份夹具才能逐项比。
                for result in results {
                    statuses["\(index):\(result.id.replacingOccurrences(of: fixture.scratch.path, with: "<scratch>"))"] = result.status
                }
            }
            outcomes.append(statuses)
            var left: [String] = []
            for (repo, origin) in [a, b] {
                left += try await refs(fixture, repo, "refs/heads").map { "\(repo.lastPathComponent):\($0)" }
                left += try await refs(fixture, origin, "refs/heads").map { "\(repo.lastPathComponent)-origin:\($0)" }
            }
            remaining.append(left)
        }
        let expected = 30 + 25 + 4 + 7 + 3  // alpha 本地 30、远端 25、两个工作树与它们的分支；beta 本地 7、远端 3
        #expect(outcomes[0].count == expected)
        #expect(outcomes[0] == outcomes[1])
        #expect(remaining[0] == remaining[1])
        #expect(outcomes[1]["0:branch:refs/remotes/origin/remote/topic-007"] == .failed)
    }

    @Test("取消：正在推送的那一批做完，没开始的不动、记 cancelled；删掉的有清理记录")
    func cancelStopsBetweenBatches() async throws {
        let fixture = try UIFixture()
        let a = try await makeRepository(fixture, "alpha", Shape(local: 3, remote: 6, pushDelay: 1))
        let jobs = await jobs(fixture, [a.repo])
        let cancellation = CleanupExecutor.Cancellation()
        let recorder = Recorder()
        let store = store(fixture)
        var tuning = CleanupExecutor.Tuning.standard
        tuning.remoteBranchBatch = 2
        let results = await CleanupExecutor.applyAll(
            jobs, inUsePaths: [], client: fixture.environment.client, store: store, network: .direct,
            baseChoices: CleanupBaseChoices(defaults: UserDefaults(suiteName: "uGitTests.\(UUID().uuidString)")!),
            tuning: tuning, cancellation: cancellation,
            progress: { job, event in
                recorder.record(job, event)
                // 第一批远端推送一开始就取消：它还在推（远端先等 1 秒）。
                if case .started(_, .remoteBranch) = event { cancellation.cancel() }
            },
            run: { _, _, work in await work() }
        )[0]
        let statuses = Dictionary(grouping: results, by: \.status).mapValues(\.count)
        #expect(statuses[.deleted] == 3 + 2, "\(statuses)")
        #expect(statuses[.cancelled] == 4, "\(statuses)")
        #expect(results.count == jobs[0].selections.count)
        // 正在推的那一批真的推完了，后面的没推。
        #expect(try await refs(fixture, a.origin, "refs/heads").count == 1 + 4)
        let remoteStarts = recorder.all.filter { if case .started(_, .remoteBranch) = $0 { return true }; return false }
        #expect(remoteStarts.count == 1, "取消之后不再开始新的推送")
        // 删掉的都有记录（撤销用）。
        #expect(store.entries().count == 5)
        #expect(results.filter { $0.status == .cancelled }.allSatisfy { $0.message == CleanupExecutor.cancelledMessage })
    }

    @Test("所在的 Task 被取消（⌘Q、命令行客户端断开）：同取消，正在跑的推送不被中途杀掉")
    func taskCancellationIsSafe() async throws {
        let fixture = try UIFixture()
        let a = try await makeRepository(fixture, "alpha", Shape(remote: 6, pushDelay: 1))
        let jobs = await jobs(fixture, [a.repo])
        let recorder = Recorder()
        var tuning = CleanupExecutor.Tuning.standard
        tuning.remoteBranchBatch = 3
        let client = fixture.environment.client
        let store = store(fixture)
        let task = Task { @MainActor in
            await CleanupExecutor.applyAll(
                jobs, inUsePaths: [], client: client, store: store, network: .direct,
                baseChoices: CleanupBaseChoices(defaults: UserDefaults(suiteName: "uGitTests.\(UUID().uuidString)")!),
                tuning: tuning, progress: { job, event in recorder.record(job, event) }, run: { _, _, work in await work() }
            )
        }
        await waitUntil { recorder.all.contains { if case .started(_, .remoteBranch) = $0 { return true }; return false } }
        try await Task.sleep(for: .milliseconds(200))  // 推送进行中
        task.cancel()
        let results = await task.value[0]
        let statuses = Dictionary(grouping: results, by: \.status).mapValues(\.count)
        #expect(statuses[.deleted] == 3, "\(statuses)")
        #expect(statuses[.cancelled] == 3, "\(statuses)")
        #expect(try await refs(fixture, a.origin, "refs/heads").count == 1 + 3)
        #expect(store.entries().count == 3)
    }

    // MARK: - 窗口

    private func makeModel(_ fixture: UIFixture, _ repositories: [URL]) async -> CleanupModel {
        _ = await fixture.library.add(repositories)
        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil,
                                 store: store(fixture), center: CleanupCenter(),
                                 baseChoices: CleanupBaseChoices(defaults: UserDefaults(suiteName: "uGitTests.\(UUID().uuidString)")!))
        return model
    }

    @Test("窗口：进度合并上屏（几十项不刷几十次），中途看得到几项 / 共几项与正在做的一步，删掉的行就地标出")
    func modelCoalescesProgress() async throws {
        let fixture = try UIFixture()
        let a = try await makeRepository(fixture, "alpha", Shape(local: 40))
        let model = await makeModel(fixture, [a.repo])
        model.present(scope: .all)
        await waitUntil { model.hasScanned && !model.isScanning }
        #expect(model.selectionSummary.count == 40)
        // 逐个删（事件最多的写法），量合并的效果。
        model.executionTuning = .serial
        model.apply()
        var sawPartial = false
        var sawStep = false
        var sawOutcomes = false
        while model.isApplying {
            if let progress = model.applyProgress {
                #expect(progress.total == 40)
                if progress.completed > 0 && progress.completed < progress.total { sawPartial = true }
                if case .deleting(.branch, count: 1, name: let name?, repository: "alpha")? = progress.step, name.hasPrefix("local/topic-") { sawStep = true }
                if progress.completed > 0, model.applyOutcomes.values.contains(.deleted) { sawOutcomes = true }
            }
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(sawPartial)
        #expect(sawStep)
        #expect(sawOutcomes)
        #expect(model.applyProgress == nil)
        // 40 项 → 80 多个事件；按 100ms 合并后只刷了几次。
        #expect(model.progressFlushes > 0)
        #expect(model.progressFlushes < 40, "合并上屏失效：刷了 \(model.progressFlushes) 次")
        let run = try #require(model.lastRun)
        #expect(run.deleted == 40)
        #expect(!run.cancelled)
        #expect(model.applyOutcomes.count == 40)
        #expect(model.applyOutcomes.values.allSatisfy { $0 == .deleted })
    }

    @Test("窗口：取消后按钮进入「正在停止」且不能再点；结果写「已取消：清理了 N / M 项」，没开始的保持勾选，删掉的分支能撤销")
    func modelCancel() async throws {
        let fixture = try UIFixture()
        let a = try await makeRepository(fixture, "alpha", Shape(local: 4, remote: 6, pushDelay: 1))
        let model = await makeModel(fixture, [a.repo])
        model.includeRemote = true
        model.present(scope: .all)
        await waitUntil { model.hasScanned && !model.isScanning }
        #expect(model.selectionSummary.count == 10)
        model.executionTuning.remoteBranchBatch = 2
        model.apply()
        await waitUntil {
            if case .deleting(.remoteBranch, _, _, _)? = model.applyProgress?.step { return true }
            return false
        }
        model.cancelApply()
        #expect(model.applyProgress?.isCancelling == true)
        let cancelling = try #require(model.applyProgress)
        #expect(CleanupApplyText.detail(cancelling).contains("正在停止"))
        model.cancelApply()  // 再点一次不重复
        await waitUntil { model.lastRun != nil && !model.isScanning }
        let run = try #require(model.lastRun)
        #expect(run.cancelled)
        #expect(run.total == 10)
        #expect(run.deleted == 4 + 2)
        #expect(run.notStarted == 4)
        #expect(run.problems.isEmpty, "取消后没开始的不算没删成：\(run.problems)")
        #expect(CleanupRunResult.headline(run) == "已取消：清理了 6 / 10 项")
        // 没开始的 4 个远端分支还在列表里、仍然勾着。
        let remoteRows = model.allRows.filter { $0.item.kind == "remote_branch" && $0.verdict == .safe }
        #expect(remoteRows.count == 4, "\(model.allRows.map { "\($0.item.id) \($0.verdict)" })")
        #expect(remoteRows.allSatisfy { model.selection.contains($0.id) })
        #expect(remoteRows.allSatisfy { model.applyOutcomes[$0.id] == nil })
        #expect(model.canUndo)
    }

    // MARK: - 文案与退出

    @Test("底栏文字：几项 / 共几项、仓库（一个 / 两个 / 多个）、正在做的一步")
    func texts() {
        var progress = CleanupModel.ApplyProgress(total: 417, completed: 123)
        #expect(CleanupApplyText.title(progress) == "正在清理 123 / 417 项")
        progress.running = ["insure-hub"]
        #expect(CleanupApplyText.title(progress) == "正在清理 123 / 417 项 · insure-hub")
        progress.running = ["insure-hub", "uTerm", "uTable"]
        #expect(CleanupApplyText.title(progress) == "正在清理 123 / 417 项 · insure-hub、uTerm 等 3 个仓库")
        #expect(CleanupApplyText.detail(progress) == "正在准备…")
        #expect(CleanupApplyText.detail(.verifying(repository: "uTerm")) == "核对 uTerm 的扫描结果")
        #expect(CleanupApplyText.detail(.deleting(.branch, count: 100, name: nil, repository: "uTerm")) == "删除 100 个本地分支")
        #expect(CleanupApplyText.detail(.deleting(.branch, count: 1, name: "fix/typo", repository: "uTerm")) == "删除分支 fix/typo")
        #expect(CleanupApplyText.detail(.deleting(.remoteBranch(remote: "origin"), count: 20, name: nil, repository: "uTerm"))
                == "从 origin 删除 20 个远端分支")
        #expect(CleanupApplyText.detail(.deleting(.worktree, count: 1, name: ".claude/worktrees/a", repository: "uTerm"))
                == "删除工作树 .claude/worktrees/a")
        progress.isCancelling = true
        #expect(CleanupApplyText.detail(progress).hasPrefix("正在停止"))
    }

    @Test("⌘Q：先让清理停在安全点，等它停下（不按 settleTimeout 硬退），停下后答复退出")
    func quitDrainsCleanup() async throws {
        final class State { var stopped = false; var draining = true; var replies: [Bool] = [] }
        let state = State()
        let guardian = QuitGuard()
        guardian.reply = { state.replies.append($0) }
        guardian.activate = {}
        guardian.settleTimeout = .milliseconds(50)
        guardian.addDrainable(QuitGuard.Drainable(stop: { state.stopped = true }, isDraining: { state.draining }))
        let token = guardian.beginBackground("正在清理「alpha」的 10 项…")
        #expect(guardian.shouldTerminate() == .terminateLater)
        #expect(state.stopped, "没有窗口时也先让清理停下")
        try await Task.sleep(for: .milliseconds(300))
        #expect(state.replies.isEmpty, "清理还在收尾，不能按 settleTimeout 退出")
        state.draining = false
        guardian.endBackground(token)
        await waitUntil(timeout: .seconds(3)) { !state.replies.isEmpty }
        #expect(state.replies == [true])
    }
}
