import Foundation
import GitKit
import Testing
@testable import uGit

/// 仓库列表的改动 / 领先落后指示器：限流、并发上限、目录不在、打开着的仓库用自己的 status。
@Suite("仓库指示器")
struct RepositoryIndicatorTests {
    /// 可控时钟。
    private final class Clock {
        var date = Date(timeIntervalSince1970: 1_800_000_000)
        func advance(_ seconds: TimeInterval) { date += seconds }
    }

    /// 记录每次查询、并按需挂住的假查询。
    private final class FakeProbe {
        var calls: [String] = []
        var running = 0
        var peak = 0
        var delay: Duration = .zero
        var results: [String: RepositoryIndicatorStore.ProbeResult] = [:]

        func callAsFunction(_ path: String) async -> RepositoryIndicatorStore.ProbeResult {
            calls.append(path)
            running += 1
            peak = max(peak, running)
            if delay > .zero { try? await Task.sleep(for: delay) }
            running -= 1
            return results[path] ?? .ready(.clean)
        }
    }

    private func makeStore(paths: [String], clock: Clock, probe: FakeProbe, maxConcurrent: Int = 2) -> RepositoryIndicatorStore {
        var configuration = RepositoryIndicatorStore.Configuration()
        configuration.maxConcurrent = maxConcurrent
        configuration.pacing = .zero
        let store = RepositoryIndicatorStore(configuration: configuration, now: { clock.date }) { await probe($0) }
        store.paths = { paths }
        return store
    }

    @Test("status 推出指示器：被忽略的文件不算改动；没有上游时领先落后为 0")
    func indicatorFromStatus() {
        let branch = GitBranchStatus(oid: nil, head: .branch("main"), upstream: "origin/main", aheadBehind: .init(ahead: 2, behind: 1))
        let ignoredOnly = GitStatus(branch: branch, entries: [
            GitStatusEntry(kind: .ignored, path: "build/", index: .ignored, worktree: .ignored),
        ])
        #expect(RepositoryIndicator(status: ignoredOnly) == RepositoryIndicator(hasChanges: false, ahead: 2, behind: 1))
        let untracked = GitStatus(branch: GitBranchStatus(oid: nil, head: .detached), entries: [
            GitStatusEntry(kind: .untracked, path: "new.txt", index: .untracked, worktree: .untracked),
        ])
        #expect(RepositoryIndicator(status: untracked) == RepositoryIndicator(hasChanges: true))
        #expect(RepositoryIndicator.clean.summary == nil)
        #expect(RepositoryIndicator(hasChanges: true, ahead: 2, behind: 1).summary == "有未提交的改动，领先上游 2 个提交，落后 1 个提交")
        #expect(AheadBehindLabel.text(ahead: 0, behind: 3) == "↓3")
        #expect(AheadBehindLabel.text(ahead: 2, behind: 1) == "↑2 ↓1")
        #expect(AheadBehindLabel.text(ahead: 0, behind: 0) == nil)
    }

    @Test("按需刷新只查过期的：2 分钟内再打开下拉不重复跑")
    func throttlesStaleRefresh() async {
        let clock = Clock()
        let probe = FakeProbe()
        let store = makeStore(paths: ["/r/a", "/r/b"], clock: clock, probe: probe)

        store.refreshStale()
        await store.waitUntilIdle()
        #expect(probe.calls.sorted() == ["/r/a", "/r/b"])
        #expect(store.entry(for: "/r/a").indicator == .clean)

        clock.advance(60)
        store.refreshStale()
        await store.waitUntilIdle()
        #expect(probe.calls.count == 2, "1 分钟内不该重查")

        clock.advance(61)
        store.refreshStale()
        await store.waitUntilIdle()
        #expect(probe.calls.count == 4)
    }

    @Test("同一仓库重复排队只查一次；并发不超过上限")
    func concurrencyLimit() async {
        let clock = Clock()
        let probe = FakeProbe()
        probe.delay = .milliseconds(20)
        let paths = (0..<8).map { "/r/\($0)" }
        let store = makeStore(paths: paths, clock: clock, probe: probe, maxConcurrent: 2)

        store.refreshStale()
        store.refreshStale()  // 还在排队 / 在跑的不再重复排
        await store.waitUntilIdle()
        #expect(probe.calls.count == 8)
        #expect(Set(probe.calls).count == 8)
        #expect(probe.peak == 2)
        #expect(store.peakConcurrency == 2)
    }

    @Test("目录不在 / 读失败：记下状态，15 分钟内打开下拉不再去查")
    func missingPathsBackOff() async {
        let clock = Clock()
        let probe = FakeProbe()
        probe.results = ["/gone": .missing, "/broken": .failed]
        let store = makeStore(paths: ["/gone", "/broken"], clock: clock, probe: probe)

        store.refreshStale()
        await store.waitUntilIdle()
        #expect(store.entry(for: "/gone").state == .missing)
        #expect(store.entry(for: "/broken").state == .failed)
        #expect(store.entry(for: "/gone").indicator == nil)

        clock.advance(10 * 60)
        store.refreshStale()
        await store.waitUntilIdle()
        #expect(probe.calls.count == 2)

        clock.advance(5 * 60 + 1)
        store.refreshStale()
        await store.waitUntilIdle()
        #expect(probe.calls.count == 4)
    }

    @Test("后台轮询：到期才排全部；App 在后台时不跑，回到前台接着跑")
    func periodicSweep() async {
        let clock = Clock()
        let probe = FakeProbe()
        let store = makeStore(paths: ["/r/a", "/r/b"], clock: clock, probe: probe)

        store.sweepIfDue()
        await store.waitUntilIdle()
        #expect(probe.calls.count == 2)

        clock.advance(4 * 60)
        store.sweepIfDue()
        await store.waitUntilIdle()
        #expect(probe.calls.count == 2, "不到 5 分钟不轮询")

        store.setAppActive(false)
        clock.advance(11 * 60)
        store.sweepIfDue()
        store.refreshStale()  // 后台时按需刷新也只排队、不起 git
        #expect(probe.calls.count == 2)
        #expect(!store.isIdle)

        store.setAppActive(true)
        await store.waitUntilIdle()
        #expect(probe.calls.count == 4)
    }

    @Test("回到前台：后台补查超过 2 分钟没更新的仓库，不等打开下拉")
    func refreshesStaleOnActivation() async {
        let clock = Clock()
        let probe = FakeProbe()
        let store = makeStore(paths: ["/r/a", "/r/b"], clock: clock, probe: probe)
        store.sweepIfDue()
        await store.waitUntilIdle()
        #expect(probe.calls.count == 2)

        store.setAppActive(false)
        clock.advance(60)
        store.setAppActive(true)
        await store.waitUntilIdle()
        #expect(probe.calls.count == 2, "刚查过（1 分钟内）不重查")

        store.setAppActive(false)
        clock.advance(2 * 60)
        store.setAppActive(true)
        await store.waitUntilIdle()
        #expect(probe.calls.count == 4, "超过 2 分钟：回到前台就补查，不必等 5 分钟一轮")
    }

    @Test("开始轮询即在后台查一轮，不等第一次打开下拉；目录不在的仍按 15 分钟退避")
    func sweepsRightAfterStart() async {
        let clock = Clock()
        let probe = FakeProbe()
        probe.results = ["/gone": .missing]
        var configuration = RepositoryIndicatorStore.Configuration()
        configuration.pacing = .zero
        configuration.tick = .seconds(3600)
        let store = RepositoryIndicatorStore(configuration: configuration, now: { clock.date }) { await probe($0) }
        store.paths = { ["/r/a", "/gone"] }
        store.startPeriodicRefresh(appIsActive: true)
        defer { store.stopPeriodicRefresh() }
        // 上限放宽：全量测试刚启动时几百条用例抢主线程，这个任务几秒内未必轮得到；条件满足就返回，平时不会多等。
        #expect(await UIProbe.waitUntil(timeout: .seconds(60)) { probe.calls.count == 2 })

        clock.advance(6 * 60)
        store.sweepIfDue()
        await store.waitUntilIdle()
        #expect(probe.calls.sorted() == ["/gone", "/r/a", "/r/a"], "5 分钟一轮重查正常仓库，不在的目录不到 15 分钟不碰")
    }

    @Test("真实 git：脏仓库有改动、干净仓库没有、不存在的目录记为不在（不起 git）")
    func realRepositories() async throws {
        let fixture = try UIFixture()
        let clean = try await fixture.makeRepository("clean")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: clean)
        let dirty = try await fixture.makeRepository("dirty")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: dirty)
        try "changed\n".write(to: dirty.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let untracked = try await fixture.makeRepository("untracked")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: untracked)
        try FileManager.default.createDirectory(at: untracked.appendingPathComponent("new dir"), withIntermediateDirectories: true)
        try "x\n".write(to: untracked.appendingPathComponent("new dir/x.txt"), atomically: true, encoding: .utf8)
        let missing = fixture.scratch.appendingPathComponent("unplugged-volume/repo").path

        let store = fixture.library.indicators
        store.paths = { [clean.path, dirty.path, untracked.path, missing] }
        store.refreshStale()
        await store.waitUntilIdle()

        #expect(store.entry(for: clean.path).indicator == .clean)
        #expect(store.entry(for: dirty.path).indicator?.hasChanges == true)
        #expect(store.entry(for: untracked.path).indicator?.hasChanges == true)
        #expect(store.entry(for: missing).state == .missing)
    }

    @Test("打开着的仓库：不另跑 git，用它刷新推来的 status；停掉之后恢复后台刷新")
    func liveRepositoryUsesItsOwnStatus() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("live")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
        let clock = Clock()
        let probe = FakeProbe()
        let store = makeStore(paths: [url.path], clock: clock, probe: probe)

        let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        store.attachLive(model)
        await model.start()
        defer { model.stop() }
        await UIProbe.waitUntil { model.status != nil }
        #expect(store.isLive(url.path))
        #expect(store.entry(for: url.path).indicator == .clean)

        store.refreshStale()
        store.sweepIfDue()
        await store.waitUntilIdle()
        #expect(probe.calls.isEmpty, "打开着的仓库不该另跑 status")

        // 改文件 → FSEvents → 模型刷新 → 推给指示器。
        try "changed\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        model.refreshNow()
        #expect(await UIProbe.waitUntil { store.entry(for: url.path).indicator?.hasChanges == true })
        #expect(probe.calls.isEmpty)

        model.stop()
        #expect(!store.isLive(url.path))
        clock.advance(3 * 60)
        store.refreshStale()
        await store.waitUntilIdle()
        #expect(probe.calls == [url.path])
    }
}
