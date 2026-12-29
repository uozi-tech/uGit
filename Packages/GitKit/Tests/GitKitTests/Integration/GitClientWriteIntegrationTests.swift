import Foundation
import Synchronization
import Testing
import GitKitTestSupport
@testable import GitKit

/// 写操作：暂存、提交、分支、合并 / 变基、冲突、stash、远端同步（本地裸仓库当 remote）。
@Suite("GitClient 写操作（真实 git）")
struct GitClientWriteIntegrationTests {
    private func commit(_ repo: TemporaryRepository, _ message: String, amend: Bool = false) async throws -> String {
        try await repo.client.commit(message: message, amend: amend, environment: repo.nextCommitDateEnvironment(), in: repo.url)
    }

    // MARK: 暂存与丢弃

    @Test("文件级暂存 / 取消暂存（含删除、还没有提交的新仓库、通配符文件名）", .enabled(if: !TestPlatform.isWindows, "文件名"))
    func stageAndUnstage() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a*.txt", "a\n")
        try repo.write("b.txt", "b\n")
        try await repo.client.stage(paths: ["a*.txt"], in: repo.url)
        var status = try await repo.client.status(in: repo.url)
        #expect(status.entries.first { $0.path == "a*.txt" }?.index == .added)
        #expect(status.entries.first { $0.path == "b.txt" }?.kind == .untracked)

        // 没有 HEAD：走 rm --cached。
        try await repo.client.unstage(paths: ["a*.txt"], in: repo.url)
        status = try await repo.client.status(in: repo.url)
        #expect(status.entries.allSatisfy { $0.kind == .untracked })

        try await repo.client.stageAll(in: repo.url)
        _ = try await commit(repo, "init")
        try repo.remove("b.txt")
        try repo.write("a*.txt", "changed\n")
        try await repo.client.stage(paths: ["b.txt", "a*.txt"], in: repo.url)
        status = try await repo.client.status(in: repo.url)
        #expect(status.entries.first { $0.path == "b.txt" }?.index == .deleted)

        try await repo.client.unstageAll(in: repo.url)
        status = try await repo.client.status(in: repo.url)
        #expect(status.entries.allSatisfy { !$0.hasStagedChanges })

        try await repo.client.discardWorkingTreeChanges(paths: ["a*.txt", "b.txt"], in: repo.url)
        #expect(try await repo.client.status(in: repo.url).entries.isEmpty)
    }

    // MARK: 提交

    @Test("提交：标题 + 正文 + 共同作者，保留 # 开头的行；amend 改写说明")
    func commitMessageAndAmend() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try await repo.client.stageAll(in: repo.url)
        let message = GitCommitMessage.compose(summary: "初始提交", description: "#42 说明", coAuthors: [GitCoAuthor(name: "Co", email: "co@example.com")])
        let sha = try await commit(repo, message)
        #expect(try await repo.client.headMessage(in: repo.url) == message.trimmingCharacters(in: .newlines))
        #expect(try await repo.git("rev-parse", "HEAD") == sha)

        let amended = try await commit(repo, "改过的标题\n", amend: true)
        #expect(amended != sha)
        #expect(try await repo.git("rev-list", "--count", "HEAD") == "1")
        #expect(try await repo.client.headMessage(in: repo.url) == "改过的标题")
    }

    @Test("pre-commit hook 失败：抛出带 hook 输出的错误，不产生提交")
    func hookFailure() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try await repo.client.stageAll(in: repo.url)
        let hook = repo.fileURL(".git/hooks/pre-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TestScript.write("#!/bin/sh\necho 'lint failed: 3 problems' >&2\nexit 1\n", to: hook)

        do {
            _ = try await commit(repo, "x")
            Issue.record("commit should fail")
        } catch let error as GitError {
            guard case .commandFailed(let failure) = error else { Issue.record("unexpected \(error)"); return }
            #expect(failure.stderr.contains("lint failed: 3 problems"))
        }
        #expect(try await repo.client.hasHead(in: repo.url) == false)
    }

    @Test("没有暂存内容时提交失败归类为 nothingToCommit")
    func nothingToCommit() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.commitAll("init", allowEmpty: true)
        await #expect(throws: GitError.self) { _ = try await commit(repo, "empty") }
        do { _ = try await commit(repo, "empty") } catch let error as GitError {
            #expect(error.reason == .nothingToCommit)
        }
    }

    // MARK: 分支

    @Test("分支：新建 / 重命名 / 切换 / 删除（未合并需强制）/ 名字校验 / tag 列表")
    func branches() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.commitAll("init", allowEmpty: true)
        #expect(await repo.client.isValidBranchName("feature/x", in: repo.url))
        #expect(!(await repo.client.isValidBranchName("bad..name", in: repo.url)))
        #expect(!(await repo.client.isValidBranchName("-x", in: repo.url)))

        try await repo.client.createBranch("feature/x", checkout: true, in: repo.url)
        #expect(try await repo.client.currentBranch(in: repo.url) == "feature/x")
        try repo.write("f.txt", "f\n")
        try await repo.commitAll("feature work")

        try await repo.client.renameBranch("feature/x", to: "feature/y", in: repo.url)
        #expect(try await repo.client.currentBranch(in: repo.url) == "feature/y")
        try await repo.client.switchBranch("main", in: repo.url)

        do {
            try await repo.client.deleteBranch("feature/y", force: false, in: repo.url)
            Issue.record("should refuse unmerged branch")
        } catch let error as GitError {
            #expect(error.reason == .branchNotFullyMerged)
        }
        try await repo.client.deleteBranch("feature/y", force: true, in: repo.url)
        let names = try await repo.client.branches(in: repo.url).map(\.name)
        #expect(names == ["main"])

        try await repo.git("tag", "light")
        try await repo.git(["tag", "-a", "v1.0", "-m", "Release 1.0"], options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        let tags = try await repo.client.tags(in: repo.url)
        #expect(Set(tags.map(\.name)) == ["light", "v1.0"])
        let head = try await repo.git("rev-parse", "HEAD")
        #expect(tags.allSatisfy { $0.targetSHA == head })
        #expect(tags.first { $0.name == "v1.0" }?.isAnnotated == true)
    }

    @Test("切分支会覆盖本地改动时失败归类；stash 带走后 pop 回来")
    func switchWithLocalChanges() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("f.txt", "base\n")
        try await repo.commitAll("init")
        try await repo.createBranch("other", checkout: true)
        try repo.write("f.txt", "other\n")
        try await repo.commitAll("other change")
        try await repo.checkout("main")
        try repo.write("f.txt", "local edit\n")
        try repo.write("untracked.txt", "u\n")

        do {
            try await repo.client.switchBranch("other", in: repo.url)
            Issue.record("switch should fail")
        } catch let error as GitError {
            #expect(error.reason == .localChangesWouldBeOverwritten)
        }

        let stash = try #require(try await repo.client.stashPush(message: "carry", in: repo.url))
        #expect(try await repo.client.status(in: repo.url).entries.isEmpty)
        try await repo.client.switchBranch("other", in: repo.url)
        let outcome = try await repo.client.stashPop(sha: stash, in: repo.url)
        guard case .conflicts(let paths) = outcome else { Issue.record("expected conflict, got \(outcome)"); return }
        #expect(paths == ["f.txt"])
        // 冲突时 stash 保留。
        #expect(try await repo.client.stashes(in: repo.url).map(\.sha) == [stash])
        #expect(FileManager.default.fileExists(atPath: repo.fileURL("untracked.txt").path))
    }

    @Test("stash：push 无改动返回 nil；列表 / diff（含未跟踪）/ apply / drop 按 sha 定位")
    func stashLifecycle() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try await repo.commitAll("init")
        #expect(try await repo.client.stashPush(message: nil, in: repo.url) == nil)

        try repo.write("a.txt", "a1\n")
        let first = try #require(try await repo.client.stashPush(message: "第一个", in: repo.url))
        try repo.write("new.txt", "n\n")
        let second = try #require(try await repo.client.stashPush(message: nil, in: repo.url))

        let list = try await repo.client.stashes(in: repo.url)
        #expect(list.map(\.sha) == [second, first])
        #expect(list[1].displayMessage == "第一个")
        #expect(list[0].branch == "main")

        let diff = try await repo.client.stashDiff(sha: second, in: repo.url)
        #expect(diff.map(\.path) == ["new.txt"])
        #expect(diff.first?.change == .added)

        #expect(try await repo.client.stashApply(sha: first, in: repo.url) == .completed)
        #expect(try repo.read("a.txt") == "a1\n")
        try await repo.client.stashDrop(sha: first, in: repo.url)
        #expect(try await repo.client.stashes(in: repo.url).map(\.sha) == [second])
        #expect(try await repo.client.stashPop(sha: second, in: repo.url) == .completed)
        #expect(try await repo.client.stashes(in: repo.url).isEmpty)
        #expect(try repo.read("new.txt") == "n\n")
    }

    @Test("stash 只储藏选中的路径（含未跟踪、通配符文件名），其余改动原样留下", .enabled(if: !TestPlatform.isWindows, "文件名"))
    func stashSelectedPaths() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try repo.write("b.txt", "b\n")
        try await repo.commitAll("init")
        try repo.write("a.txt", "a1\n")
        try repo.write("b.txt", "b1\n")
        try repo.write("c*.txt", "c\n")
        try repo.write("d.txt", "d\n")
        let sha = try #require(try await repo.client.stashPush(message: "部分", paths: ["a.txt", "c*.txt"], in: repo.url))
        #expect(try repo.read("a.txt") == "a\n")
        #expect(try repo.read("b.txt") == "b1\n")
        #expect(!FileManager.default.fileExists(atPath: repo.fileURL("c*.txt").path))
        #expect(try repo.read("d.txt") == "d\n")
        let stashed = try await repo.client.stashDiff(sha: sha, in: repo.url).map(\.path).sorted()
        #expect(stashed == ["a.txt", "c*.txt"])
    }

    @Test("stash --keep-index：已暂存的改动留在暂存区和工作区，未暂存与未跟踪的被收走；储藏里两部分都有")
    func stashKeepIndex() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try repo.write("b.txt", "b\n")
        try await repo.commitAll("init")
        try repo.write("a.txt", "staged\n")
        try await repo.client.stage(paths: ["a.txt"], in: repo.url)
        try repo.write("a.txt", "staged\nunstaged\n")
        try repo.write("b.txt", "b1\n")
        try repo.write("new.txt", "n\n")

        let sha = try #require(try await repo.client.stashPush(message: "留下暂存区", keepIndex: true, in: repo.url))
        // 暂存区原样：a.txt 仍是已暂存的那一版，工作区也回到那一版。
        let entries = try await repo.client.status(in: repo.url).entries
        #expect(entries.map(\.path) == ["a.txt"])
        #expect(entries.first?.index == .modified)
        #expect(entries.first?.worktree == .unmodified)
        #expect(try repo.read("a.txt") == "staged\n")
        #expect(try repo.read("b.txt") == "b\n")
        #expect(!FileManager.default.fileExists(atPath: repo.fileURL("new.txt").path))
        // 储藏里是完整的改动（含已暂存的那部分）。
        #expect(try await repo.client.stashDiff(sha: sha, in: repo.url).map(\.path).sorted() == ["a.txt", "b.txt", "new.txt"])
        #expect(try await repo.client.stashes(in: repo.url).first?.displayMessage == "留下暂存区")
    }

    @Test("stash 带路径时不传 --keep-index：选了未跟踪文件也不会把暂存区弄丢")
    func stashKeepIndexIgnoredWithPaths() async throws {
        #expect(GitClient.stashPushArguments(message: "m", includeUntracked: true, keepIndex: true, limitedToPaths: false)
            == ["stash", "push", "--quiet", "--include-untracked", "--keep-index", "--message", "m"])
        #expect(GitClient.stashPushArguments(message: nil, includeUntracked: false, keepIndex: true, limitedToPaths: true)
            == ["stash", "push", "--quiet"])

        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try repo.write("b.txt", "b\n")
        try await repo.commitAll("init")
        try repo.write("a.txt", "staged\n")
        try await repo.client.stage(paths: ["a.txt"], in: repo.url)
        try repo.write("b.txt", "b1\n")
        try repo.write("new.txt", "n\n")

        let sha = try #require(try await repo.client.stashPush(message: nil, keepIndex: true, paths: ["b.txt", "new.txt"], in: repo.url))
        // 没选的 a.txt 仍然暂存着；选中的两个被收走。
        let entries = try await repo.client.status(in: repo.url).entries
        #expect(entries.map(\.path) == ["a.txt"])
        #expect(entries.first?.index == .modified)
        #expect(try repo.read("a.txt") == "staged\n")
        #expect(try repo.read("b.txt") == "b\n")
        #expect(!FileManager.default.fileExists(atPath: repo.fileURL("new.txt").path))
        #expect(try await repo.client.stashDiff(sha: sha, in: repo.url).map(\.path).contains("new.txt"))
    }

    @Test("stash 不含未跟踪文件：未跟踪的留在工作区")
    func stashWithoutUntracked() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try await repo.commitAll("init")
        try repo.write("a.txt", "a1\n")
        try repo.write("new.txt", "n\n")
        let sha = try #require(try await repo.client.stashPush(message: nil, includeUntracked: false, in: repo.url))
        #expect(try repo.read("a.txt") == "a\n")
        #expect(try repo.read("new.txt") == "n\n")
        #expect(try await repo.client.stashDiff(sha: sha, in: repo.url).map(\.path) == ["a.txt"])
    }

    @Test("有未解决的冲突时 stash 失败（带不带路径都一样），工作区不动")
    func stashRefusedWithConflicts() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("b.txt", "b\n")
        try await repo.commitAll("init")
        try await repo.createConflict(path: "f.txt")
        try repo.write("b.txt", "b1\n")
        await #expect(throws: GitError.self) { try await repo.client.stashPush(message: nil, in: repo.url) }
        await #expect(throws: GitError.self) { try await repo.client.stashPush(message: nil, paths: ["b.txt"], in: repo.url) }
        #expect(try repo.read("b.txt") == "b1\n")
        #expect(try await repo.client.stashes(in: repo.url).isEmpty)
    }

    @Test("提交 --signoff：按提交者身份追加 Signed-off-by")
    func commitSignoff() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try await repo.client.stageAll(in: repo.url)
        try await repo.client.commit(message: "带签署", signoff: true, environment: repo.nextCommitDateEnvironment(), in: repo.url)
        let message = try await repo.client.headMessage(in: repo.url)
        let committer = try await repo.git("log", "-1", "--format=%cn <%ce>")
        #expect(message.hasPrefix("带签署"))
        #expect(message.hasSuffix("Signed-off-by: \(committer)"))
    }

    @Test("提交 --no-verify：跳过拒绝提交的 pre-commit 钩子；不加时钩子照常拦下")
    func commitNoVerify() async throws {
        let repo = try await TemporaryRepository.make()
        let hook = repo.url.appendingPathComponent(".git/hooks/pre-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try TestScript.write("#!/bin/sh\necho 'hook 拒绝' >&2\nexit 1\n", to: hook)
        try repo.write("a.txt", "a\n")
        try await repo.client.stageAll(in: repo.url)
        await #expect(throws: GitError.self) {
            try await repo.client.commit(message: "被拦", environment: repo.nextCommitDateEnvironment(), in: repo.url)
        }
        #expect(try await repo.client.hasHead(in: repo.url) == false)
        try await repo.client.commit(message: "跳过钩子", noVerify: true, environment: repo.nextCommitDateEnvironment(), in: repo.url)
        #expect(try await repo.client.headMessage(in: repo.url) == "跳过钩子")
    }

    @Test("提交 --allow-empty：没有暂存改动也能提交")
    func commitAllowEmpty() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try await repo.commitAll("init")
        await #expect(throws: GitError.self) {
            try await repo.client.commit(message: "空", environment: repo.nextCommitDateEnvironment(), in: repo.url)
        }
        try await repo.client.commit(message: "空提交", allowEmpty: true, environment: repo.nextCommitDateEnvironment(), in: repo.url)
        #expect(try await repo.client.headMessage(in: repo.url) == "空提交")
    }

    // MARK: 合并 / 变基 / 冲突

    @Test("合并冲突：检测进行中状态、选 ours / theirs、继续合并")
    func mergeConflict() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "base\n")
        try repo.write("b.txt", "base\n")
        try await repo.commitAll("init")
        try await repo.createBranch("feature", checkout: true)
        try repo.write("a.txt", "theirs\n")
        try repo.write("b.txt", "theirs\n")
        try await repo.commitAll("feature")
        try await repo.checkout("main")
        try repo.write("a.txt", "ours\n")
        try repo.write("b.txt", "ours\n")
        try await repo.commitAll("main")

        let outcome = try await repo.client.merge("feature", in: repo.url)
        #expect(outcome == .conflicts(["a.txt", "b.txt"]))
        let layout = try await repo.client.layout(of: repo.url)
        guard case .merge(let info) = GitOperationState.detect(gitDirectory: layout.gitDirectory) else {
            Issue.record("expected merge state"); return
        }
        #expect(info.sourceDescription == "feature")

        try await repo.client.resolveConflict(path: "a.txt", side: .ours, kind: .bothModified, in: repo.url)
        try await repo.client.resolveConflict(path: "b.txt", side: .theirs, kind: .bothModified, in: repo.url)
        #expect(try repo.read("a.txt") == "ours\n")
        #expect(try repo.read("b.txt") == "theirs\n")
        #expect(try await repo.client.conflictedPaths(in: repo.url).isEmpty)

        #expect(try await repo.client.continueOperation(.merge, in: repo.url) == .completed)
        #expect(GitOperationState.detect(gitDirectory: layout.gitDirectory) == nil)
        #expect(try await repo.git("rev-list", "--count", "--merges", "HEAD") == "1")
    }

    @Test("合并冲突后中止；无冲突合并直接完成；squash 合并只暂存不提交")
    func mergeAbortAndSquash() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.createConflict(path: "c.txt")
        try await repo.client.abortOperation(.merge, in: repo.url)
        let layout = try await repo.client.layout(of: repo.url)
        #expect(GitOperationState.detect(gitDirectory: layout.gitDirectory) == nil)

        try await repo.createBranch("clean", checkout: true)
        try repo.write("clean.txt", "x\n")
        try await repo.commitAll("clean work")
        try await repo.checkout("main")
        let head = try await repo.git("rev-parse", "HEAD")
        #expect(try await repo.client.squashMerge("clean", in: repo.url) == .completed)
        #expect(try await repo.git("rev-parse", "HEAD") == head)
        let staged = try await repo.client.status(in: repo.url).entries.filter(\.hasStagedChanges).map(\.path)
        #expect(staged == ["clean.txt"])
        _ = try await commit(repo, "squashed")
        #expect(try await repo.client.merge("clean", in: repo.url) == .completed)
    }

    @Test("变基冲突：进行中状态带步数；中止后回到原样")
    func rebaseConflict() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("r.txt", "base\n")
        try await repo.commitAll("init")
        try await repo.createBranch("topic", checkout: true)
        try repo.write("r.txt", "topic\n")
        try await repo.commitAll("topic change")
        try await repo.checkout("main")
        try repo.write("r.txt", "main\n")
        try await repo.commitAll("main change")
        try await repo.checkout("topic")
        let before = try await repo.git("rev-parse", "HEAD")

        let outcome = try await repo.client.rebase(onto: "main", in: repo.url)
        #expect(outcome == .conflicts(["r.txt"]))
        let layout = try await repo.client.layout(of: repo.url)
        guard case .rebase(let info) = GitOperationState.detect(gitDirectory: layout.gitDirectory) else {
            Issue.record("expected rebase state"); return
        }
        #expect(info.branch == "topic")
        #expect(info.step == 1)
        #expect(info.total == 1)

        try await repo.client.abortOperation(.rebase, in: repo.url)
        #expect(try await repo.git("rev-parse", "HEAD") == before)
        #expect(GitOperationState.detect(gitDirectory: layout.gitDirectory) == nil)

        // 解决后继续。
        _ = try await repo.client.rebase(onto: "main", in: repo.url)
        try repo.write("r.txt", "merged\n")
        try await repo.client.markResolved(paths: ["r.txt"], in: repo.url)
        #expect(try await repo.client.continueOperation(.rebase, in: repo.url) == .completed)
        #expect(try await repo.git("log", "-1", "--format=%s") == "topic change")
    }

    @Test("冲突里一边删除：选删除的一边即删掉文件")
    func deletedConflict() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("d.txt", "base\n")
        try await repo.commitAll("init")
        try await repo.createBranch("rm", checkout: true)
        try repo.remove("d.txt")
        try await repo.commitAll("delete")
        try await repo.checkout("main")
        try repo.write("d.txt", "changed\n")
        try await repo.commitAll("modify")

        #expect(try await repo.client.merge("rm", in: repo.url) == .conflicts(["d.txt"]))
        let entry = try #require(try await repo.client.status(in: repo.url).entries.first)
        guard case .unmerged(let kind) = entry.kind else { Issue.record("expected unmerged"); return }
        #expect(kind == .deletedByThem)
        try await repo.client.resolveConflict(path: "d.txt", side: .theirs, kind: kind, in: repo.url)
        #expect(!FileManager.default.fileExists(atPath: repo.fileURL("d.txt").path))
        #expect(try await repo.client.continueOperation(.merge, in: repo.url) == .completed)
    }

    // MARK: 远端

    /// 克隆 `remote` 到 `repo.root/<name>`，配好作者。
    private func cloneOf(_ repo: TemporaryRepository, remote: TemporaryRepository, name: String) async throws -> URL {
        let destination = repo.root.appendingPathComponent(name, isDirectory: true)
        try await repo.client.clone(url: remote.url.path, to: destination)
        try await repo.runner.run(["config", "user.name", "Other"], in: destination)
        try await repo.runner.run(["config", "user.email", "other@example.invalid"], in: destination)
        return destination
    }

    @Test("push 设上游 / fetch / pull（快进与冲突）/ force-with-lease 被拒 / 删除远端分支 / clone 进度")
    func remoteSync() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("init")
        let remote = try await repo.addOriginAndPush()

        // 新分支没有上游：push --set-upstream。
        try await repo.client.createBranch("topic", checkout: true, in: repo.url)
        try repo.write("t.txt", "t\n")
        try await repo.commitAll("topic")
        let progressLines = Mutex<[GitProgress]>([])
        let options = GitNetworkOptions(progress: { update in progressLines.withLock { $0.append(update) } })
        try await repo.client.push(remote: "origin", localBranch: "topic", setUpstream: true, options: options, in: repo.url)
        #expect(try await repo.git("rev-parse", "--abbrev-ref", "topic@{upstream}") == "origin/topic")
        #expect(progressLines.withLock { !$0.isEmpty })

        // 另一个克隆往 main 推一个提交。
        let otherURL = try await cloneOf(repo, remote: remote, name: "other")
        try "2\n".write(to: otherURL.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await repo.runner.run(["commit", "-qam", "other"], in: otherURL, options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        try await repo.runner.run(["push", "-q", "origin", "main"], in: otherURL)

        try await repo.client.switchBranch("main", in: repo.url)
        try await repo.client.fetch(remote: "origin", in: repo.url)
        #expect(try await repo.client.status(in: repo.url).branch.aheadBehind == .init(ahead: 0, behind: 1))
        #expect(try await repo.client.pull(remote: "origin", branch: "main", in: repo.url) == .completed)
        #expect(try repo.read("a.txt") == "2\n")

        // 本地与远端同时改：普通 push 被拒（pushRejected），pull 产生冲突。
        try "3 other\n".write(to: otherURL.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await repo.runner.run(["commit", "-qam", "other 2"], in: otherURL, options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        try await repo.runner.run(["push", "-q", "origin", "main"], in: otherURL)
        try repo.write("a.txt", "3 mine\n")
        try await repo.commitAll("mine")
        do {
            try await repo.client.push(remote: "origin", localBranch: "main", in: repo.url)
            Issue.record("push should be rejected")
        } catch let error as GitError {
            #expect(error.reason == .pushRejected)
        }

        // force-with-lease：本地记录的 origin/main 已过时（没 fetch），被拒。
        do {
            try await repo.client.push(remote: "origin", localBranch: "main", force: true, in: repo.url)
            Issue.record("lease should be stale")
        } catch let error as GitError {
            #expect(error.reason == .pushRejected)
        }
        // fetch 之后 lease 是新的，强推成功。
        try await repo.client.fetch(remote: nil, in: repo.url)
        try await repo.client.push(remote: "origin", localBranch: "main", force: true, in: repo.url)
        #expect(try await repo.git("rev-parse", "origin/main") == (try await repo.git("rev-parse", "main")))

        // 对方再基于旧提交改：pull 冲突。
        try await repo.runner.run(["fetch", "-q"], in: otherURL)
        try await repo.runner.run(["reset", "-q", "--hard", "origin/main"], in: otherURL)
        try "4 other\n".write(to: otherURL.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await repo.runner.run(["commit", "-qam", "other 3"], in: otherURL, options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        try await repo.runner.run(["push", "-q", "origin", "main"], in: otherURL)
        try repo.write("a.txt", "4 mine\n")
        try await repo.commitAll("mine 2")
        #expect(try await repo.client.pull(remote: "origin", branch: "main", in: repo.url) == .conflicts(["a.txt"]))
        try await repo.client.abortOperation(.merge, in: repo.url)

        // 删除远端分支。
        try await repo.client.deleteRemoteBranch(remote: "origin", branch: "topic", in: repo.url)
        let remoteBranches = try await remote.git("branch", "--format=%(refname:short)")
        #expect(remoteBranches == "main")

        // clone 带进度。
        let cloneProgress = Mutex<Double>(0)
        let cloned = repo.root.appendingPathComponent("cloned", isDirectory: true)
        try await repo.client.clone(url: remote.url.path, to: cloned, options: GitNetworkOptions(progress: { update in
            cloneProgress.withLock { $0 = max($0, update.fraction) }
        }))
        #expect(await repo.client.isRepository(at: cloned))
    }

    @Test("pull 尊重 pull.rebase 配置")
    func pullRespectsRebaseConfig() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("init")
        let remote = try await repo.addOriginAndPush()
        let otherURL = try await cloneOf(repo, remote: remote, name: "other")
        try "x\n".write(to: otherURL.appendingPathComponent("x.txt"), atomically: true, encoding: .utf8)
        try await repo.runner.run(["add", "x.txt"], in: otherURL)
        try await repo.runner.run(["commit", "-qm", "other"], in: otherURL, options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        try await repo.runner.run(["push", "-q", "origin", "main"], in: otherURL)

        try repo.write("y.txt", "y\n")
        try await repo.commitAll("mine")
        try await repo.git("config", "pull.rebase", "true")
        #expect(try await repo.client.pull(remote: "origin", branch: "main", in: repo.url) == .completed)
        // 变基：历史是线性的，没有合并提交。
        #expect(try await repo.git("rev-list", "--count", "--merges", "HEAD") == "0")
        #expect(try await repo.git("rev-list", "--count", "HEAD") == "3")
    }
}
