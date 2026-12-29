import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// M1 新增的读命令：分支、布局（worktree）、remote、提交改动文件、版本。
@Suite("GitClient 集成（引用与布局）")
struct GitClientRefsIntegrationTests {
    @Test("recentBranches：按检出顺序；unborn 仓库为空；remoteDefaultBranch 读 origin/HEAD")
    func recentAndDefault() async throws {
        let empty = try await TemporaryRepository.make()
        #expect(try await empty.client.recentBranches(limit: 5, in: empty.url).isEmpty)

        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("one")
        try await repo.git("checkout", "--quiet", "-b", "feature")
        try await repo.git("checkout", "--quiet", "main")
        try await repo.git("checkout", "--quiet", "-b", "fix")
        #expect(try await repo.client.recentBranches(limit: 5, in: repo.url) == ["fix", "main", "feature"])

        _ = try await repo.addOriginAndPush()
        #expect(try await repo.client.remoteDefaultBranch(remote: "origin", in: repo.url) == nil)
        try await repo.git("remote", "set-head", "origin", "main")
        #expect(try await repo.client.remoteDefaultBranch(remote: "origin", in: repo.url) == "main")
    }

    @Test("branches：本地 / 远端 / 上游 ahead-behind / gone / HEAD")
    func branches() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("one")
        let origin = try await repo.addOriginAndPush()
        _ = origin

        try repo.write("a.txt", "2\n")
        try await repo.commitAll("two")            // main 领先 origin/main 1
        try await repo.createBranch("feature/x")
        try await repo.git("push", "--quiet", "--set-upstream", "origin", "feature/x")
        try await repo.git("push", "--quiet", "origin", "--delete", "feature/x")  // 上游消失
        try await repo.createBranch("plain")

        let branches = try await repo.client.branches(in: repo.url, remoteNames: ["origin"])
        let byName = Dictionary(uniqueKeysWithValues: branches.map { ($0.displayName, $0) })

        let main = try #require(byName["main"])
        #expect(main.isHead)
        #expect(main.upstream == "origin/main")
        #expect(main.tracking == .aheadBehind(ahead: 1, behind: 0))
        #expect(main.subject == "two")
        #expect(main.authorName == TemporaryRepository.authorName)
        #expect(main.committerDate != nil)

        #expect(byName["feature/x"]?.tracking == .gone)
        #expect(byName["plain"]?.tracking == GitBranch.Tracking.none)
        #expect(byName["plain"]?.isHead == false)

        let remoteMain = try #require(byName["origin/main"])
        #expect(remoteMain.kind == .remote("origin"))
        #expect(remoteMain.subject == "one")
        #expect(byName["origin/HEAD"] == nil)
    }

    @Test("branches：空仓库没有分支")
    func emptyRepository() async throws {
        let repo = try await TemporaryRepository.make()
        #expect(try await repo.client.branches(in: repo.url).isEmpty)
    }

    @Test("layout：主工作区与 linked worktree")
    func layout() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.commitAll("init", allowEmpty: true)
        let main = try await repo.client.layout(of: repo.url)
        #expect(main.root.path == repo.url.resolvingSymlinksInPath().path)
        #expect(main.gitDirectory.path == repo.url.appendingPathComponent(".git").resolvingSymlinksInPath().path)
        #expect(!main.isLinkedWorktree)

        let worktreePath = repo.root.appendingPathComponent("wt")
        try await repo.git("worktree", "add", "--quiet", "-b", "wt-branch", worktreePath.path)
        let linked = try await repo.client.layout(of: worktreePath)
        #expect(linked.isLinkedWorktree)
        #expect(linked.root.path == worktreePath.resolvingSymlinksInPath().path)
        #expect(linked.commonDirectory.path == main.gitDirectory.path)
        #expect(linked.gitDirectory.path.hasPrefix(main.gitDirectory.path + "/worktrees/"))
    }

    @Test("remotes：没有 remote / 多个 remote")
    func remotes() async throws {
        let repo = try await TemporaryRepository.make()
        #expect(try await repo.client.remotes(in: repo.url).isEmpty)
        try await repo.git("remote", "add", "origin", "git@github.com:octo/hello.git")
        try await repo.git("remote", "add", "gitea", "http://gitea.local:3000/team/app.git")
        let remotes = try await repo.client.remotes(in: repo.url)
        #expect(remotes.map(\.name) == ["origin", "gitea"])
        #expect(remotes[1].parsedURL == GitRemoteURL(host: "gitea.local", port: 3000, owner: "team", name: "app"))
    }

    @Test("changedFiles：根提交、修改、重命名、合并提交取第一父")
    func changedFiles() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "alpha\nbeta\ngamma\ndelta\n")
        try repo.write("dir/b c.txt", "b\n")
        let root = try await repo.commitAll("root")
        #expect(try await repo.client.changedFiles(in: repo.url, commit: root).map(\.path) == ["a.txt", "dir/b c.txt"])

        try await repo.git("mv", "a.txt", "renamed.txt")
        try repo.write("dir/b c.txt", "b2\n")
        let second = try await repo.commitAll("rename + modify")
        let files = try await repo.client.changedFiles(in: repo.url, commit: second)
        #expect(files.contains(GitChangedFile(status: .renamed(similarity: 100), path: "renamed.txt", oldPath: "a.txt")))
        #expect(files.contains(GitChangedFile(status: .modified, path: "dir/b c.txt")))

        try await repo.createBranch("side", checkout: true)
        try repo.write("side.txt", "s\n")
        try await repo.commitAll("side")
        try await repo.checkout("main")
        try repo.write("main.txt", "m\n")
        try await repo.commitAll("main change")
        try await repo.git(["merge", "--no-edit", "--no-ff", "side"], options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        let merge = try await repo.git("rev-parse", "HEAD")
        #expect(try await repo.client.changedFiles(in: repo.url, commit: merge) == [GitChangedFile(status: .added, path: "side.txt")])
    }

    @Test("diffStat：根提交、修改、合并提交取第一父")
    func diffStat() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "one\ntwo\nthree\n")
        let root = try await repo.commitAll("root")
        #expect(try await repo.client.diffStat(in: repo.url, commit: root) == GitDiffStat(added: 3, removed: 0))

        try repo.write("a.txt", "one\nTWO\nthree\nfour\n")
        let second = try await repo.commitAll("edit")
        #expect(try await repo.client.diffStat(in: repo.url, commit: second) == GitDiffStat(added: 2, removed: 1))

        try await repo.createBranch("side", checkout: true)
        try repo.write("side.txt", "s\n")
        try await repo.commitAll("side")
        try await repo.checkout("main")
        try repo.write("main.txt", "m\nm\n")
        try await repo.commitAll("main change")
        try await repo.git(["merge", "--no-edit", "--no-ff", "side"], options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        let merge = try await repo.git("rev-parse", "HEAD")
        #expect(try await repo.client.diffStat(in: repo.url, commit: merge) == GitDiffStat(added: 1, removed: 0))
    }

    @Test("diffStat 比较两个修订：三点从合并基础算起，不含基准上后来的改动")
    func diffStatBetweenRevisions() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "one\n")
        try await repo.commitAll("root")
        try await repo.createBranch("feature", checkout: true)
        try repo.write("f.txt", "f1\nf2\n")
        let feature = try await repo.commitAll("feature")
        try await repo.checkout("main")
        try repo.write("a.txt", "ONE\n")
        let main = try await repo.commitAll("main change")

        #expect(GitNumstatParser.arguments(base: "a", head: "b", threeDot: true).contains("a...b"))
        #expect(try await repo.client.diffStat(in: repo.url, base: main, head: feature, threeDot: true)
            == GitDiffStat(added: 2, removed: 0))
        // 两点直接比两端：main 上改的 a.txt 也算进来（反向）。
        #expect(try await repo.client.diffStat(in: repo.url, base: main, head: feature, threeDot: false)
            == GitDiffStat(added: 3, removed: 1))
    }

    @Test("version")
    func version() async throws {
        let repo = try await TemporaryRepository.make()
        let version = try await repo.client.version()
        #expect(version.first?.isNumber == true)
    }
}
