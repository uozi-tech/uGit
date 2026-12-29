import Foundation
import GitKit
import Testing
@testable import uGit

/// 仓库列表里的文件夹已经不在了（删掉的临时目录、移走的仓库）：清理扫描不启动 git，报「文件夹不在了」，
/// 不算扫描失败；窗口里是中性的提示块 +「从仓库列表移除」（docs/branch-cleanup.md §4）。
@Suite("清理：文件夹不在了", .serialized)
@MainActor
struct CleanupMissingDirectoryTests {
    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while !condition(), clock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    /// 加进仓库列表之后再把目录删掉（列表里的条目留着）。
    private func addThenDelete(_ fixture: UIFixture, _ name: String) async throws -> URL {
        let repo = try await fixture.makeRepository(name)
        try await fixture.commit(["README.md": "\(name)\n"], message: "init", in: repo)
        _ = await fixture.library.add([repo])
        try FileManager.default.removeItem(at: repo)
        return repo
    }

    @Test("目录不在了：不启动 git（git 指向不存在的程序时仍报文件夹不在了），不算失败；路径是个文件也一样")
    func scanSkipsGit() async throws {
        let fixture = try UIFixture()
        let gone = fixture.scratch.appendingPathComponent("gone", isDirectory: true)
        // 只要起了进程就会是 `.git`（「无法启动 git」）：这里能拿到 `.directoryMissing` 说明一个进程都没起。
        fixture.environment.customExecutablePath = fixture.scratch.appendingPathComponent("no-such-git").path
        let client = fixture.environment.client

        let report = await CleanupScanService.scan(CleanupScanService.Target(path: gone.path, title: "gone"),
                                                   options: CleanupScanService.Options(), client: client,
                                                   fetch: { _, _ in Issue.record("不该 fetch") })
        #expect(report.failureReason == .directoryMissing)
        #expect(report.scan == nil)
        #expect(report.failure?.contains("找不到这个文件夹") == true)
        #expect(report.failure?.contains("gone") == true)
        #expect(report.failure?.contains("无法启动 git") == false)

        let file = fixture.scratch.appendingPathComponent("plain-file")
        try "x\n".write(to: file, atomically: true, encoding: .utf8)
        let notDirectory = await CleanupScanService.scan(CleanupScanService.Target(path: file.path, title: "plain-file"),
                                                         options: CleanupScanService.Options(), client: client,
                                                         fetch: CleanupScanService.noFetch)
        #expect(notDirectory.failureReason == .directoryMissing)

        let snapshot = ControlCleanup.snapshot(report)
        #expect(snapshot.errorCode == "directory_missing")
        #expect(snapshot.items.isEmpty)
        #expect(ControlCleanup.failureCount([snapshot]) == 0)

        // 执行与恢复同样不跑 git：每一项记失败、原因是文件夹不在了。
        let results = await CleanupExecutor.apply(
            [CleanupExecutor.Selection(id: "branch:refs/heads/x", token: "t")],
            target: CleanupScanService.Target(path: gone.path, title: "gone"), base: nil, inUsePaths: [],
            client: client, store: nil, network: .direct
        ) { _, work in await work() }
        #expect(results.map(\.status) == [.failed])
        #expect(results.first?.message?.contains("找不到这个文件夹") == true)
    }

    @Test("窗口：中性提示块（不是错误），不算扫描失败；从仓库列表移除后分区消失，别的仓库不重扫")
    func windowRemovesMissingRepository() async throws {
        let fixture = try UIFixture()
        let alpha = try await fixture.makeRepository("alpha")
        try await fixture.commit(["README.md": "a\n"], message: "init", in: alpha)
        try await fixture.git("branch", "done", in: alpha)
        _ = await fixture.library.add([alpha])
        let ghost = try await addThenDelete(fixture, "ghost")
        #expect(fixture.library.items.count == 2)

        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil,
                                 store: nil, center: CleanupCenter())
        model.present(scope: .all)
        await waitUntil { model.hasScanned && !model.isScanning }

        let key = RepositoryAccess.normalized(ghost.path)
        let missing = try #require(model.sections.first { RepositoryAccess.normalized($0.target.path) == key })
        #expect(missing.isDirectoryMissing)
        #expect(missing.failure == nil)  // 不出红色的「没有扫描这个仓库」
        #expect(missing.rows.isEmpty)
        #expect(missing.notices == [.directoryMissing])
        #expect(model.visibleSections.contains { $0.id == missing.id })
        model.filter = .safe
        #expect(!model.visibleSections.contains { $0.id == missing.id })  // 同「还没有提交」：只在「全部」下出现
        model.filter = .all
        #expect(CleanupCardState.of(hasSections: !model.sections.isEmpty, isScanning: model.isScanning,
                                    cancelled: model.lastScanCancelled, hasScanned: model.hasScanned) == .results)

        let alphaScannedAt = model.sections.first { $0.target.title == "alpha" }?.scannedAt
        model.removeMissingRepository(missing)
        #expect(!model.isScanning)  // 不整轮重扫
        #expect(fixture.library.items.map { RepositoryAccess.normalized($0.path) } == [RepositoryAccess.normalized(alpha.path)])
        #expect(!model.sections.contains { RepositoryAccess.normalized($0.target.path) == key })
        #expect(!model.visibleSections.contains { $0.id == missing.id })
        #expect(model.sections.first { $0.target.title == "alpha" }?.scannedAt == alphaScannedAt)
        #expect(model.allRows.contains { $0.item.id == "branch:refs/heads/done" })

        // 再整轮扫一次：它不会回来。
        model.scan()
        await waitUntil { !model.isScanning }
        #expect(model.sections.map(\.target.title) == ["alpha"])
    }

    @Test("只剩一个文件夹不在了的仓库：移除后范围空了，整张卡是空状态")
    func removingLastRepositoryEmptiesScope() async throws {
        let fixture = try UIFixture()
        _ = try await addThenDelete(fixture, "ghost")
        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil,
                                 store: nil, center: CleanupCenter())
        model.present(scope: .all)
        await waitUntil { model.hasScanned && !model.isScanning }
        let section = try #require(model.sections.first)
        model.removeMissingRepository(section)
        #expect(model.sections.isEmpty)
        #expect(fixture.library.items.isEmpty)
        #expect(CleanupCardState.of(hasSections: !model.sections.isEmpty, isScanning: model.isScanning,
                                    cancelled: model.lastScanCancelled, hasScanned: model.hasScanned) == .noRepositories)
    }

    @Test("提示块怎么选：按失败原因，文件夹不在了 / 还没有提交不是错误样式")
    func noticeChoice() {
        let target = CleanupScanService.Target(path: "/tmp/x", title: "x")
        func section(_ reason: CleanupScanService.FailureReason?, failure: String? = nil, fetchError: String? = nil) -> CleanupModel.Section {
            CleanupModel.Section(target: target, base: nil, failure: failure, fetchError: fetchError, pullRequestError: nil, rows: [],
                                 failureReason: reason)
        }
        #expect(section(.directoryMissing).notices == [.directoryMissing])
        #expect(section(.noCommits).notices == [.noCommits])
        #expect(section(.baseUnresolved(missingChoice: nil)).notices == [.needsBase])
        #expect(section(.git, failure: "fatal: bad object HEAD").notices == [.failure])
        #expect(section(nil, fetchError: "offline").notices == [.fetchError])
        #expect(section(nil).notices.isEmpty)
        // 别的仓库照旧扫的报告：文件夹不在了的不进 `failure`（界面只给 git 出错画红字）。
        var report = CleanupScanService.Report(target: target, defaultBranch: nil, fetch: .skipped, scan: nil, subjects: [:], failure: "找不到")
        report.failureReason = .directoryMissing
        #expect(CleanupModel.section(for: report, chosenBase: nil).failure == nil)
    }
}
