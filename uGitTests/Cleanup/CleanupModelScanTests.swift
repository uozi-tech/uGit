import Foundation
import GitKit
import Testing
@testable import uGit

/// 清理窗口的扫描过程（docs/branch-cleanup.md §4）：逐仓库到达、进度、取消、重扫时的旧结果、按仓库的基准、
/// 只重扫动过的仓库、预先算好的行数据。
@Suite("清理窗口的扫描", .serialized)
@MainActor
struct CleanupModelScanTests {
    private struct Setup {
        var fixture: UIFixture
        /// 普通仓库（main）：`done` 已合并，`wip` 没合并，一个干净的 linked worktree（分支 `parked`）。
        var alpha: URL
        /// 被「闸门」挡住的仓库（有 `block` 文件时它的 git 命令都停住）。
        var beta: URL
        /// 主分支叫 dev、没有 main 的仓库：定不了基准。
        var gamma: URL
        var block: URL
        var model: CleanupModel
        var choices: CleanupBaseChoices
        var defaultsSuite: String
    }

    private func setup() async throws -> Setup {
        let fixture = try UIFixture()
        let alpha = try await fixture.makeRepository("alpha")
        try await fixture.commit(["README.md": "a\n"], message: "init", in: alpha)
        try await fixture.git("switch", "--quiet", "-c", "done", in: alpha)
        try await fixture.commit(["done.txt": "d\n"], message: "done", in: alpha)
        try await fixture.git("switch", "--quiet", "main", in: alpha)
        try await fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "done", in: alpha)
        try await fixture.git("switch", "--quiet", "-c", "wip", in: alpha)
        try await fixture.commit(["wip.txt": "w\n"], message: "wip", in: alpha)
        try await fixture.git("switch", "--quiet", "main", in: alpha)
        try await fixture.git("worktree", "add", "--quiet", "-b", "parked", fixture.scratch.appendingPathComponent("alpha-wt").path, in: alpha)

        let beta = try await fixture.makeRepository("beta")
        try await fixture.commit(["README.md": "b\n"], message: "init", in: beta)
        try await fixture.git("branch", "merged-b", in: beta)

        let gamma = fixture.scratch.appendingPathComponent("gamma", isDirectory: true)
        try FileManager.default.createDirectory(at: gamma, withIntermediateDirectories: true)
        try await fixture.git("init", "--quiet", "--initial-branch=dev", in: gamma)
        try await fixture.commit(["README.md": "g\n"], message: "init", in: gamma)
        try await fixture.git("switch", "--quiet", "-c", "feature", in: gamma)
        try await fixture.commit(["f.txt": "f\n"], message: "feature", in: gamma)
        try await fixture.git("switch", "--quiet", "dev", in: gamma)
        try await fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "feature", in: gamma)

        // 闸门：在原来的隔离 git 外面再包一层，beta 里的命令在 block 文件存在时等着。
        let block = fixture.scratch.appendingPathComponent("block")
        let gate = fixture.scratch.appendingPathComponent("gated-git")
        let inner = fixture.environment.customExecutablePath
        let script = """
            #!/bin/sh
            case "$(pwd -P)" in
              '\(GitClient.canonicalPath(beta.path))'*) while [ -f '\(block.path)' ]; do sleep 0.02; done ;;
            esac
            exec '\(inner)' "$@"

            """
        try script.write(to: gate, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: gate.path)
        fixture.environment.customExecutablePath = gate.path

        _ = await fixture.library.add([alpha, beta, gamma])
        let suite = "uGitTests.cleanupBases.\(UUID().uuidString)"
        let choices = CleanupBaseChoices(defaults: UserDefaults(suiteName: suite)!)
        let store = CleanupStore(directory: fixture.scratch.appendingPathComponent("cleanup-store", isDirectory: true),
                                 trashDirectory: fixture.scratch.appendingPathComponent("Trash", isDirectory: true))
        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil,
                                 store: store, center: CleanupCenter(), baseChoices: choices)
        return Setup(fixture: fixture, alpha: alpha, beta: beta, gamma: gamma, block: block, model: model, choices: choices, defaultsSuite: suite)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(20))
        while !condition(), clock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func section(_ model: CleanupModel, _ url: URL) -> CleanupModel.Section? {
        model.sections.first { RepositoryAccess.normalized($0.target.path) == RepositoryAccess.normalized(url.path) }
    }

    private func targetPaths(_ model: CleanupModel) -> [String] {
        model.sections.map { RepositoryAccess.normalized($0.target.path) }
    }

    @Test("首次扫描：扫完一个仓库就进列表（顺序按范围），进度给出总数、已完成、正在扫的；取消后停下")
    func progressiveArrivalAndCancel() async throws {
        let s = try await setup()
        try Data().write(to: s.block)
        s.model.present(scope: .all)
        #expect(s.model.isScanning)
        #expect(s.model.scanPhase == .initial)
        #expect(s.model.scanProgress?.total == 3)

        // alpha、gamma 先到，beta 还挡着。
        await waitUntil { s.model.sections.count == 2 }
        #expect(section(s.model, s.alpha) != nil)
        #expect(section(s.model, s.gamma) != nil)
        #expect(section(s.model, s.beta) == nil)
        #expect(s.model.scanProgress?.completed == 2)
        #expect(s.model.scanProgress?.running == ["beta"])
        #expect(s.model.scanProgress?.isInitial == true)
        #expect(!s.model.hasScanned)
        #expect(s.model.allRows.contains { $0.item.id == "branch:refs/heads/done" })

        s.model.cancelScan()
        #expect(!s.model.isScanning)
        #expect(s.model.scanPhase == .idle)
        #expect(s.model.scanProgress == nil)
        #expect(s.model.lastScanCancelled)
        #expect(!s.model.hasScanned)
        try FileManager.default.removeItem(at: s.block)
        try await Task.sleep(for: .milliseconds(300))
        #expect(section(s.model, s.beta) == nil)  // 取消后回来的结果丢掉

        s.model.scan()
        await waitUntil { !s.model.isScanning }
        #expect(s.model.hasScanned)
        #expect(!s.model.lastScanCancelled)
        let order = [s.alpha, s.beta, s.gamma].map { RepositoryAccess.normalized($0.path) }
        #expect(targetPaths(s.model) == order)
        #expect(s.model.sections.allSatisfy { !$0.isStale && !$0.isScanning })
    }

    @Test("重扫：旧结果留着并标成过期，到了一个换一个；阶段是重扫")
    func rescanKeepsStaleResults() async throws {
        let s = try await setup()
        s.model.present(scope: .all)
        await waitUntil { s.model.hasScanned && !s.model.isScanning }
        let before = s.model.allRows.count

        try Data().write(to: s.block)
        s.model.scan()
        #expect(s.model.scanPhase == .rescanning)
        #expect(s.model.scanProgress?.isInitial == false)
        #expect(s.model.sections.count == 3)
        await waitUntil { section(s.model, s.alpha)?.isStale == false && section(s.model, s.gamma)?.isStale == false }
        #expect(section(s.model, s.beta)?.isStale == true)
        #expect(section(s.model, s.beta)?.isScanning == true)
        #expect(s.model.allRows.count == before)

        try FileManager.default.removeItem(at: s.block)
        await waitUntil { !s.model.isScanning }
        #expect(section(s.model, s.beta)?.isStale == false)
        #expect(s.model.scanPhase == .idle)
    }

    @Test("定不了基准：分区照常显示（不是红字），给出候选；选了基准只重扫这一个仓库，记进偏好，清理用同一个基准")
    func chooseBasePerRepository() async throws {
        let s = try await setup()
        defer { UserDefaults().removePersistentDomain(forName: s.defaultsSuite) }
        s.model.present(scope: .all)
        await waitUntil { s.model.hasScanned && !s.model.isScanning }

        let gamma = try #require(section(s.model, s.gamma))
        #expect(gamma.needsBase)
        #expect(gamma.failure == nil)
        #expect(gamma.rows.isEmpty)
        #expect(Set(gamma.baseCandidates) == ["dev", "feature"])
        #expect(s.model.visibleSections.contains { $0.id == gamma.id })
        let alphaScannedAt = section(s.model, s.alpha)?.scannedAt

        s.model.setBase("dev", for: gamma.target)
        #expect(s.model.isScanning)
        #expect(s.model.scanProgress == nil)  // 不是整轮扫描
        #expect(section(s.model, s.gamma)?.isScanning == true)
        await waitUntil { !s.model.isScanning }
        let chosen = try #require(section(s.model, s.gamma))
        #expect(!chosen.needsBase)
        #expect(chosen.base == "dev")
        #expect(chosen.baseSource == .chosen)
        #expect(chosen.chosenBase == "dev")
        #expect(section(s.model, s.alpha)?.scannedAt == alphaScannedAt)
        #expect(CleanupBaseChoices(defaults: UserDefaults(suiteName: s.defaultsSuite)!).base(for: s.gamma.path) == "dev")
        #expect(s.model.chosenBase(for: gamma.target) == "dev")

        // feature 已合进 dev：默认勾上，清理时执行器按 dev 复核（按自动规则会定不下来、什么都删不掉）。
        let feature = try #require(chosen.rows.first { $0.item.id == "branch:refs/heads/feature" })
        #expect(feature.verdict == .safe)
        #expect(s.model.selection.contains(feature.id))
        while let row = s.model.selectedRows.first(where: { $0.id != feature.id }) { s.model.toggle(row) }
        #expect(s.model.selectedRows.map(\.id) == [feature.id])
        s.model.apply()
        await waitUntil { s.model.lastRun != nil && !s.model.isScanning }
        #expect(s.model.lastRun?.problems.isEmpty == true, "\(String(describing: s.model.lastRun?.problems))")
        #expect(s.model.lastRun?.deleted == 1)
        #expect(try await s.fixture.git("branch", "--list", "feature", in: s.gamma).isEmpty)
        // 只重扫了动过的仓库。
        #expect(section(s.model, s.alpha)?.scannedAt == alphaScannedAt)

        // 回到自动：又定不下来（只剩 dev 一个分支时就是唯一候选）。
        s.model.setBase(nil, for: gamma.target)
        await waitUntil { !s.model.isScanning }
        #expect(section(s.model, s.gamma)?.baseSource == .onlyCandidate)
        #expect(section(s.model, s.gamma)?.chosenBase == nil)
    }

    @Test("切范围：同样选项下刚扫过的仓库直接用，不重扫；刷新照常全扫")
    func scopeSwitchReusesRecent() async throws {
        let s = try await setup()
        s.model.present(scope: .all)
        await waitUntil { s.model.hasScanned && !s.model.isScanning }
        let scannedAt = section(s.model, s.alpha)?.scannedAt

        s.model.select(scope: .repository(s.alpha.path))
        #expect(!s.model.isScanning)
        #expect(targetPaths(s.model) == [RepositoryAccess.normalized(s.alpha.path)])
        #expect(section(s.model, s.alpha)?.scannedAt == scannedAt)

        s.model.select(scope: .all)
        #expect(s.model.scanProgress?.total == 2)  // alpha 复用，beta、gamma 重扫
        await waitUntil { !s.model.isScanning }
        #expect(section(s.model, s.alpha)?.scannedAt == scannedAt)
        #expect(s.model.sections.count == 3)

        s.model.scan()
        #expect(s.model.scanProgress?.total == 3)
        await waitUntil { !s.model.isScanning }
    }

    @Test("预先算好的行数据与逐个现算的一致：名字、联动的工作树、计数、筛选、勾选")
    func derivedRowData() async throws {
        let s = try await setup()
        s.model.present(scope: .all)
        await waitUntil { s.model.hasScanned && !s.model.isScanning }

        for row in s.model.allRows {
            let fresh = CleanupModel.Row(target: row.target, base: row.base, item: row.item)
            #expect(fresh.displayName == row.displayName)
            #expect(fresh.id == row.id)
            #expect(s.model.row(id: row.id) == row)
        }
        let parked = try #require(s.model.allRows.first { $0.item.id == "branch:refs/heads/parked" })
        let worktree = try #require(s.model.linkedWorktree(of: parked))
        #expect(worktree.displayName == "alpha-wt" || worktree.displayName.hasSuffix("alpha-wt"))
        #expect(GitClient.canonicalPath(worktree.item.path ?? "") == GitClient.canonicalPath(parked.item.worktree ?? "-"))

        for filter in CleanupModel.Filter.allCases {
            let expected = s.model.allRows.filter { filter == .all || $0.verdict.rawValue == filter.rawValue }.count
            #expect(s.model.count(filter) == expected)
            s.model.filter = filter
            #expect(s.model.visibleSections.flatMap(\.rows).allSatisfy { filter == .all || $0.verdict.rawValue == filter.rawValue })
        }
        s.model.filter = .all
        #expect(s.model.selectedRows.map(\.id) == s.model.allRows.filter { s.model.selection.contains($0.id) }.map(\.id))
        s.model.toggle(worktree)
        #expect(!s.model.selection.contains(parked.id))
        #expect(!s.model.selectedRows.contains { $0.id == parked.id })
    }
}
