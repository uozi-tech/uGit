import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// 真实 git 下的清理扫描：每种合并方式、工作树状态各一个场景（docs/branch-cleanup.md §2）。
@Suite("清理扫描（集成）")
struct GitCleanupIntegrationTests {
    /// main 上有一个五行的文件，后续场景在它上面分叉。
    private func makeRepository() async throws -> TemporaryRepository {
        let repo = try await TemporaryRepository.make()
        try repo.write("lines.txt", "one\ntwo\nthree\nfour\nfive\n")
        try repo.write(".gitignore", "node_modules/\n")
        _ = try await repo.commitAll("base")
        return repo
    }

    private func scan(_ repo: TemporaryRepository, base: String = "main", _ configure: (inout GitCleanupPolicy) -> Void = { _ in }) async throws -> GitCleanupScan {
        var policy = GitCleanupPolicy(base: base, defaultBranch: "main", now: Date(timeIntervalSince1970: 1_900_000_000))
        configure(&policy)
        return try await repo.client.cleanupScan(policy: policy, in: repo.url)
    }

    private func branch(_ scan: GitCleanupScan, _ name: String) throws -> GitBranchCleanupItem {
        try #require(scan.branches.first { $0.branch.displayName == name })
    }

    private func worktree(_ scan: GitCleanupScan, _ path: URL) throws -> GitWorktreeCleanupItem {
        try #require(scan.worktrees.first { GitClient.canonicalPath($0.worktree.path) == GitClient.canonicalPath(path.path) })
    }

    /// 在 `name` 分支上提交一次（从 main 分出），回到 main。
    private func commitOnBranch(_ repo: TemporaryRepository, _ name: String, file: String, contents: String) async throws {
        try await repo.createBranch(name, checkout: true)
        try repo.write(file, contents)
        _ = try await repo.commitAll("\(name) change")
        try await repo.checkout("main")
    }

    @Test("普通合并 → merged_ancestor；main 本身受保护且是当前 HEAD")
    func mergedAncestor() async throws {
        let repo = try await makeRepository()
        try await commitOnBranch(repo, "feature", file: "feature.txt", contents: "f\n")
        try await repo.git(["merge", "--no-ff", "--no-edit", "feature"], options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))

        let result = try await scan(repo)
        #expect(try branch(result, "feature").verdict == .safe)
        #expect(try branch(result, "feature").reasons == [.mergedAncestor])
        let main = try branch(result, "main")
        #expect(main.verdict == .keep)
        #expect(main.reasons.first == .currentHead)
        #expect(main.reasons.contains(.protectedDefault))
    }

    @Test("拣选到 main（patch-id 相同）→ patch_equivalent")
    func patchEquivalent() async throws {
        let repo = try await makeRepository()
        try await commitOnBranch(repo, "picked", file: "picked.txt", contents: "p\n")
        try repo.write("other.txt", "main moved on\n")
        _ = try await repo.commitAll("main 1")
        try await repo.git(["cherry-pick", "picked"], options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))

        let item = try branch(try await scan(repo), "picked")
        #expect(item.landing == .patchEquivalent)
        #expect(item.verdict == .safe)
    }

    @Test("压缩合并 → content_in_base")
    func squashMerge() async throws {
        let repo = try await makeRepository()
        try await repo.createBranch("squashed", checkout: true)
        try repo.write("s.txt", "one\n")
        _ = try await repo.commitAll("s1")
        try repo.write("s.txt", "one\ntwo\n")
        _ = try await repo.commitAll("s2")
        try await repo.checkout("main")
        try await repo.git("merge", "--squash", "squashed")
        _ = try await repo.commit("squash squashed")

        let item = try branch(try await scan(repo), "squashed")
        #expect(item.landing == .contentInBase)
        #expect(item.verdict == .safe)
    }

    @Test("拣选时上下文变了（patch-id 对不上）→ 仍认出 content_in_base")
    func cherryPickWithChangedContext() async throws {
        let repo = try await makeRepository()
        try await commitOnBranch(repo, "context", file: "lines.txt", contents: "one\ntwo\nTHREE\nfour\nfive\n")
        // main 先改了第一行（在第三行补丁的上下文里，但不与它相邻），再手工做同样的改动。
        try repo.write("lines.txt", "ONE\ntwo\nthree\nfour\nfive\n")
        _ = try await repo.commitAll("main edits context")
        try repo.write("lines.txt", "ONE\ntwo\nTHREE\nfour\nfive\n")
        _ = try await repo.commitAll("same change by hand")

        let item = try branch(try await scan(repo), "context")
        #expect(item.landing == .contentInBase)
        #expect(GitCleanupScanner.parseCherry(try await repo.git("cherry", "main", "context")).unique.count == 1)
    }

    @Test("有独有提交 → 保留，列出提交；不改工作区和 HEAD")
    func uniqueCommits() async throws {
        let repo = try await makeRepository()
        try await commitOnBranch(repo, "wip", file: "wip.txt", contents: "w\n")
        let sha = try await repo.git("rev-parse", "wip")
        try repo.write("dirty.txt", "x\n")
        let before = try await repo.client.status(in: repo.url)

        let item = try branch(try await scan(repo), "wip")
        #expect(item.landing == .unique(commits: [sha], count: 1))
        #expect(item.verdict == .keep)
        #expect(try await repo.client.status(in: repo.url) == before)
        #expect(try await repo.client.currentBranch(in: repo.url) == "main")
        // 不存在的提交让整条 log 失败（调用方 `try?` 退回无标题）。
        await #expect(throws: GitError.self) {
            try await repo.client.commitSubjects([sha, "0000000000000000000000000000000000000000"], in: repo.url)
        }
        #expect(try await repo.client.commitSubjects([sha], in: repo.url) == [sha: "wip change"])
        #expect(try await repo.client.commitSubjects([], in: repo.url).isEmpty)
    }

    @Test("上游已删且有独有提交 → 需确认；远端分支按需列出，origin/main 受保护")
    func upstreamGoneAndRemotes() async throws {
        let repo = try await makeRepository()
        let origin = try await repo.addOriginAndPush()
        try await commitOnBranch(repo, "gone", file: "g.txt", contents: "g\n")
        try await commitOnBranch(repo, "shipped", file: "s.txt", contents: "s\n")
        try await repo.git("merge", "--no-edit", "shipped")
        try await repo.git("push", "--quiet", "origin", "main", "shipped")
        try await repo.git("push", "--quiet", "--set-upstream", "origin", "gone")
        try await repo.git("push", "--quiet", "origin", "--delete", "gone")
        try await repo.git("fetch", "--quiet", "--prune")

        let result = try await scan(repo, base: "origin/main") { $0.includeRemoteBranches = true }
        let gone = try branch(result, "gone")
        #expect(gone.verdict == .review)
        #expect(gone.reasons == [.uniqueCommits, .upstreamGone])
        #expect(try branch(result, "origin/shipped").verdict == .safe)
        #expect(try branch(result, "origin/main").verdict == .keep)

        let localOnly = try await scan(repo, base: "origin/main")
        #expect(!localOnly.branches.contains { $0.branch.isRemote })
        _ = origin
    }

    @Test("无共同祖先 → orphan_history，需确认")
    func orphanHistory() async throws {
        let repo = try await makeRepository()
        try await repo.git("switch", "--quiet", "--orphan", "_split_lib")
        try repo.write("lib.txt", "lib\n")
        _ = try await repo.commitAll("split")
        try await repo.checkout("main")

        let item = try branch(try await scan(repo), "_split_lib")
        #expect(item.landing == .orphan)
        #expect(item.verdict == .review)
    }

    @Test("托管信号：open PR 保留，PR 已合并且 head 相同可清理；受保护模式保留")
    func hostingAndPatterns() async throws {
        let repo = try await makeRepository()
        try await commitOnBranch(repo, "agent/deps/x", file: "d.txt", contents: "d\n")
        try await commitOnBranch(repo, "pr-done", file: "p.txt", contents: "p\n")
        try await commitOnBranch(repo, "release/1.0", file: "r.txt", contents: "r\n")
        try await repo.git("merge", "--no-edit", "release/1.0")
        let prHead = try await repo.git("rev-parse", "pr-done")

        let result = try await scan(repo) {
            $0.protectedBranchPatterns = ["release/*"]
            $0.hosting = ["agent/deps/x": .init(hasOpenPullRequest: true), "pr-done": .init(mergedPullRequestHead: prHead)]
        }
        #expect(try branch(result, "agent/deps/x").reasons.first == .openPullRequest)
        #expect(try branch(result, "pr-done").reasons == [.pullRequestMerged])
        #expect(try branch(result, "pr-done").verdict == .safe)
        #expect(try branch(result, "release/1.0").reasons == [.protectedPattern, .mergedAncestor])
    }

    @Test("工作树：已合并且干净 → 可清理，分支跟着可清理；只有 ignored → ignored_only")
    func cleanAndIgnoredWorktrees() async throws {
        let repo = try await makeRepository()
        try await commitOnBranch(repo, "done", file: "done.txt", contents: "d\n")
        try await repo.git("merge", "--no-edit", "done")
        let clean = repo.root.appendingPathComponent("wt-clean")
        try await repo.git("worktree", "add", "--quiet", clean.path, "done")
        let ignored = repo.root.appendingPathComponent("wt-ignored")
        try await repo.git("worktree", "add", "--quiet", "--detach", ignored.path, "main")
        try FileManager.default.createDirectory(at: ignored.appendingPathComponent("node_modules/pkg"), withIntermediateDirectories: true)
        try Data("x".utf8).write(to: ignored.appendingPathComponent("node_modules/pkg/index.js"))

        let result = try await scan(repo)
        let cleanItem = try worktree(result, clean)
        #expect(cleanItem.verdict == .safe)
        #expect(cleanItem.files?.landing == .clean)
        let branchItem = try branch(result, "done")
        #expect(branchItem.verdict == .safe)
        #expect(branchItem.reasons == [.mergedAncestor, .checkedOut])
        #expect(branchItem.checkedOutWorktree.map(GitClient.canonicalPath) == GitClient.canonicalPath(clean.path))

        let ignoredItem = try worktree(result, ignored)
        #expect(ignoredItem.verdict == .safe)
        #expect(ignoredItem.reasons == [.mergedAncestor, .ignoredOnly])
        #expect(ignoredItem.files?.ignored == ["node_modules/"])
        #expect(try worktree(result, repo.url).reasons == [.mainWorktree])
    }

    @Test("工作树的未提交改动：内容已在 main → 已落地；否则未落地需确认，分支也跟着需确认")
    func uncommittedChanges() async throws {
        let repo = try await makeRepository()
        try await repo.createBranch("landed")
        try await repo.createBranch("unlanded")
        let landedURL = repo.root.appendingPathComponent("wt-landed")
        let unlandedURL = repo.root.appendingPathComponent("wt-unlanded")
        try await repo.git("worktree", "add", "--quiet", landedURL.path, "landed")
        try await repo.git("worktree", "add", "--quiet", unlandedURL.path, "unlanded")

        // main 之后改了 lines.txt 的第三行并加了 new.txt；landed 工作树里留着同样的未提交改动。
        try repo.write("lines.txt", "one\ntwo\nTHREE\nfour\nfive\n")
        try repo.write("new.txt", "new\n")
        _ = try await repo.commitAll("main lands the work")
        try Data("one\ntwo\nTHREE\nfour\nfive\n".utf8).write(to: landedURL.appendingPathComponent("lines.txt"))
        try Data("new\n".utf8).write(to: landedURL.appendingPathComponent("new.txt"))
        try Data("one\ntwo\nthree\nFOUR\nfive\n".utf8).write(to: unlandedURL.appendingPathComponent("lines.txt"))

        let result = try await scan(repo)
        let landed = try worktree(result, landedURL)
        #expect(landed.files?.landing == .landed)
        #expect(landed.files?.trackedChanges == ["lines.txt"])
        #expect(landed.files?.untracked == ["new.txt"])
        #expect(landed.verdict == .safe)
        #expect(landed.reasons == [.mergedAncestor, .uncommittedLanded])

        let unlanded = try worktree(result, unlandedURL)
        #expect(unlanded.files?.landing == .unlanded)
        #expect(unlanded.verdict == .review)
        #expect(try branch(result, "unlanded").verdict == .review)

        // 未跟踪文件内容和 main 不同也算未落地。
        try Data("different\n".utf8).write(to: landedURL.appendingPathComponent("new.txt"))
        #expect(try await repo.client.worktreeFiles(at: landedURL, base: "main").landing == .unlanded)
    }

    @Test("失效、锁定、正在用的工作树；指纹随状态变化")
    func prunableLockedInUse() async throws {
        let repo = try await makeRepository()
        let gone = repo.root.appendingPathComponent("wt-gone")
        let locked = repo.root.appendingPathComponent("wt-locked")
        let busy = repo.root.appendingPathComponent("wt-busy")
        try await repo.git("worktree", "add", "--quiet", "-b", "gone", gone.path)
        try await repo.git("worktree", "add", "--quiet", "-b", "locked", locked.path)
        try await repo.git("worktree", "add", "--quiet", "-b", "busy", busy.path)
        try await repo.git("worktree", "lock", locked.path)
        try FileManager.default.removeItem(at: gone)

        let result = try await scan(repo) { $0.inUsePaths = [busy.appendingPathComponent("sub").path] }
        #expect(try worktree(result, gone).reasons == [.prunable])
        #expect(try worktree(result, locked).reasons == [.locked])
        #expect(try worktree(result, busy).reasons == [.inUse])
        #expect(try branch(result, "busy").verdict == .keep)
        #expect(try branch(result, "locked").verdict == .keep)

        // 同样的状态指纹不变；工作区一改就变（执行前复核靠它）。
        let busyToken = try worktree(try await scan(repo), busy).token
        #expect(try worktree(try await scan(repo), busy).token == busyToken)
        try Data("edit\n".utf8).write(to: busy.appendingPathComponent("lines.txt"))
        let after = try worktree(try await scan(repo), busy)
        #expect(after.token != busyToken)
        #expect(after.files?.landing == .unlanded)
    }

    @Test("base 解析不了时抛错")
    func badBase() async throws {
        let repo = try await makeRepository()
        await #expect(throws: GitError.self) { try await scan(repo, base: "nope") }
        await #expect(throws: GitError.self) { try await scan(repo, base: "--all") }
    }

    @Test("孤儿目录：约定目录里没登记的子目录按内容分类，已登记的工作树、别的仓库、正在用的分别处理")
    func orphanDirectories() async throws {
        let repo = try await makeRepository()
        let container = repo.fileURL(".claude/worktrees")
        let manager = FileManager.default
        try manager.createDirectory(at: container, withIntermediateDirectories: true)
        // 登记过的工作树：不算孤儿
        try await repo.git("worktree", "add", "--quiet", "--detach", container.appendingPathComponent("live").path, "main")
        // 空目录（只有 .DS_Store）
        try manager.createDirectory(at: container.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try "x".write(to: container.appendingPathComponent("empty/.DS_Store"), atomically: true, encoding: .utf8)
        // 残留文件
        try manager.createDirectory(at: container.appendingPathComponent("leftover"), withIntermediateDirectories: true)
        try "notes".write(to: container.appendingPathComponent("leftover/notes.md"), atomically: true, encoding: .utf8)
        // 记录被 prune 掉的检出
        try await repo.git("worktree", "add", "--quiet", "--detach", container.appendingPathComponent("stale").path, "main")
        try await repo.git("worktree", "lock", container.appendingPathComponent("stale").path)
        try manager.removeItem(at: repo.url.appendingPathComponent(".git/worktrees/stale"))
        // 别的仓库
        try await repo.git("init", "--quiet", container.appendingPathComponent("other").path)
        // 文件（不是目录）不算
        try "f".write(to: container.appendingPathComponent("file.txt"), atomically: true, encoding: .utf8)

        let result = try await scan(repo) { $0.inUsePaths = [container.appendingPathComponent("leftover/sub").path] }
        let byName = Dictionary(uniqueKeysWithValues: result.directories.map { (URL(fileURLWithPath: $0.path).lastPathComponent, $0) })
        #expect(Set(byName.keys) == ["empty", "leftover", "stale", "other"])
        #expect(byName["empty"]?.kind == .empty)
        #expect(byName["empty"]?.verdict == .safe)
        #expect(byName["leftover"]?.kind == .leftover)
        #expect(byName["leftover"]?.reasons == [.orphanDirectory, .inUse])
        #expect(byName["stale"]?.kind == .staleCheckout)
        #expect(byName["stale"]?.verdict == .review)
        #expect(byName["other"]?.kind == .otherRepository)
        #expect(byName["other"]?.verdict == .keep)

        let again = try await scan(repo) { $0.inUsePaths = [container.appendingPathComponent("leftover/sub").path] }
        #expect(again.directories.map(\.token) == result.directories.map(\.token))
        try "more".write(to: container.appendingPathComponent("leftover/more.md"), atomically: true, encoding: .utf8)
        let changed = try await scan(repo)
        #expect(changed.directories.first { $0.path.hasSuffix("/leftover") }?.token != byName["leftover"]?.token)

        let none = try await scan(repo) { $0.orphanDirectoryContainers = [] }
        #expect(none.directories.isEmpty)
    }
}
