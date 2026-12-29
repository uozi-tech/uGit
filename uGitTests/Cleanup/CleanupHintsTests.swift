import Foundation
import GitKit
import Testing
@testable import uGit

/// 分支页 / 工作树页的「已合并」标记（docs/branch-cleanup.md §4）：离线扫本仓库，按引用名 / 工作树路径给结论。
@Suite("清理标记", .serialized)
@MainActor
struct CleanupHintsTests {
    private struct Setup {
        var fixture: UIFixture
        var repository: URL
        var worktree: URL
        var dirty: URL
    }

    /// `done` 已合并，`wip` 有独有提交，`project-wt` 是干净的 linked worktree（分支 `parked`），
    /// `project-dirty` 是带未提交改动的分离工作树。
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
        return Setup(fixture: fixture, repository: repo, worktree: worktree, dirty: dirty)
    }

    @Test("已合并的分支与工作树打标记；有独有提交的、保留的不打；提交已合并但工作树有改动的标成需确认")
    func hints() async throws {
        let s = try await setup()
        let hints = CleanupHints()
        hints.refresh(root: s.repository, signature: "1", client: s.fixture.environment.client)
        #expect(hints.isScanning)
        await hints.waitUntilIdle()
        #expect(!hints.isScanning)
        #expect(hints.base == "main")

        let done = try #require(hints.branch("refs/heads/done"))
        #expect(done.verdict == .safe)
        #expect(done.showsMergedBadge)
        #expect(hints.branch("refs/heads/wip")?.showsMergedBadge == false)
        // 当前分支与主工作树保留，不标。
        #expect(hints.branch("refs/heads/main")?.showsMergedBadge == false)
        #expect(hints.worktree(s.repository.path)?.showsMergedBadge == false)

        let linked = try #require(hints.worktree(s.worktree.path))
        #expect(linked.verdict == .safe)
        let dirty = try #require(hints.worktree(s.dirty.path))
        #expect(dirty.verdict == .review)
        #expect(dirty.isLanded)
        #expect(dirty.showsMergedBadge)
        // done、parked、project-wt 能直接清。
        #expect(hints.safeCount >= 3)
        #expect(CleanupMergedBadge.help(done, base: hints.base).contains("main"))
    }

    @Test("指纹没变：refs 刷新不重扫；页面重新出现时结论还新鲜也不重扫；指纹变了重扫")
    func rescanOnlyWhenNeeded() async throws {
        let s = try await setup()
        let client = s.fixture.environment.client
        let hints = CleanupHints()
        hints.refresh(root: s.repository, signature: "1", client: client)
        await hints.waitUntilIdle()

        hints.refresh(root: s.repository, signature: "1", client: client)
        #expect(!hints.isScanning)
        hints.refresh(root: s.repository, signature: "1", client: client, maxAge: CleanupHints.freshness)
        #expect(!hints.isScanning)
        hints.refresh(root: s.repository, signature: "1", client: client, maxAge: .zero)
        #expect(hints.isScanning)
        await hints.waitUntilIdle()

        try await s.fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "wip", in: s.repository)
        hints.refresh(root: s.repository, signature: "2", client: client)
        #expect(hints.isScanning)
        await hints.waitUntilIdle()
        #expect(hints.branch("refs/heads/wip")?.showsMergedBadge == true)

        hints.reset()
        #expect(hints.branches.isEmpty && hints.safeCount == 0)
    }

    @Test("签名按分支 tip 与工作树 HEAD 算")
    func signature() {
        let branch = GitBranch(refName: "refs/heads/a", name: "a", kind: .local, sha: "1", isHead: false, upstream: nil,
                               tracking: .none, committerDate: nil, authorName: "", subject: "")
        var moved = branch
        moved.sha = "2"
        #expect(CleanupHints.signature(branches: [branch], worktrees: []) != CleanupHints.signature(branches: [moved], worktrees: []))
    }
}
