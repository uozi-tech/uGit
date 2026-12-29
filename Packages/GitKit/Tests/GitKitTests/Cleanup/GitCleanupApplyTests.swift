import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// 清理执行原语（docs/branch-cleanup.md §3）在真实 git 下的行为。
@Suite("清理执行原语（集成）")
struct GitCleanupApplyTests {
    private func makeRepository() async throws -> TemporaryRepository {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "one\n")
        try repo.write(".gitignore", "node_modules/\n")
        _ = try await repo.commitAll("base")
        return repo
    }

    @Test("补丁能在干净的检出上原样套回；未跟踪文件逐个列出，忽略的不算")
    func patchAndUntracked() async throws {
        let repo = try await makeRepository()
        let worktree = repo.root.appendingPathComponent("wt")
        try await repo.git("worktree", "add", "--quiet", "--detach", worktree.path, "main")
        try "two\n".write(to: worktree.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("dir/sub"), withIntermediateDirectories: true)
        try "n\n".write(to: worktree.appendingPathComponent("dir/sub/new.txt"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: worktree.appendingPathComponent("node_modules"), withIntermediateDirectories: true)
        try "x".write(to: worktree.appendingPathComponent("node_modules/x.js"), atomically: true, encoding: .utf8)

        let patch = try await repo.client.uncommittedPatch(at: worktree)
        #expect(!patch.isEmpty)
        #expect(try await repo.client.untrackedFiles(at: worktree) == ["dir/sub/new.txt"])

        // 补丁套回主工作树：a.txt 变成 two。
        let patchFile = repo.root.appendingPathComponent("changes.patch")
        try patch.write(to: patchFile)
        try await repo.git("apply", patchFile.path)
        #expect(try repo.read("a.txt") == "two\n")

        let clean = repo.root.appendingPathComponent("wt-clean")
        try await repo.git("worktree", "add", "--quiet", "--detach", clean.path, "main")
        #expect(try await repo.client.uncommittedPatch(at: clean).isEmpty)
        #expect(try await repo.client.untrackedFiles(at: clean).isEmpty)
    }

    @Test("删工作树连同未提交改动；锁住的拒绝")
    func removeWorktree() async throws {
        let repo = try await makeRepository()
        let dirty = repo.root.appendingPathComponent("wt-dirty")
        try await repo.git("worktree", "add", "--quiet", "--detach", dirty.path, "main")
        try "dirty\n".write(to: dirty.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await repo.client.removeWorktreeForCleanup(path: dirty.path, in: repo.url)
        #expect(!FileManager.default.fileExists(atPath: dirty.path))

        let locked = repo.root.appendingPathComponent("wt-locked")
        try await repo.git("worktree", "add", "--quiet", "--detach", locked.path, "main")
        try await repo.git("worktree", "lock", locked.path)
        await #expect(throws: GitError.self) { try await repo.client.removeWorktreeForCleanup(path: locked.path, in: repo.url) }
        #expect(FileManager.default.fileExists(atPath: locked.path))
    }

    @Test("删分支前核对 sha：移动过就不删；删后按 sha 恢复，同名已存在时拒绝")
    func deleteAndRestoreBranch() async throws {
        let repo = try await makeRepository()
        try await repo.createBranch("topic")
        let sha = try await repo.git("rev-parse", "topic").trimmingCharacters(in: .whitespacesAndNewlines)

        await #expect(throws: GitCleanupStale.self) {
            try await repo.client.deleteBranchForCleanup("topic", expecting: String(repeating: "0", count: 40), in: repo.url)
        }
        try await repo.client.deleteBranchForCleanup("topic", expecting: sha, in: repo.url)
        #expect(try await repo.client.branches(in: repo.url).contains { $0.name == "topic" } == false)

        try await repo.client.restoreBranch("topic", at: sha, in: repo.url)
        #expect(try await repo.git("rev-parse", "topic").trimmingCharacters(in: .whitespacesAndNewlines) == sha)
        await #expect(throws: GitError.self) { try await repo.client.restoreBranch("topic", at: sha, in: repo.url) }
        await #expect(throws: GitError.self) {
            try await repo.client.restoreBranch("other", at: String(repeating: "1", count: 40), in: repo.url)
        }
    }

    @Test("孤儿历史打 bundle 后删除，能从 bundle 取回")
    func bundleOrphan() async throws {
        let repo = try await makeRepository()
        try await repo.git("switch", "--quiet", "--orphan", "split")
        try repo.write("s.txt", "s\n")
        let sha = try await repo.commitAll("split root")
        try await repo.checkout("main")

        let bundle = repo.root.appendingPathComponent("split.bundle")
        try await repo.client.createBundle(at: bundle, refs: ["refs/heads/split"], in: repo.url)
        try await repo.client.deleteBranchForCleanup("split", expecting: sha, in: repo.url)
        try await repo.git("fetch", "--quiet", bundle.path, "refs/heads/split:refs/heads/split")
        #expect(try await repo.git("rev-parse", "split").trimmingCharacters(in: .whitespacesAndNewlines) == sha)
    }

    @Test("远端分支：远端仍在扫描时的 sha 才删；删后能推回去；同名分支已指向别的提交时拒绝覆盖")
    func remoteBranch() async throws {
        let repo = try await makeRepository()
        let origin = try await repo.addOriginAndPush()
        defer { origin.cleanup() }
        try await repo.createBranch("topic")
        try await repo.git("push", "--quiet", "origin", "topic")
        let sha = try await repo.git("rev-parse", "topic").trimmingCharacters(in: .whitespacesAndNewlines)

        await #expect(throws: GitError.self) {
            try await repo.client.deleteRemoteBranchForCleanup(remote: "origin", branch: "topic",
                                                               expecting: String(repeating: "0", count: 40), in: repo.url)
        }
        #expect(try await origin.git("rev-parse", "refs/heads/topic").trimmingCharacters(in: .whitespacesAndNewlines) == sha)

        try await repo.client.deleteRemoteBranchForCleanup(remote: "origin", branch: "topic", expecting: sha, in: repo.url)
        await #expect(throws: GitError.self) { try await origin.git("rev-parse", "--verify", "--quiet", "refs/heads/topic") }

        try await repo.client.restoreRemoteBranch(remote: "origin", branch: "topic", at: sha, in: repo.url)
        #expect(try await origin.git("rev-parse", "refs/heads/topic").trimmingCharacters(in: .whitespacesAndNewlines) == sha)
        // 已经在这个 sha 上：什么都不用推，算成功。
        try await repo.client.restoreRemoteBranch(remote: "origin", branch: "topic", at: sha, in: repo.url)
        // 同名分支被别人推成了别的提交：拒绝覆盖。
        try await repo.createBranch("other", checkout: true)
        try repo.write("o.txt", "o\n")
        _ = try await repo.commitAll("other")
        try await repo.git("push", "--quiet", "--force", "origin", "other:topic")
        await #expect(throws: GitError.self) {
            try await repo.client.restoreRemoteBranch(remote: "origin", branch: "topic", at: sha, in: repo.url)
        }
    }

    // MARK: - 批量（docs/branch-cleanup.md §3.1）

    private func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }

    @Test("一批本地分支：一条 branch -D；移动过的不删（stale），检出着的删不掉、其余照删（retry），和逐个删的结果一样")
    func deleteBranchesInBatch() async throws {
        let repo = try await makeRepository()
        for name in ["a", "b", "c", "moved", "busy", "ab"] { try await repo.createBranch(name) }
        let sha = trimmed(try await repo.git("rev-parse", "main"))
        let worktree = repo.root.appendingPathComponent("wt-busy")
        try await repo.git("worktree", "add", "--quiet", worktree.path, "busy")
        try await repo.git("branch", "--force", "moved", "main~0")
        try await repo.git("switch", "--quiet", "moved")
        try repo.write("m.txt", "m\n")
        _ = try await repo.commitAll("moved on")
        try await repo.checkout("main")

        let heads = try await repo.client.branchHeads(["a", "b", "missing"], in: repo.url)
        #expect(heads == ["a": sha, "b": sha])

        let outcome = try await repo.client.deleteBranchesForCleanup(
            ["a", "b", "c", "moved", "busy", "missing"].map { ($0, sha) }, in: repo.url)
        #expect(outcome.deleted == ["a", "b", "c"])
        #expect(outcome.stale == ["moved", "missing"])
        #expect(outcome.retry == ["busy"])
        let left = Set(try await repo.client.branches(in: repo.url).map(\.name))
        #expect(left.isSuperset(of: ["main", "moved", "busy", "ab"]))
        #expect(left.isDisjoint(with: ["a", "b", "c"]))
        // 逐个删同一项：同样删不掉（检出着），报错原样交给调用方。
        await #expect(throws: GitError.self) { try await repo.client.deleteBranchForCleanup("busy", expecting: sha, in: repo.url) }
    }

    @Test("一批远端分支：一条 push；update 钩子拒掉的、远端被别人推过的进 retry，其余删掉；pre-receive 拒整条推送时全部 retry")
    func deleteRemoteBranchesInBatch() async throws {
        let repo = try await makeRepository()
        let origin = try await repo.addOriginAndPush()
        defer { origin.cleanup() }
        for name in ["r1", "r2", "guarded", "raced", "r3"] { try await repo.createBranch(name) }
        try await repo.git("push", "--quiet", "origin", "r1", "r2", "guarded", "raced", "r3")
        let sha = trimmed(try await repo.git("rev-parse", "main"))
        let gitDir = URL(fileURLWithPath: trimmed(try await origin.git("rev-parse", "--absolute-git-dir")))
        let hooks = gitDir.appendingPathComponent("hooks", isDirectory: true)
        try FileManager.default.createDirectory(at: hooks, withIntermediateDirectories: true)
        func hook(_ name: String, _ body: String) throws {
            let url = hooks.appendingPathComponent(name)
            try TestScript.write("#!/bin/sh\n\(body)\n", to: url)
        }
        // 逐项钩子：只拒 guarded。
        try hook("update", #"[ "$1" = "refs/heads/guarded" ] && { echo "guarded is protected" >&2; exit 1; }; exit 0"#)
        // raced：远端被别人推成了别的提交（lease 不成立）。
        try await repo.git("switch", "--quiet", "-c", "other")
        try repo.write("o.txt", "o\n")
        _ = try await repo.commitAll("other")
        try await repo.git("push", "--quiet", "--force", "origin", "other:raced")
        try await repo.checkout("main")

        let outcome = try await repo.client.deleteRemoteBranchesForCleanup(
            remote: "origin", branches: ["r1", "r2", "guarded", "raced"].map { ($0, sha) }, in: repo.url)
        #expect(outcome.deleted == ["r1", "r2"])
        #expect(outcome.retry == ["guarded", "raced"])
        let remaining = Set(trimmed(try await origin.git("for-each-ref", "--format=%(refname:short)", "refs/heads")).split(separator: "\n").map(String.init))
        #expect(remaining == ["main", "guarded", "raced", "r3"])
        // 删掉的远端跟踪分支一并没了（同逐个删）。
        await #expect(throws: GitError.self) { try await repo.git("rev-parse", "--verify", "--quiet", "refs/remotes/origin/r1") }

        // pre-receive 拒的是整条推送：这一批全部 retry，逐个推时 r3 照样能删。
        try FileManager.default.removeItem(at: hooks.appendingPathComponent("update"))
        try hook("pre-receive", #"while read old new ref; do [ "$ref" = "refs/heads/guarded" ] && { echo "no" >&2; exit 1; }; done; exit 0"#)
        let declined = try await repo.client.deleteRemoteBranchesForCleanup(
            remote: "origin", branches: ["guarded", "r3"].map { ($0, sha) }, in: repo.url)
        #expect(declined.deleted.isEmpty)
        #expect(declined.retry == ["guarded", "r3"])
        try await repo.client.deleteRemoteBranchForCleanup(remote: "origin", branch: "r3", expecting: sha, in: repo.url)
        await #expect(throws: GitError.self) {
            try await repo.client.deleteRemoteBranchForCleanup(remote: "origin", branch: "guarded", expecting: sha, in: repo.url)
        }
    }

    @Test("推送整体失败（remote 不存在）时抛错，不当成逐项结果")
    func remoteBatchFailsAsWhole() async throws {
        let repo = try await makeRepository()
        await #expect(throws: GitError.self) {
            try await repo.client.deleteRemoteBranchesForCleanup(remote: "nowhere", branches: [("a", "0000"), ("b", "0000")], in: repo.url)
        }
    }

    @Test("push --porcelain 的逐项结果行")
    func porcelain() {
        let text = "To /tmp/origin.git\n-\t:refs/heads/a\t[deleted]\n!\t:refs/heads/b\t[remote rejected] (hook declined)\n"
            + "!\t:refs/heads/c\t[rejected] (stale info)\nDone\n"
        let lines = GitPushPorcelain.parse(text)
        #expect(lines.map(\.flag) == ["-", "!", "!"])
        #expect(lines.map(\.destination) == ["refs/heads/a", "refs/heads/b", "refs/heads/c"])
        #expect(lines[1].summary == "[remote rejected] (hook declined)")
    }

    @Test("removeBranch：复核、备份与删除同一个事务，能原样恢复；变了的、要保留的、检出着的不删")
    func removeBranchWithBackup() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        _ = try await repo.commitAll("base")
        for name in ["feat/done", "moved", "parked"] {
            try await repo.createBranch(name, checkout: true)
            try repo.write("\(name.replacingOccurrences(of: "/", with: "-")).txt", "x\n")
            _ = try await repo.commitAll(name)
            try await repo.checkout("main")
            try await repo.git("merge", "--quiet", "--no-ff", "--no-edit", name)
        }
        try await repo.createBranch("open", checkout: true)
        try repo.write("open.txt", "x\n")
        _ = try await repo.commitAll("open")
        try await repo.checkout("main")
        let worktree = repo.root.appendingPathComponent("parked-wt").path
        try await repo.git("worktree", "add", "--quiet", worktree, "parked")
        try await repo.git("config", "branch.feat/done.remote", "origin")
        try await repo.git("config", "branch.feat/done.merge", "refs/heads/feat/done")

        let policy = GitCleanupPolicy(base: "main", defaultBranch: "main")
        let scan = try await repo.client.cleanupScan(policy: policy, in: repo.url)
        let tokens = Dictionary(uniqueKeysWithValues: scan.branches.map { ($0.branch.name, $0.token) })
        func remove(_ name: String) async throws -> String {
            try await repo.client.removeBranch(name, token: try #require(tokens[name]), policy: policy, backupRef: { "refs/backup/\(name)/\($0)" }, in: repo.url)
        }
        func refs() async throws -> String { try await repo.git("for-each-ref", "--format=%(refname) %(objectname)") }

        let tip = try await repo.git("rev-parse", "feat/done")
        #expect(try await remove("feat/done") == tip)
        #expect(try await repo.git("branch", "--list", "feat/done").isEmpty)
        #expect(try await repo.git("rev-parse", "refs/backup/feat/done/\(tip)") == tip)
        #expect(try await repo.git("config", "--local", "--list").contains("branch.feat/done") == false)

        try await repo.client.restoreRemovedBranch("feat/done", at: tip, backupRef: "refs/backup/feat/done/\(tip)", in: repo.url)
        #expect(try await repo.git("rev-parse", "feat/done") == tip)
        #expect(try await repo.git("for-each-ref", "refs/backup").isEmpty)
        // 已经有同名分支、备份已经用掉：再恢复一次要失败，什么都不变。
        let restored = try await refs()
        await #expect(throws: (any Error).self) {
            try await repo.client.restoreRemovedBranch("feat/done", at: tip, backupRef: "refs/backup/feat/done/\(tip)", in: repo.url)
        }

        // 扫描之后又有提交；没合并的；检出在工作树里的；主分支。
        try await repo.git("update-ref", "refs/heads/moved", "open")
        let before = try await refs()
        #expect(before != restored)
        await #expect(throws: GitCleanupStale.self) { _ = try await remove("moved") }
        await #expect(throws: GitCleanupRefused.self) { _ = try await remove("open") }
        await #expect(throws: GitCleanupRefused.self) { _ = try await remove("parked") }
        await #expect(throws: GitCleanupRefused.self) { _ = try await remove("main") }
        #expect(try await refs() == before)
    }
}
