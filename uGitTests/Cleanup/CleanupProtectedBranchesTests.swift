import Foundation
import GitKit
import Testing
@testable import uGit

/// main / master / dev / develop 永远不清理（`CleanupScanService.alwaysProtectedBranches`）：本地、各 remote 上的同名分支、
/// 检出它们的工作树都保留，不管基准是自动定的还是用户选的；已经按默认分支保护的不重复记原因（docs/branch-cleanup.md §2）。
@Suite("清理：永远保留的分支")
@MainActor
struct CleanupProtectedBranchesTests {
    /// 主分支 main；dev、master、feature 都指向 main（已合并），develop 检出在一个 linked worktree 里；
    /// origin 上推了 main、dev、develop、feature。
    private func makeRepository(_ fixture: UIFixture) async throws -> (repo: URL, worktree: URL) {
        let repo = try await fixture.makeRepository("project")
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: repo)
        for name in ["dev", "master", "feature"] { try await fixture.git("branch", name, in: repo) }
        let worktree = fixture.scratch.appendingPathComponent("project-develop", isDirectory: true)
        try await fixture.git("worktree", "add", "--quiet", "-b", "develop", worktree.path, "main", in: repo)
        let origin = try fixture.makeDirectory("project-origin.git")
        try await fixture.git("init", "--quiet", "--bare", in: origin)
        try await fixture.git("remote", "add", "origin", origin.path, in: repo)
        for name in ["main", "dev", "develop", "feature"] { try await fixture.git("push", "--quiet", "origin", name, in: repo) }
        return (repo, worktree)
    }

    private func scan(_ fixture: UIFixture, _ repo: URL, _ configure: (inout CleanupScanService.Options) -> Void = { _ in })
        async -> CleanupScanService.Report {
        var options = CleanupScanService.Options(includeRemoteBranches: true)
        configure(&options)
        return await CleanupScanService.scan(CleanupScanService.Target(path: repo.path, title: repo.lastPathComponent),
                                             options: options, client: fixture.environment.client, fetch: CleanupScanService.noFetch)
    }

    private func item(_ report: CleanupScanService.Report, _ name: String) throws -> GitBranchCleanupItem {
        try #require(report.scan?.branches.first { $0.branch.displayName == name }, "\(name)")
    }

    @Test("只认这四个名字（窗口与命令行同一份）")
    func names() {
        #expect(CleanupScanService.alwaysProtectedBranches == ["main", "master", "dev", "develop"])
    }

    @Test("基准是 main：dev / master / develop 与 origin 上的同名分支都保留（受保护的分支），检出 develop 的工作树也保留；main 只记默认分支")
    func automaticBase() async throws {
        let fixture = try UIFixture()
        let (repo, worktree) = try await makeRepository(fixture)
        let report = await scan(fixture, repo)
        #expect(report.scan?.base == "origin/main")

        for name in ["dev", "master", "develop", "origin/dev", "origin/develop"] {
            let branch = try item(report, name)
            #expect(branch.verdict == .keep, "\(name)")
            #expect(branch.reasons.first == .protectedPattern, "\(name)")
            #expect(!branch.reasons.contains(.protectedDefault), "\(name)")
        }
        for name in ["main", "origin/main"] {
            let reasons = try item(report, name).reasons
            #expect(reasons.filter { $0 == .protectedDefault || $0 == .protectedPattern } == [.protectedDefault], "\(name)")
        }
        // 对照：别的已合并分支照常可清理。
        #expect(try item(report, "feature").verdict == .safe)
        #expect(try item(report, "origin/feature").verdict == .safe)

        let developTree = try #require(report.scan?.worktrees.first { GitClient.canonicalPath($0.worktree.path) == GitClient.canonicalPath(worktree.path) })
        #expect(developTree.verdict == .keep)
        #expect(developTree.reasons.contains(.protectedPattern))

        // 命令行的 JSON 是同一份结论。
        let snapshot = ControlCleanup.snapshot(report)
        let dev = try #require(snapshot.items.first { $0.id == "branch:refs/remotes/origin/dev" })
        #expect(dev.verdict == "keep")
        #expect(dev.reasons.first == "protected_pattern")
    }

    @Test("用户另选了基准（feature）：main、dev、master、develop 照样保留，各只一个保护原因")
    func chosenBase() async throws {
        let fixture = try UIFixture()
        let (repo, _) = try await makeRepository(fixture)
        let key = RepositoryAccess.normalized(repo.path)
        let chosen = await scan(fixture, repo) { $0.baseOverrides = [key: "origin/feature"] }
        #expect(chosen.scan?.base == "origin/feature")
        #expect(chosen.baseSource == .chosen)
        for name in ["main", "master", "dev", "develop", "origin/main", "origin/dev", "origin/develop"] {
            let branch = try item(chosen, name)
            #expect(branch.verdict == .keep, "\(name)")
            let protections = branch.reasons.filter { $0 == .protectedDefault || $0 == .protectedPattern }
            #expect(protections.count == 1, "\(name): \(branch.reasons)")
        }
        // main 是自动认出的默认分支（按默认分支保护），dev 只是名字在表里。
        #expect(try item(chosen, "main").reasons.contains(.protectedDefault))  // main 检出着，第一条是「当前分支」
        #expect(try item(chosen, "dev").reasons.first == .protectedPattern)

        // --base dev：dev 是基准（默认分支保护），不再另记受保护的分支。
        let explicit = await scan(fixture, repo) { $0.base = "dev" }
        #expect(try item(explicit, "dev").reasons.filter { $0 == .protectedDefault || $0 == .protectedPattern } == [.protectedDefault])
        #expect(try item(explicit, "master").reasons.first == .protectedPattern)
    }

    @Test("窗口：这些分支不能勾，默认也不勾")
    func windowCannotSelect() async throws {
        let fixture = try UIFixture()
        let (repo, worktree) = try await makeRepository(fixture)
        _ = await fixture.library.add([repo])
        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil,
                                 store: nil, center: CleanupCenter())
        model.setIncludeRemote(true)
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: .seconds(15))
        while !(model.hasScanned && !model.isScanning), clock.now < deadline { try? await Task.sleep(for: .milliseconds(20)) }

        let protected = model.allRows.filter { row in
            if row.item.kind == "worktree" { return GitClient.canonicalPath(row.item.path ?? "") == GitClient.canonicalPath(worktree.path) }
            return ["main", "master", "dev", "develop", "origin/main", "origin/dev", "origin/develop"].contains(row.item.name)
        }
        #expect(protected.count == 8)
        for row in protected {
            #expect(row.verdict == .keep, "\(row.item.name)")
            #expect(!model.isSelectable(row), "\(row.item.name)")
            #expect(!model.selection.contains(row.id), "\(row.item.name)")
            model.toggle(row)
            #expect(!model.selection.contains(row.id), "\(row.item.name)")
        }
        #expect(model.allRows.contains { $0.item.name == "feature" && model.selection.contains($0.id) })
    }
}
