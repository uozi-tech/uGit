import Foundation
import GitKit
import Testing
@testable import uGit

/// 工作树页详情的「未提交的改动」预览（真实 git，`UIFixture` 隔离配置）。
@Suite("工作树：未提交的改动")
struct WorktreeChangesTests {
    /// 主仓库（a.txt / b.txt 已提交）+ linked 工作树 `main-wt`：a.txt 改了并暂存、b.txt 改了没暂存、c.txt 未跟踪。
    static func makeWorktrees(_ fixture: UIFixture) async throws -> (main: URL, linked: URL) {
        let main = try await fixture.makeRepository("main")
        try await fixture.commit(["a.txt": "a\n", "b.txt": "b\n"], message: "init", in: main)
        let linked = main.deletingLastPathComponent().appendingPathComponent("main-wt")
        try await fixture.git("worktree", "add", "--quiet", "-b", "wt", linked.path, in: main)
        try "a2\n".write(to: linked.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "a.txt", in: linked)
        try "b2\n".write(to: linked.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try "new\n".write(to: linked.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
        return (main, linked)
    }

    static func worktree(_ url: URL, isMain: Bool = false, prunable: String? = nil) -> GitWorktree {
        GitWorktree(path: url.path, head: nil, branchRef: nil, isMain: isMain, isBare: false, isDetached: false,
                    lockReason: nil, prunableReason: prunable)
    }

    static func loadedText(_ slot: DiffSlot) -> DiffLayout? {
        if case .loaded(.text(let layout)) = slot.state { return layout }
        return nil
    }

    @Test("另一个工作树：在它的目录里读 status，按更改页分区；未跟踪文件的 diff 是整份新增，未暂存的是工作区对 index")
    func otherWorktree() async throws {
        let fixture = try UIFixture()
        let (_, linked) = try await Self.makeWorktrees(fixture)
        let model = WorktreeChangesModel()
        model.load(Self.worktree(linked), client: fixture.environment.client)
        #expect(model.phase == .loading)
        #expect(await UIProbe.waitUntil { model.phase == .loaded })
        #expect(model.sections.map(\.kind) == [.staged, .unstaged, .untracked])
        #expect(model.sections.flatMap(\.items).map(\.path) == ["a.txt", "b.txt", "c.txt"])

        let untracked = try #require(model.sections.last?.items.first)
        model.select(untracked)
        #expect(await UIProbe.waitUntil { Self.loadedText(model.diff)?.addedCount == 1 })
        #expect(model.diff.request?.repository.path == linked.path)
        #expect(model.diff.request?.target == .untracked(path: "c.txt"))

        let unstaged = try #require(model.sections.first { $0.kind == .unstaged }?.items.first)
        model.select(unstaged)
        #expect(await UIProbe.waitUntil { model.diff.request?.target == .workingTree && Self.loadedText(model.diff) != nil })
        let layout = try #require(Self.loadedText(model.diff))
        #expect(layout.addedCount == 1 && layout.removedCount == 1)

        // 重读同一个工作树：选中留着；文件没了就清掉选中与 diff。
        try FileManager.default.removeItem(at: linked.appendingPathComponent("c.txt"))
        try "b\n".write(to: linked.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        model.load(Self.worktree(linked), client: fixture.environment.client)
        #expect(model.phase == .loaded, "同一工作树重读不该退回加载态")
        #expect(await UIProbe.waitUntil { model.itemCount == 1 })
        #expect(model.selectedID == nil)
        if case .idle = model.diff.state {} else { Issue.record("选中的文件没了，diff 应清空") }
    }

    @Test("工作区干净：读到后 0 个文件；目录不在（可清理）不跑 git，直接给原因")
    func cleanAndMissing() async throws {
        let fixture = try UIFixture()
        let (main, _) = try await Self.makeWorktrees(fixture)
        let model = WorktreeChangesModel()
        model.load(Self.worktree(main, isMain: true), client: fixture.environment.client)
        #expect(await UIProbe.waitUntil { model.phase == .loaded })
        #expect(model.itemCount == 0)

        let gone = main.deletingLastPathComponent().appendingPathComponent("gone")
        model.load(Self.worktree(gone, prunable: ""), client: fixture.environment.client)
        guard case .unavailable(let reason) = model.phase else {
            Issue.record("目录不在应是 unavailable：\(model.phase)")
            return
        }
        #expect(reason.contains("不存在"))
        #expect(model.sections.isEmpty && model.worktreePath == gone.path)
    }

    @Test("换工作树：取消前一个读取，只留下后选的那个的结果")
    func switchingCancels() async throws {
        let fixture = try UIFixture()
        let (main, linked) = try await Self.makeWorktrees(fixture)
        let model = WorktreeChangesModel()
        model.load(Self.worktree(linked), client: fixture.environment.client)
        model.load(Self.worktree(main, isMain: true), client: fixture.environment.client)
        #expect(model.worktreePath == main.path)
        #expect(await UIProbe.waitUntil { model.phase == .loaded })
        await UIProbe.settle(300)
        #expect(model.itemCount == 0, "前一个工作树（3 个改动）的结果不该落进来")
    }

    @Test("选中的是本窗口的仓库：直接用 RepositoryModel 的 status（同步出结果），status 刷新后跟着变")
    func currentRepositoryUsesStatus() async throws {
        let fixture = try UIFixture()
        let (main, _) = try await Self.makeWorktrees(fixture)
        try "dirty\n".write(to: main.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        let repository = try await fixture.openRepository(main)
        defer { repository.stop() }
        repository.ensureWorktreesLoaded()
        let page = repository.worktreesPage
        #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
        page.selectedPath = try #require(page.mainWorktree).path
        repository.refreshWorktreeChanges()
        #expect(page.changes.phase == .loaded, "本仓库应直接用已读到的 status，不必等后台 git")
        #expect(page.changes.sections.flatMap(\.items).map(\.path) == ["a.txt"])

        try "x\n".write(to: main.appendingPathComponent("d.txt"), atomically: true, encoding: .utf8)
        repository.refreshNow()
        #expect(await UIProbe.waitUntil { page.changes.itemCount == 2 })

        // 取消选中：清空。
        page.selectedPath = nil
        repository.refreshWorktreeChanges()
        #expect(page.changes.phase == .idle && page.changes.worktreePath == nil)
    }
}
