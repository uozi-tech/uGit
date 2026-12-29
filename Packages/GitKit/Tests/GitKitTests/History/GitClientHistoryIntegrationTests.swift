import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// M6：reset、多提交拣选、改写历史（reorder / squash / reword）、已推送检查、比较、tag 的删除与推送（真实临时仓库）。
@Suite("GitClient 集成（M6：历史操作 / tag）")
struct GitClientHistoryIntegrationTests {
    /// 一串线性提交：每个提交改一个独立文件（重排不冲突）。返回 sha，旧 → 新。
    private func linear(_ repo: TemporaryRepository, _ names: [String]) async throws -> [String] {
        var shas: [String] = []
        for name in names {
            try repo.write("\(name).txt", "\(name)\n")
            shas.append(try await repo.commitAll(name))
        }
        return shas
    }

    private func subjects(_ repo: TemporaryRepository) async throws -> [String] {
        try await repo.git("log", "--format=%s", "--reverse").split(separator: "\n").map(String.init)
    }

    // MARK: - reset

    @Test("reset：soft 改动留在暂存区、mixed 留在工作区、hard 全部丢掉；hard 前的快照存成储藏")
    func resetModes() async throws {
        let repo = try await TemporaryRepository.make()
        let shas = try await linear(repo, ["a", "b"])

        try await repo.client.reset(to: shas[0], mode: .soft, in: repo.url)
        #expect(try await repo.client.headSHA(in: repo.url) == shas[0])
        #expect(try await repo.git("diff", "--cached", "--name-only") == "b.txt")

        try await repo.client.reset(to: shas[1], mode: .soft, in: repo.url)
        try await repo.client.reset(to: shas[0], mode: .mixed, in: repo.url)
        #expect(try await repo.git("diff", "--cached", "--name-only") == "")
        #expect(try await repo.git("status", "--porcelain") == "?? b.txt")

        try repo.remove("b.txt")
        try await repo.client.reset(to: shas[1], mode: .hard, in: repo.url)
        try repo.write("a.txt", "dirty\n")
        let snapshot = try await repo.client.snapshotWorkingTree(message: "uGit: before reset", in: repo.url)
        #expect(snapshot != nil)
        // 快照不改工作区。
        #expect(try repo.read("a.txt") == "dirty\n")
        try await repo.client.reset(to: shas[0], mode: .hard, in: repo.url)
        #expect(try await repo.git("status", "--porcelain") == "")
        #expect(!FileManager.default.fileExists(atPath: repo.fileURL("b.txt").path))
        // 储藏里找得回来。
        let stashes = try await repo.client.stashes(in: repo.url)
        #expect(stashes.first?.sha == snapshot)
        #expect(stashes.first?.message.contains("uGit: before reset") == true)

        // 没有改动时不建储藏。
        #expect(try await repo.client.snapshotWorkingTree(message: "nothing", in: repo.url) == nil)

        // keep：撤销 hard reset（工作区干净时）。
        try await repo.client.reset(to: shas[1], mode: .keep, in: repo.url)
        #expect(try await repo.client.headSHA(in: repo.url) == shas[1])
        #expect(try repo.read("b.txt") == "b\n")
    }

    // MARK: - 改写历史

    @Test("reorder：把最新的挪到最前；整段 sha 改变、内容不变；不弹编辑器")
    func reorder() async throws {
        let repo = try await TemporaryRepository.make()
        let shas = try await linear(repo, ["base", "one", "two", "three"])
        let outcome = try await repo.client.reorderCommits([shas[3]], before: shas[1], in: repo.url)
        #expect(outcome == .completed)
        #expect(try await subjects(repo) == ["base", "three", "one", "two"])
        #expect(try await repo.git("rev-parse", "HEAD~3") == shas[0])  // base 没动
        #expect(try await repo.git("status", "--porcelain") == "")
    }

    @Test("reorder：工作区有改动时 autostash 放回")
    func reorderAutostash() async throws {
        let repo = try await TemporaryRepository.make()
        let shas = try await linear(repo, ["base", "one", "two"])
        try repo.write("base.txt", "edited\n")
        #expect(try await repo.client.reorderCommits([shas[2]], before: shas[1], in: repo.url) == .completed)
        #expect(try await subjects(repo) == ["base", "two", "one"])
        #expect(try repo.read("base.txt") == "edited\n")
    }

    @Test("reorder 冲突：停在 rebase 进行中、返回冲突文件；中止后回到原样")
    func reorderConflict() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("f.txt", "1\n")
        try await repo.commitAll("base")
        try repo.write("f.txt", "2\n")
        let first = try await repo.commitAll("to 2")
        try repo.write("f.txt", "3\n")
        let second = try await repo.commitAll("to 3")
        let original = try await repo.client.headSHA(in: repo.url)

        let outcome = try await repo.client.reorderCommits([second], before: first, in: repo.url)
        #expect(outcome == .conflicts(["f.txt"]))
        let gitDirectory = try await repo.client.layout(of: repo.url).gitDirectory
        #expect(GitOperationState.detect(gitDirectory: gitDirectory)?.kind == .rebase)

        try await repo.client.abortOperation(.rebase, in: repo.url)
        #expect(try await repo.client.headSHA(in: repo.url) == original)
        #expect(GitOperationState.detect(gitDirectory: gitDirectory) == nil)
    }

    @Test("squash：不连续的两个并进中间那个，用给定说明（# 开头的行保留）")
    func squash() async throws {
        let repo = try await TemporaryRepository.make()
        let shas = try await linear(repo, ["base", "a", "b", "c", "d"])
        let message = "合并 a b d\n\n#123 关联的 issue\n"
        let outcome = try await repo.client.squashCommits([shas[1], shas[4]], onto: shas[2], message: message, in: repo.url)
        #expect(outcome == .completed)
        #expect(try await subjects(repo) == ["base", "合并 a b d", "c"])
        let body = try await repo.git("log", "-1", "--format=%B", "HEAD~1")
        #expect(body.contains("#123 关联的 issue"))
        // 合成的提交里有 a、b、d 三个文件。
        let files = try await repo.git("show", "--name-only", "--format=", "HEAD~1").split(separator: "\n").sorted()
        #expect(files == ["a.txt", "b.txt", "d.txt"])
    }

    @Test("reword：改中间一个提交的说明；改 HEAD 也行；根提交也行")
    func reword() async throws {
        let repo = try await TemporaryRepository.make()
        let shas = try await linear(repo, ["root", "a", "b"])
        #expect(try await repo.client.rewordCommit(shas[1], message: "a（改过）\n\n正文", in: repo.url) == .completed)
        #expect(try await subjects(repo) == ["root", "a（改过）", "b"])
        #expect(try await repo.git("log", "-1", "--format=%b", "HEAD~1") == "正文")

        let head = try #require(try await repo.client.headSHA(in: repo.url))
        #expect(try await repo.client.rewordCommit(head, message: "b2", in: repo.url) == .completed)
        #expect(try await subjects(repo).last == "b2")

        #expect(try await repo.client.rewordCommit(shas[0], message: "新的根", in: repo.url) == .completed)
        #expect(try await subjects(repo) == ["新的根", "a（改过）", "b2"])
    }

    @Test("改写范围：不在当前历史 / 含合并提交时拒绝")
    func rewriteRangeChecks() async throws {
        let repo = try await TemporaryRepository.make()
        let shas = try await linear(repo, ["base"])
        try await repo.createBranch("side", checkout: true)
        try repo.write("side.txt", "s\n")
        let side = try await repo.commitAll("side")
        try await repo.checkout("main")
        await #expect(throws: GitHistoryRewriteError.notInCurrentHistory(side)) {
            try await repo.client.rewordCommit(side, message: "x", in: repo.url)
        }
        try repo.write("main.txt", "m\n")
        try await repo.commitAll("main")
        try await repo.git(["merge", "--no-ff", "--no-edit", "side"], options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        let range = await #expect(throws: GitHistoryRewriteError.self) {
            try await repo.client.rewriteRange(touching: [shas[0]], in: repo.url)
        }
        if case .containsMergeCommits = range {} else { Issue.record("expected merge commit error, got \(String(describing: range))") }
    }

    @Test("已推送检查：推到远端的提交 isPublished，之后的本地提交不是")
    func published() async throws {
        let repo = try await TemporaryRepository.make()
        let shas = try await linear(repo, ["a"])
        let remote = try await repo.addOriginAndPush()
        _ = remote
        let local = try await linear(repo, ["b"])
        #expect(try await repo.client.isPublished(shas[0], in: repo.url))
        #expect(try await !repo.client.isPublished(local[0], in: repo.url))
    }

    @Test("未推送的提交：有上游按 @{upstream}..HEAD；没有上游按不在任何远端分支上；没有远端分支时为空")
    func unpushedCommits() async throws {
        let repo = try await TemporaryRepository.make()
        _ = try await linear(repo, ["a"])
        // 没有 remote：不标。
        #expect(try await repo.client.unpushedCommitSHAs(in: repo.url).isEmpty)

        let remote = try await repo.addOriginAndPush()
        _ = remote
        #expect(try await repo.client.unpushedCommitSHAs(in: repo.url).isEmpty)
        let local = try await linear(repo, ["b", "c"])
        #expect(try await repo.client.unpushedCommitSHAs(in: repo.url) == Set(local))
        #expect(try await repo.client.unpushedCommitSHAs(in: repo.url, limit: 1) == [local[1]])

        // 没有上游的新分支：已在 origin/main 上的不算，新提交算。
        try await repo.git("push", "--quiet", "origin", "main")
        try await repo.createBranch("feature", checkout: true)
        let feature = try await linear(repo, ["d"])
        #expect(try await repo.client.unpushedCommitSHAs(in: repo.url) == Set(feature))

        // 推送后清空。
        try await repo.git("push", "--quiet", "--set-upstream", "origin", "feature")
        #expect(try await repo.client.unpushedCommitSHAs(in: repo.url).isEmpty)
    }

    @Test("还没有提交时未推送集合为空")
    func unpushedCommitsOnEmptyRepository() async throws {
        let repo = try await TemporaryRepository.make()
        #expect(try await repo.client.unpushedCommitSHAs(in: repo.url).isEmpty)
    }

    @Test("多提交拣选：按顺序应用到当前分支；冲突时停下")
    func cherryPickMany() async throws {
        let repo = try await TemporaryRepository.make()
        _ = try await linear(repo, ["base"])
        try await repo.createBranch("feature", checkout: true)
        let picks = try await linear(repo, ["f1", "f2"])
        try await repo.checkout("main")
        #expect(try await repo.client.cherryPick(picks, in: repo.url) == .completed)
        #expect(try await subjects(repo) == ["base", "f1", "f2"])

        // 冲突。
        try await repo.createBranch("other", checkout: true)
        try repo.write("f1.txt", "other\n")
        let conflicting = try await repo.commitAll("other f1")
        try await repo.checkout("main")
        try repo.write("f1.txt", "main\n")
        try await repo.commitAll("main f1")
        #expect(try await repo.client.cherryPick([conflicting], in: repo.url) == .conflicts(["f1.txt"]))
    }

    @Test("比较：两点 / 三点 diff 与改动文件")
    func compare() async throws {
        let repo = try await TemporaryRepository.make()
        let base = try await linear(repo, ["base"])[0]
        try await repo.createBranch("feature", checkout: true)
        let feature = try await linear(repo, ["feature"])[0]
        try await repo.checkout("main")
        let main = try await linear(repo, ["main"])[0]

        // 两点：main 与 feature 的直接差异（main.txt 删除、feature.txt 新增）。
        let twoDot = try await repo.client.changedFiles(in: repo.url, base: main, head: feature, threeDot: false)
        #expect(Set(twoDot.map(\.path)) == ["main.txt", "feature.txt"])
        // 三点：从合并基础到 feature，只有 feature.txt。
        let threeDot = try await repo.client.changedFiles(in: repo.url, base: main, head: feature, threeDot: true)
        #expect(threeDot.map(\.path) == ["feature.txt"])
        let diff = try await repo.client.diff(in: repo.url, target: .compare(base: main, head: feature, threeDot: true), paths: ["feature.txt"])
        #expect(diff.first?.change == .added)
        // 三点比较的旧侧：合并基础就是分叉点 base；参数次序无关。
        #expect(try await repo.client.mergeBase(main, feature, in: repo.url) == base)
        #expect(try await repo.client.mergeBase(feature, main, in: repo.url) == base)
        // 没有共同祖先（孤儿分支）：nil，不抛错。
        _ = try await repo.git("checkout", "--quiet", "--orphan", "lonely")
        try repo.write("lonely.txt", "lonely\n")
        let lonely = try await repo.commitAll("lonely")
        #expect(try await repo.client.mergeBase(lonely, main, in: repo.url) == nil)
        _ = try await repo.git("checkout", "--quiet", "main")
        // 区间（含起点的改动）：用空树作起点也能比。
        let empty = try await repo.client.emptyTreeSHA(in: repo.url)
        let all = try await repo.client.changedFiles(in: repo.url, base: empty, head: base, threeDot: false)
        #expect(all.map(\.path) == ["base.txt"])
    }

    // MARK: - tag

    @Test("tag：本地删除；推送单个 / 全部；push --follow-tags 带附注 tag；删除远端 tag")
    func tags() async throws {
        let repo = try await TemporaryRepository.make()
        _ = try await linear(repo, ["a"])
        let remote = try await repo.addOriginAndPush()
        try await repo.client.createTag("v1", at: "HEAD", message: nil, in: repo.url)
        try await repo.client.createTag("v2", at: "HEAD", message: "附注", in: repo.url)
        try await repo.client.createTag("tmp", at: "HEAD", in: repo.url)

        try await repo.client.deleteTag("tmp", in: repo.url)
        #expect(try await repo.client.tags(in: repo.url).map(\.name).sorted() == ["v1", "v2"])

        #expect(try await repo.client.remoteTagNames(remote: "origin", in: repo.url).isEmpty)
        try await repo.client.pushTag("v1", remote: "origin", in: repo.url)
        #expect(try await repo.client.remoteTagNames(remote: "origin", in: repo.url) == ["v1"])

        // --follow-tags：只带附注 tag。
        _ = try await linear(repo, ["b"])
        try await repo.client.createTag("v3", at: "HEAD", message: "附注 3", in: repo.url)
        try await repo.client.createTag("light", at: "HEAD", in: repo.url)
        try await repo.client.push(remote: "origin", localBranch: "main", followTags: true, in: repo.url)
        #expect(try await repo.client.remoteTagNames(remote: "origin", in: repo.url) == ["v1", "v2", "v3"])

        try await repo.client.pushAllTags(remote: "origin", in: repo.url)
        #expect(try await repo.client.remoteTagNames(remote: "origin", in: repo.url) == ["v1", "v2", "v3", "light"])

        try await repo.client.deleteRemoteTag("v1", remote: "origin", in: repo.url)
        #expect(try await repo.client.remoteTagNames(remote: "origin", in: repo.url) == ["v2", "v3", "light"])
        // 本地 tag 不受影响；裸仓库里确实没了。
        #expect(try await repo.client.tags(in: repo.url).contains { $0.name == "v1" })
        #expect(try await remote.git("tag", "--list").split(separator: "\n").sorted() == ["light", "v2", "v3"])
    }
}
