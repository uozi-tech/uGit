import Foundation
import GitKit
import Testing
@testable import uGit

/// 清理窗口的状态（docs/branch-cleanup.md §4）：范围、预选、联动勾选、执行与 10 秒撤销、删掉的工作树移出仓库列表。
@Suite("清理窗口", .serialized)
@MainActor
struct CleanupModelTests {
    private struct Setup {
        var fixture: UIFixture
        var repository: URL
        var worktree: URL
        var model: CleanupModel
        var store: CleanupStore
    }

    /// `done` 已合并（safe），`wip` 有独有提交（keep），`project-wt` 是干净的 linked worktree（分支 `parked`，
    /// 也加进了仓库列表），另有一个带未提交改动的分离工作树（review）。
    private func setup() async throws -> Setup {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("project")
        try await fixture.git("config", "user.name", "uGit Tests", in: repo)
        try await fixture.git("config", "user.email", "tests@ugit.invalid", in: repo)
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: repo)
        try await fixture.git("switch", "--quiet", "-c", "done", in: repo)
        try await fixture.commit(["done.txt": "d\n"], message: "done change", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        try await fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "done", in: repo)
        try await fixture.git("switch", "--quiet", "-c", "wip", in: repo)
        try await fixture.commit(["wip.txt": "w\n"], message: "wip change", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        let worktree = fixture.scratch.appendingPathComponent("project-wt", isDirectory: true)
        try await fixture.git("worktree", "add", "--quiet", "-b", "parked", worktree.path, in: repo)
        let dirty = fixture.scratch.appendingPathComponent("project-dirty", isDirectory: true)
        try await fixture.git("worktree", "add", "--quiet", "--detach", dirty.path, "main", in: repo)
        try "edited\n".write(to: dirty.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        _ = await fixture.library.add([repo, worktree])

        let store = CleanupStore(directory: fixture.scratch.appendingPathComponent("cleanup-store", isDirectory: true),
                                 trashDirectory: fixture.scratch.appendingPathComponent("Trash", isDirectory: true))
        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil,
                                 store: store, center: CleanupCenter())
        return Setup(fixture: fixture, repository: repo, worktree: worktree, model: model, store: store)
    }

    private func waitUntil(_ condition: @MainActor () -> Bool) async {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while !condition(), clock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }
    }

    private func scan(_ model: CleanupModel, scope: CleanupModel.Scope) async {
        model.present(scope: scope)
        await waitUntil { model.hasScanned && !model.isScanning }
    }

    private func row(_ model: CleanupModel, _ itemID: String) throws -> CleanupModel.Row {
        try #require(model.allRows.first { $0.item.id == itemID }, "\(itemID)")
    }

    private func worktreeRow(_ model: CleanupModel, _ url: URL) throws -> CleanupModel.Row {
        try #require(model.allRows.first {
            $0.item.kind == "worktree" && GitClient.canonicalPath($0.item.path ?? "") == GitClient.canonicalPath(url.path)
        })
    }

    @Test("按仓库扫：同一仓库的工作树合成一组；可清理的默认勾上，需确认与保留的不勾，保留的勾不上")
    func scanAndPreselect() async throws {
        let s = try await setup()
        await scan(s.model, scope: .repository(s.repository.path))
        #expect(s.model.sections.count == 1)
        let done = try row(s.model, "branch:refs/heads/done")
        let wip = try row(s.model, "branch:refs/heads/wip")
        let dirty = try #require(s.model.allRows.first { $0.verdict == .review && $0.item.kind == "worktree" })
        #expect(s.model.selection.contains(done.id))
        #expect(!s.model.selection.contains(dirty.id))
        #expect(!s.model.isSelectable(wip))
        s.model.toggle(wip)
        #expect(!s.model.selection.contains(wip.id))

        #expect(s.model.count(.all) == s.model.allRows.count)
        s.model.filter = .keep
        #expect(s.model.visibleSections.first?.rows.allSatisfy { $0.verdict == .keep } == true)
        #expect(s.model.title(for: .repository(s.repository.path)) == "project")
    }

    @Test("分支和它检出所在的工作树联动：勾分支带上工作树，取消工作树也取消分支")
    func linkedSelection() async throws {
        let s = try await setup()
        await scan(s.model, scope: .repository(s.repository.path))
        let parked = try row(s.model, "branch:refs/heads/parked")
        let worktree = try worktreeRow(s.model, s.worktree)
        #expect(s.model.linkedWorktree(of: parked)?.id == worktree.id)

        s.model.toggle(worktree)  // 预选过，取消
        #expect(!s.model.selection.contains(worktree.id))
        #expect(!s.model.selection.contains(parked.id))
        s.model.toggle(parked)
        #expect(s.model.selection.contains(parked.id))
        #expect(s.model.selection.contains(worktree.id))
    }

    @Test("清理所选：删分支与工作树，工作树移出仓库列表；10 秒内撤销恢复分支")
    func applyAndUndo() async throws {
        let s = try await setup()
        await scan(s.model, scope: .repository(s.repository.path))
        let doneSHA = try #require(try row(s.model, "branch:refs/heads/done").item.sha)
        #expect(s.fixture.library.items.count == 2)

        s.model.isConfirming = true
        s.model.apply()
        #expect(!s.model.isConfirming)
        await waitUntil { s.model.lastRun != nil && !s.model.isScanning }
        let run = try #require(s.model.lastRun)
        #expect(run.problems.isEmpty, "\(run.problems)")
        #expect(run.branches == 2)  // done、parked
        #expect(run.deleted == 3)   // + project-wt
        #expect(!FileManager.default.fileExists(atPath: s.worktree.path))
        #expect(s.fixture.library.items.count == 1)
        #expect(s.fixture.library.items.first.map { GitClient.canonicalPath($0.path) } == GitClient.canonicalPath(s.repository.path))
        #expect(try await s.fixture.git("branch", "--list", "done", in: s.repository).isEmpty)
        // 重扫后已删的项不在列表里。
        #expect(s.model.allRows.contains { $0.item.id == "branch:refs/heads/done" } == false)

        #expect(s.model.canUndo)
        s.model.undo()
        await waitUntil { s.model.lastRun?.undone == true && !s.model.isApplying && !s.model.isScanning }
        #expect(s.model.lastRun?.problems.isEmpty == true)
        #expect(try await s.fixture.git("rev-parse", "done", in: s.repository) == doneSHA)
        #expect(try await !s.fixture.git("branch", "--list", "parked", in: s.repository).isEmpty)
        #expect(!s.model.canUndo)
        #expect(s.store.entries().filter { $0.restoredAt != nil }.count == 2)
    }

    @Test("能清的工作树扫完后量占用，保留项不量；所选的合计可释放；清理结果里记下释放的空间")
    func sizes() async throws {
        let s = try await setup()
        // 忽略的构建产物（同 node_modules）：工作树仍然可清理，占用算进去。
        let exclude = s.repository.appendingPathComponent(".git/info/exclude")
        try FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "build.bin\n".write(to: exclude, atomically: true, encoding: .utf8)
        try Data(count: 200_000).write(to: s.worktree.appendingPathComponent("build.bin"))
        await scan(s.model, scope: .repository(s.repository.path))
        await waitUntil { s.model.measuring.isEmpty }

        let linked = try worktreeRow(s.model, s.worktree)
        #expect(linked.verdict == .safe)
        let size = try #require(s.model.sizes[linked.id])
        #expect(size >= 200_000)
        let main = try worktreeRow(s.model, s.repository)
        #expect(s.model.sizes[main.id] == nil)
        #expect(s.model.sizes[try row(s.model, "branch:refs/heads/done").id] == nil)

        // 只勾了 project-wt（dirty 是需确认，不预选）：合计就是它的占用。
        let reclaimable = s.model.reclaimable(s.model.selectedRows)
        #expect(reclaimable.bytes == size, "\(s.model.selectedRows.map(\.item.id)) \(s.model.sizes) \(size)")
        #expect(!reclaimable.pending)

        s.model.apply()
        await waitUntil { s.model.lastRun != nil && !s.model.isScanning }
        #expect(s.model.lastRun?.freedBytes == size, "\(String(describing: s.model.lastRun))")
        #expect(s.model.sizes[linked.id] == nil, "\(s.model.sizes) \(s.model.allRows.map(\.id))")
    }

    @Test("窗口里开着的工作树保留")
    func openRepositoriesAreKept() async throws {
        let s = try await setup()
        let worktree = s.worktree
        s.model.openRepositories = { [worktree.path] }
        await scan(s.model, scope: .all)
        let row = try worktreeRow(s.model, s.worktree)
        #expect(row.verdict == .keep)
        #expect(row.item.reasons == ["in_use"])
        #expect(!s.model.selection.contains(row.id))
    }
}
