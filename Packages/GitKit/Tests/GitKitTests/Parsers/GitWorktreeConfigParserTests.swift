import Foundation
import Testing
@testable import GitKit

@Suite("worktree / config / graph 参数与解析器")
struct GitWorktreeConfigParserTests {
    private func data(_ fields: [String]) -> Data {
        Data(fields.joined(separator: "\0").utf8) + Data([0])
    }

    @Test("worktree list -z：主 / linked / 分离 / 锁定 / prunable / 裸仓库")
    func worktreeList() {
        let output = data([
            "worktree /work/app", "HEAD 1111111111111111111111111111111111111111", "branch refs/heads/main", "",
            "worktree /work/app-feature x", "HEAD 2222222222222222222222222222222222222222", "branch refs/heads/feature/x",
            "locked being reviewed", "",
            "worktree /work/app-detached", "HEAD 3333333333333333333333333333333333333333", "detached", "locked", "",
            "worktree /gone/app-old", "HEAD 4444444444444444444444444444444444444444", "branch refs/heads/old",
            "prunable gitdir file points to non-existent location", "",
            "worktree /work/line\nbreak", "HEAD 5555555555555555555555555555555555555555", "detached", "prunable", "unknown-future-attribute value", "",
        ])
        let worktrees = GitWorktreeParser.parse(output)
        #expect(worktrees.count == 5)

        #expect(worktrees[0].isMain && !worktrees[0].isLinked)
        #expect(worktrees[0].path == "/work/app")
        #expect(worktrees[0].branchName == "main")
        #expect(!worktrees[0].isLocked && !worktrees[0].isPrunable && !worktrees[0].isDetached)

        #expect(worktrees[1].isLinked)
        #expect(worktrees[1].path == "/work/app-feature x")
        #expect(worktrees[1].branchRef == "refs/heads/feature/x")
        #expect(worktrees[1].branchName == "feature/x")
        #expect(worktrees[1].lockReason == "being reviewed")

        #expect(worktrees[2].isDetached && worktrees[2].branchRef == nil)
        #expect(worktrees[2].lockReason == "")
        #expect(worktrees[2].isLocked)

        #expect(worktrees[3].prunableReason == "gitdir file points to non-existent location")

        // -z 下路径原样（含换行），未知属性忽略。
        #expect(worktrees[4].path == "/work/line\nbreak")
        #expect(worktrees[4].isPrunable && worktrees[4].prunableReason == "")
    }

    @Test("worktree list -z：裸仓库主工作树没有 HEAD / branch；空输出")
    func bareAndEmpty() {
        let worktrees = GitWorktreeParser.parse(data(["worktree /srv/app.git", "bare", ""]))
        #expect(worktrees.count == 1)
        #expect(worktrees[0].isBare && worktrees[0].isMain)
        #expect(worktrees[0].head == nil && worktrees[0].branchName == nil)
        #expect(GitWorktreeParser.parse(Data()).isEmpty)
    }

    @Test("worktree：参数固定为 --porcelain -z")
    func worktreeArguments() {
        #expect(GitWorktreeParser.arguments == ["worktree", "list", "--porcelain", "-z"])
    }

    @Test("默认路径：<父目录>/<仓库>-<分支>，/ 换成 -，已存在时加序号")
    func defaultPath() {
        let main = URL(fileURLWithPath: "/work/uGit", isDirectory: true)
        #expect(GitWorktreeParser.defaultPath(mainWorktree: main, branch: "feature/login", exists: { _ in false }) == "/work/uGit-feature-login")
        let taken: Set<String> = ["/work/uGit-fix", "/work/uGit-fix-2"]
        #expect(GitWorktreeParser.defaultPath(mainWorktree: main, branch: "fix", exists: taken.contains) == "/work/uGit-fix-3")
        #expect(GitWorktreeParser.defaultPath(mainWorktree: main, branch: "", exists: { _ in false }) == "/work/uGit")
    }

    @Test("config --list -z：值可含换行 / 等号；布尔简写没有值；子节保留大小写")
    func configList() {
        let output = Data("core.bare\nfalse\0core.ignorecase\0remote.Origin.url\nhttps://h/x.git\0alias.lg\nlog --graph\n--oneline\0user.name\nA = B\0".utf8)
        let entries = GitConfigListParser.parse(output)
        #expect(entries.count == 5)
        #expect(entries[0] == GitConfigEntry(key: "core.bare", value: "false"))
        #expect(entries[1] == GitConfigEntry(key: "core.ignorecase", value: nil))
        #expect(entries[2].section == "remote")
        #expect(entries[2].subsection == "Origin")
        #expect(entries[2].name == "url")
        #expect(entries[3].value == "log --graph\n--oneline")
        #expect(entries[4].value == "A = B")
        #expect(entries[4].subsection == nil)
        #expect(GitConfigEntry(key: "remote.feature/x.y.url", value: "u").subsection == "feature/x.y")
    }

    @Test("config 参数：只读指定文件，-z")
    func configArguments() {
        let file = URL(fileURLWithPath: "/tmp/x/config")
        #expect(GitConfigListParser.arguments(file: file) == ["config", "--file", "/tmp/x/config", "--list", "-z"])
    }

    @Test("graph 参数：topo 序；全部引用时排除 stash / prefetch 且 --exclude 在 --all 之前；指定修订时按序只给这些修订")
    func graphArguments() {
        let all = GitLogParser.graphArguments(revisions: [])
        #expect(Array(all.prefix(GitLogParser.arguments.count)) == GitLogParser.arguments)
        #expect(all.contains("--topo-order"))
        let allIndex = all.firstIndex(of: "--all")
        let stashIndex = all.firstIndex(of: "--exclude=refs/stash")
        let prefetchIndex = all.firstIndex(of: "--exclude=refs/prefetch/*")
        #expect(allIndex != nil && stashIndex != nil && prefetchIndex != nil)
        if let allIndex, let stashIndex, let prefetchIndex {
            #expect(stashIndex < allIndex && prefetchIndex < allIndex)
        }

        let branch = GitLogParser.graphArguments(revisions: ["refs/heads/main"])
        #expect(branch.last == "refs/heads/main")
        #expect(!branch.contains("--all"))

        let several = GitLogParser.graphArguments(revisions: ["abc123", "refs/heads/main"])
        #expect(Array(several.suffix(2)) == ["abc123", "refs/heads/main"])
        #expect(!several.contains("--all") && !several.contains { $0.hasPrefix("--exclude") })
        #expect(GitLogParser.graphBatchSize == 100)
    }
}
