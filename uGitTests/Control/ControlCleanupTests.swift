import Foundation
import GitKit
import Testing
import UControlKit
@testable import uGit

/// `cleanup-scan`：扫哪些仓库、基准怎么定、调用方目录受保护、fetch、响应结构（docs/branch-cleanup.md §5）。
/// 判定规则本身的场景在 GitKit 的 `GitCleanupIntegrationTests`。
@Suite("命令行 cleanup-scan")
@MainActor
struct ControlCleanupTests {
    /// 仓库里：`done` 已合并进 main，`wip` 有独有提交，`wt` 是一个干净的 linked worktree（分支 `parked`）。
    private func prepare(_ harness: ControlHarness) async throws -> URL {
        let fixture = harness.fixture
        let repo = harness.repository
        try await fixture.git("switch", "--quiet", "-c", "done", in: repo)
        try await fixture.commit(["done.txt": "d\n"], message: "done change", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        try await fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "done", in: repo)
        try await fixture.git("switch", "--quiet", "-c", "wip", in: repo)
        try await fixture.commit(["wip.txt": "w\n"], message: "wip change", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        let worktree = fixture.scratch.appendingPathComponent("project-wt", isDirectory: true)
        try await fixture.git("worktree", "add", "--quiet", "-b", "parked", worktree.path, in: repo)
        return worktree
    }

    private func item(_ repository: ControlCleanupRepository, _ id: String) throws -> ControlCleanupItem {
        try #require(repository.items.first { $0.id == id })
    }

    private func worktreeItem(_ repository: ControlCleanupRepository, _ url: URL) throws -> ControlCleanupItem {
        try #require(repository.items.first { $0.kind == "worktree" && RepositoryAccess.normalized($0.path ?? "") == RepositoryAccess.normalized(url.path) })
    }

    @Test("扫当前仓库：基准是本地 main，各项结论、原因码、独有提交的标题")
    func scanRepository() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        let worktree = try await prepare(harness)

        let response = await harness.send(ControlRequest(id: "1", action: .cleanupScan, repository: harness.path))
        #expect(response.ok, "\(response.message)")
        let report = try #require(response.cleanup)
        #expect(report.repositories.count == 1)
        let repository = try #require(report.repositories.first)
        #expect(repository.base == "main")
        #expect(repository.defaultBranch == "main")
        #expect(repository.fetch == "skipped")
        #expect(repository.error == nil)

        #expect(try item(repository, "branch:refs/heads/done").verdict == "safe")
        #expect(try item(repository, "branch:refs/heads/done").reasons == ["merged_ancestor"])
        let wip = try item(repository, "branch:refs/heads/wip")
        #expect(wip.verdict == "keep")
        #expect(wip.uniqueCommitCount == 1)
        #expect(wip.uniqueCommits?.first?.subject == "wip change")
        #expect(try item(repository, "branch:refs/heads/main").reasons.first == "current_head")

        let linked = try worktreeItem(repository, worktree)
        #expect(linked.verdict == "safe")
        #expect(linked.branch == "parked")
        #expect(linked.changes?.landing == "clean")
        #expect(try item(repository, "branch:refs/heads/parked").reasons == ["merged_ancestor", "checked_out"])
        #expect(try worktreeItem(repository, harness.repository).reasons == ["main_worktree"])

        #expect(report.totals.safe + report.totals.review + report.totals.keep == repository.items.count)
        #expect(response.message.contains("可清理 \(report.totals.safe) 项"))
    }

    @Test("sizes：能清的工作树带 sizeBytes，保留项不量；totals 给可释放的合计")
    func sizes() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        let worktree = try await prepare(harness)
        let exclude = harness.repository.appendingPathComponent(".git/info/exclude")
        try FileManager.default.createDirectory(at: exclude.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "build.bin\n".write(to: exclude, atomically: true, encoding: .utf8)
        try Data(count: 100_000).write(to: worktree.appendingPathComponent("build.bin"))

        let plain = await harness.send(ControlRequest(id: "1", action: .cleanupScan, repository: harness.path))
        #expect(try #require(plain.cleanup).totals.reclaimableBytes == nil)
        #expect(try worktreeItem(try #require(plain.cleanup?.repositories.first), worktree).sizeBytes == nil)

        let response = await harness.send(ControlRequest(id: "2", action: .cleanupScan, repository: harness.path, sizes: true))
        #expect(response.ok, "\(response.message)")
        let report = try #require(response.cleanup)
        let repository = try #require(report.repositories.first)
        let linked = try worktreeItem(repository, worktree)
        let size = try #require(linked.sizeBytes)
        #expect(size >= 100_000)
        #expect(try worktreeItem(repository, harness.repository).sizeBytes == nil)
        #expect(report.totals.reclaimableBytes == size)
        #expect(response.message.contains("可释放约"))
    }

    @Test("调用方当前目录所在的工作树保留，它检出的分支也保留")
    func callerDirectoryIsProtected() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        let worktree = try await prepare(harness)
        let sub = worktree.appendingPathComponent("nested")
        let response = await harness.send(ControlRequest(id: "1", action: .cleanupScan, repository: harness.path, cwd: sub.path))
        let repository = try #require(response.cleanup?.repositories.first)
        #expect(try worktreeItem(repository, worktree).reasons == ["in_use"])
        #expect(try item(repository, "branch:refs/heads/parked").verdict == "keep")
    }

    @Test("--all：同一个仓库的主工作树和 linked worktree 都在库里时只扫一次，从主工作树扫")
    func allDeduplicatesWorktrees() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        let worktree = try await prepare(harness)
        _ = await harness.fixture.library.add([worktree])
        #expect(harness.fixture.library.items.count == 2)

        let all = await harness.send(ControlRequest(id: "1", action: .cleanupScan, all: true))
        #expect(all.cleanup?.repositories.count == 1)
        #expect(all.cleanup?.repositories.first.map { RepositoryAccess.normalized($0.path) } == RepositoryAccess.normalized(harness.path))

        // 经 linked worktree 指过去也是扫整个仓库。
        let viaWorktree = await harness.send(ControlRequest(id: "2", action: .cleanupScan, repository: worktree.path))
        #expect(viaWorktree.cleanup?.repositories.first.map { RepositoryAccess.normalized($0.path) } == RepositoryAccess.normalized(harness.path))
        #expect(viaWorktree.cleanup?.repositories.first?.items.contains { $0.id == "branch:refs/heads/wip" } == true)
    }

    @Test("--fetch：有 remote 时先 fetch，基准改用 origin/main；远端分支按需列出")
    func fetchAndRemotes() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        _ = try await prepare(harness)
        let origin = try harness.fixture.makeDirectory("origin.git")
        try await harness.fixture.git("init", "--quiet", "--bare", "--initial-branch=main", in: origin)
        try await harness.git("remote", "add", "origin", origin.path)
        try await harness.git("push", "--quiet", "origin", "main", "done")

        let response = await harness.send(ControlRequest(id: "1", action: .cleanupScan, repository: harness.path, fetch: true, includeRemote: true))
        let repository = try #require(response.cleanup?.repositories.first)
        #expect(repository.fetch == "fetched")
        #expect(repository.base == "origin/main")
        #expect(try item(repository, "branch:refs/remotes/origin/done").verdict == "safe")
        #expect(try item(repository, "branch:refs/remotes/origin/main").reasons.contains("protected_default"))

        let localOnly = await harness.send(ControlRequest(id: "2", action: .cleanupScan, repository: harness.path))
        #expect(localOnly.cleanup?.repositories.first?.items.contains { $0.kind == "remote_branch" } == false)
    }

    @Test("找不到默认分支（候选不止一个）：仓库报错但请求成功，给出 errorCode 与候选；--base 指定后照常扫")
    func missingDefaultBranch() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        try await harness.git("branch", "-m", "main", "trunk")
        // 只有一个分支时直接用它（见 CleanupBaseTests）；两个分支就定不下来了。
        try await harness.git("branch", "side")
        let response = await harness.send(ControlRequest(id: "1", action: .cleanupScan, repository: harness.path))
        #expect(response.ok)
        let repository = try #require(response.cleanup?.repositories.first)
        #expect(repository.error?.contains("--base") == true)
        #expect(repository.errorCode == "base_unresolved")
        #expect(Set(repository.baseCandidates ?? []) == ["trunk", "side"])
        #expect(repository.items.isEmpty)
        #expect(response.message.contains("1 个仓库扫描失败"))

        let explicit = await harness.send(ControlRequest(id: "2", action: .cleanupScan, repository: harness.path, base: "trunk"))
        let scanned = try #require(explicit.cleanup?.repositories.first)
        #expect(scanned.error == nil)
        #expect(scanned.errorCode == nil)
        #expect(scanned.baseSource == "explicit")
        #expect(try item(scanned, "branch:refs/heads/trunk").reasons.contains("protected_default"))
    }

    @Test("main / master / dev / develop 永远保留：scan 给 keep + protected_pattern，apply 拒绝删")
    func alwaysProtectedBranches() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        _ = try await prepare(harness)
        for name in ["dev", "develop", "master"] { try await harness.git("branch", name) }

        let response = await harness.send(ControlRequest(id: "1", action: .cleanupScan, repository: harness.path))
        let repository = try #require(response.cleanup?.repositories.first)
        #expect(repository.base == "main")
        for name in ["dev", "develop", "master"] {
            let branch = try item(repository, "branch:refs/heads/\(name)")
            #expect(branch.verdict == "keep", "\(name)")
            #expect(Array(branch.reasons.prefix(2)) == ["protected_pattern", "merged_ancestor"], "\(name)")
        }
        #expect(try item(repository, "branch:refs/heads/main").reasons.contains("protected_pattern") == false)
        #expect(try item(repository, "branch:refs/heads/done").verdict == "safe")

        let dev = try item(repository, "branch:refs/heads/dev")
        let apply = await harness.send(ControlRequest(
            id: "2", action: .cleanupApply, repository: harness.path, timeout: 30,
            cleanupItems: [ControlCleanupSelection(repository: repository.path, base: repository.base, id: dev.id, token: dev.token)]))
        #expect(apply.code == "nothing")
        #expect(apply.cleanupApply?.results.first?.status == "refused")
        #expect(try await harness.git("branch", "--list", "dev").contains("dev"))
    }

    @Test("--all 里有文件夹已经不在了的仓库：errorCode 是 directory_missing，不算扫描失败，别的仓库照扫")
    func missingDirectory() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        let ghost = try await harness.fixture.makeRepository("ghost")
        try await harness.fixture.commit(["README.md": "g\n"], message: "init", in: ghost)
        _ = await harness.fixture.library.add([ghost])
        try FileManager.default.removeItem(at: ghost)

        let response = await harness.send(ControlRequest(id: "1", action: .cleanupScan, all: true))
        #expect(response.ok, "\(response.message)")
        let repositories = try #require(response.cleanup?.repositories)
        #expect(repositories.count == 2)
        let missing = try #require(repositories.first { RepositoryAccess.normalized($0.path) == RepositoryAccess.normalized(ghost.path) })
        #expect(missing.errorCode == "directory_missing")
        #expect(missing.error?.contains("找不到这个文件夹") == true)
        #expect(missing.items.isEmpty)
        let scanned = try #require(repositories.first { RepositoryAccess.normalized($0.path) == RepositoryAccess.normalized(harness.path) })
        #expect(scanned.error == nil)
        #expect(!scanned.items.isEmpty)
        #expect(ControlCleanup.failureCount(repositories) == 0)
        #expect(!response.message.contains("扫描失败"))
        #expect(response.message.contains("1 个仓库的文件夹已经不在了"))
    }

    @Test("清理窗口里给仓库选的基准：没带 --base 时命令行也用它")
    func windowChoiceIsUsed() async throws {
        let harness = try await ControlHarness()
        harness.enable()
        try await harness.git("branch", "-m", "main", "trunk")
        try await harness.git("branch", "side")
        CleanupBaseChoices.shared.set("trunk", for: harness.path)
        defer { CleanupBaseChoices.shared.set(nil, for: harness.path) }
        let response = await harness.send(ControlRequest(id: "1", action: .cleanupScan, repository: harness.path))
        let repository = try #require(response.cleanup?.repositories.first)
        #expect(repository.base == "trunk")
        #expect(repository.baseSource == "chosen")
        #expect(repository.error == nil)
    }

    @Test("扫描对象：按公共 git 目录去重，优先主工作树，保持列表顺序")
    func targets() {
        func item(_ path: String, git: String?, common: String?, alias: String? = nil) -> RepositoryListItem {
            RepositoryListItem(path: path, alias: alias, lastOpenedAt: nil, sortOrder: 0, remoteURL: nil, gitDirectory: git, commonDirectory: common)
        }
        let targets = CleanupScanService.targets(for: [
            item("/r/a-wt", git: "/r/a/.git/worktrees/a-wt", common: "/r/a/.git"),
            item("/r/b", git: "/r/b/.git", common: "/r/b/.git", alias: "Bee"),
            item("/r/a", git: "/r/a/.git", common: "/r/a/.git"),
            item("/r/c-wt", git: "/r/c/.git/worktrees/c-wt", common: "/r/c/.git"),
        ])
        #expect(targets == [
            CleanupScanService.Target(path: "/r/a", title: "a"),
            CleanupScanService.Target(path: "/r/b", title: "Bee"),
            CleanupScanService.Target(path: "/r/c-wt", title: "c-wt"),
        ])
    }
}
