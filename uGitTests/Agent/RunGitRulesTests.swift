import AgentKit
import AgentRuntime
import Foundation
import GitKit
import Testing
@testable import uGit

/// `run_git` 的命令分级：哪些能不问就跑（只读）、哪些永远人工确认。
///
/// 只读判定是安全边界——判成只读的命令不弹确认卡、只读模式下也放行，所以宁可多问，不能放过
/// 「看着只读、其实能写文件 / 执行命令 / 读到仓库外面」的写法。
@Suite("run_git 分级")
struct RunGitRulesTests {
    private func policyAllows(_ args: [String], readOnly: Bool = false) async -> Bool {
        let data = try! JSONSerialization.data(withJSONObject: ["args": args])
        let request = AgentApprovalRequest(toolCallID: UUID().uuidString, toolName: "run_git",
                                           arguments: String(decoding: data, as: UTF8.self))
        if case .allow = await GitApprovalPolicy(readOnly: readOnly).evaluate(request) { return true }
        return false
    }

    @Test("能执行命令、写文件、读到仓库外面的写法不算只读：不自动放行")
    func escapesAreNotReadOnly() async {
        let escapes: [[String]] = [
            // `-C` 换目录：能读到磁盘上别的仓库。
            ["-C", "/", "status"], ["-C", "/Users/someone/other", "log", "-5"], ["--no-pager", "-C", "..", "show"],
            // `git grep -O<命令>`：把匹配到的文件交给「分页器」，等于执行任意命令。
            ["grep", "-Otouch /tmp/x", "a"], ["grep", "-nOsh", "a"], ["grep", "--open-files-in-pager=sh", "a"],
            ["grep", "--open-files-in-pager", "a"],
            // `--no-index`：比较 / 搜索仓库外的任意文件。
            ["diff", "--no-index", "/dev/null", "/etc/hosts"], ["grep", "--no-index", "x", "/etc"],
            // 写文件、外部 diff 程序、读任意文件当内容。
            ["log", "--output=/tmp/x"], ["diff", "--output", "/tmp/x"], ["show", "--ext-diff"],
            ["blame", "--contents", "/etc/hosts", "a.txt"], ["blame", "--contents=/etc/hosts", "a.txt"],
            // 改配置、换仓库目录的全局选项。
            ["-c", "core.pager=sh", "log"], ["--git-dir=/tmp/x/.git", "log"], ["--work-tree", "/", "status"],
            ["--exec-path=/tmp", "status"],
        ]
        for args in escapes {
            #expect(!RunGitTool.isReadOnly(args), "\(args)")
            #expect(!(await policyAllows(args)), "策略不该自动放行 \(args)")
            #expect(!(await policyAllows(args, readOnly: true)), "只读模式也不该放行 \(args)")
        }
    }

    @Test("git grep -O 真的会执行命令（所以它不能算只读）")
    @MainActor
    func grepPagerExecutes() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "needle\n"], message: "init", in: url)
        let marker = fixture.scratch.appendingPathComponent("executed-by-grep")
        let args = ["grep", "-Otouch \(marker.path)", "needle"]
        // git 自己的行为：`-O` 后面的东西当命令跑（这里只在临时目录里 touch 一个文件）。
        _ = try? await fixture.git("grep", "-Otouch \(marker.path)", "needle", in: url)
        #expect(FileManager.default.fileExists(atPath: marker.path), "前提：git 把 -O 的值当命令执行")
        // 所以助手不能把它当只读命令自动跑。
        #expect(!RunGitTool.isReadOnly(args))
        #expect(RunGitTool().approvalRequirement(arguments: #"{"args":["grep","-Otouch /tmp/x","needle"]}"#) != .none)
    }

    @Test("真正只读的命令照常放行")
    func plainReadsStayReadOnly() async {
        let reads: [[String]] = [
            ["status"], ["status", "--short", "--branch"], ["log", "-5", "--oneline"], ["log", "--since=1 week ago", "--", "src"],
            ["diff", "HEAD~1"], ["diff", "--stat", "main...topic"], ["show", "HEAD:README.md"], ["--no-pager", "log", "-1"],
            ["blame", "-L", "1,20", "a.txt"], ["grep", "-n", "TODO"], ["grep", "-e", "foo", "--", "src"],
            ["ls-files"], ["rev-parse", "HEAD"], ["describe", "--tags"], ["branch", "-a", "-vv"], ["tag", "--list"],
            ["remote", "-v"], ["stash", "list"],
        ]
        for args in reads {
            #expect(RunGitTool.isReadOnly(args), "\(args)")
            #expect(await policyAllows(args), "\(args)")
        }
    }

    @Test("只读的查询命令不用逐条确认：reflog、rev-list、stash show、按条件列分支 / tag……")
    func moreReadOnlyQueries() async {
        let reads: [[String]] = [
            ["reflog"], ["reflog", "show", "main"], ["rev-list", "--count", "HEAD"], ["merge-base", "main", "topic"],
            ["cat-file", "-p", "HEAD"], ["for-each-ref", "--sort=-committerdate", "refs/heads"], ["show-ref"],
            ["stash", "show", "-p", "stash@{0}"], ["worktree", "list"], ["remote", "get-url", "origin"],
            ["branch", "--contains", "abc123"], ["branch", "-r", "--merged", "main"], ["branch", "--list", "feature/*"],
            ["tag", "-l", "v1.*"], ["tag", "-n5", "--sort=-creatordate"], ["tag", "--contains", "HEAD"],
        ]
        for args in reads {
            #expect(RunGitTool.isReadOnly(args), "\(args)")
            #expect(await policyAllows(args), "\(args)")
        }
    }

    @Test("会改仓库、联网、读配置或提到凭据的命令仍要确认")
    func writesStillAsk() async {
        let writes: [[String]] = [
            ["branch", "topic"], ["branch", "-a", "topic"], ["branch", "-m", "old", "new"], ["tag", "v1.0"], ["tag", "-d", "v1.0"],
            ["reflog", "expire", "--all"], ["reflog", "delete", "HEAD@{1}"], ["stash", "drop"], ["stash", "pop"], ["stash"],
            ["remote", "add", "x", "https://example.invalid/x.git"], ["remote", "show", "origin"], ["ls-remote"],
            ["config", "--get", "user.email"], ["worktree", "add", "../x"], ["checkout", "main"], ["fetch"],
            // 隐式的 --no-index：有路径指向工作区外。
            ["diff", "/etc/hosts", "/etc/passwd"], ["diff", "../other/a.txt", "a.txt"],
            // 提到凭据：输出会发给模型服务，先让用户看一眼。
            ["show", "HEAD:.env"], ["grep", "password"], ["log", "--", "config/secrets.yml"],
            [],
        ]
        for args in writes {
            #expect(!RunGitTool.isReadOnly(args), "\(args)")
            #expect(!(await policyAllows(args)), "\(args)")
        }
        // 修订范围里的 `..` 不是路径。
        #expect(RunGitTool.isReadOnly(["diff", "main..topic"]))
        #expect(RunGitTool.isReadOnly(["diff", "HEAD~2", "--", "src/a.swift"]))
    }

    @Test("丢掉未提交改动的写法也是「永远人工」；只读仓库里不弹注定被拒的确认卡")
    func discardingChangesIsManual() async {
        for args in [["checkout", "-f", "main"], ["checkout", "--force"], ["switch", "--discard-changes", "main"],
                     ["stash", "drop"], ["stash", "clear"]] {
            #expect(GitAgentTools.isAlwaysManual(args), "\(args)")
        }
        for args in [["checkout", "main"], ["checkout", "-b", "topic"], ["switch", "-c", "topic"], ["stash", "list"], ["stash", "pop"]] {
            #expect(!GitAgentTools.isAlwaysManual(args), "\(args)")
        }
        // 只读仓库：危险命令不走「永远人工」（那会跳过策略、弹一张点了也跑不了的卡），交给策略直接拒。
        let arguments = #"{"args":["reset","--hard"]}"#
        #expect(RunGitTool().approvalRequirement(arguments: arguments) == .alwaysManual)
        #expect(RunGitTool(repositoryReadOnly: true).approvalRequirement(arguments: arguments) == .ask(subject: "git reset --hard"))
        let request = AgentApprovalRequest(toolCallID: "c1", toolName: "run_git", arguments: arguments)
        guard case .deny = await GitApprovalPolicy(readOnly: true).evaluate(request) else {
            Issue.record("只读模式应当直接拒绝")
            return
        }
    }

    @Test("强推写成合并短旗标也是「永远人工」")
    func combinedShortFlagsAreManual() {
        for args in [["push", "-uf", "origin", "main"], ["push", "-fu"], ["push", "-vf"], ["push", "-d", "origin", "old"],
                     ["branch", "-d", "--force", "topic"], ["branch", "-df", "topic"]] {
            #expect(GitAgentTools.isAlwaysManual(args), "\(args)")
        }
        for args in [["push", "-u", "origin", "main"], ["push", "-v"], ["push", "-o", "ci.skip"], ["branch", "-d", "merged"]] {
            #expect(!GitAgentTools.isAlwaysManual(args), "\(args)")
        }
    }
}
