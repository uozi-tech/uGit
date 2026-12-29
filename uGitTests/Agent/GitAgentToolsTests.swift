import AgentKit
import AgentProviders
import AgentRuntime
import Foundation
import GitKit
import Testing
@testable import uGit

/// 内置助手的 git 工具与审批（计划 §6.1）：读工具自动、写工具要确认、「永远人工」不可绕过、仓库只读开关。
@Suite("助手 git 工具")
struct GitAgentToolsTests {
    @Test("永远人工确认的 git 命令：强推、删远端分支、reset --hard、clean -f、改写历史")
    func alwaysManual() {
        let manual: [[String]] = [
            ["push", "--force"], ["push", "-f", "origin", "main"], ["push", "--force-with-lease=main"],
            ["push", "origin", "+main"], ["push", "origin", ":old"], ["push", "--delete", "origin", "x"],
            ["reset", "--hard", "HEAD~1"], ["clean", "-fd"], ["clean", "--force"],
            ["commit", "--amend", "-m", "x"], ["rebase", "-i", "HEAD~3"], ["filter-branch"], ["branch", "-D", "topic"],
            ["-C", "/tmp", "push", "-f"], ["-c", "user.name=x", "reset", "--hard"],
        ]
        for args in manual {
            #expect(GitAgentTools.isAlwaysManual(args), "\(args)")
        }
        let normal: [[String]] = [
            ["push"], ["push", "origin", "main"], ["reset", "HEAD", "a.txt"], ["clean", "-n"], ["commit", "-m", "x"],
            ["status"], ["log", "--oneline"], ["branch", "-d", "merged"], [],
        ]
        for args in normal {
            #expect(!GitAgentTools.isAlwaysManual(args), "\(args)")
        }
    }

    @Test("run_git 的只读判定（规则在 GitCommandRules，详见 RunGitRulesTests）")
    func runGitReadOnly() {
        #expect(RunGitTool.isReadOnly(["status"]))
        #expect(RunGitTool.isReadOnly(["log", "-5", "--oneline"]))
        #expect(RunGitTool.isReadOnly(["diff", "HEAD~1"]))
        #expect(!RunGitTool.isReadOnly(["commit", "-m", "x"]))
        #expect(!RunGitTool.isReadOnly(["push"]))
        #expect(!RunGitTool.isReadOnly([]))
    }

    @Test("审批要求：读工具不问；写工具 ask；amend / 强推 / 危险 run_git 永远人工")
    func approvalRequirements() {
        let tools = Dictionary(uniqueKeysWithValues: GitAgentTools.all(readOnly: false).map { ($0.schema.name, $0) })
        for name in ["repo_status", "git_log", "git_diff", "show_commit", "blame", "list_branches", "list_worktrees",
                     "draft_commit_message", "ci_status", "list_pull_requests"] {
            #expect(tools[name]?.approvalRequirement(arguments: "{}") == AgentToolApprovalRequirement.none, "\(name)")
        }
        guard case .ask(let subject)? = tools["commit"]?.approvalRequirement(arguments: #"{"summary":"Fix x","description":"why"}"#) else {
            Issue.record("commit 应当先问用户")
            return
        }
        #expect(subject?.hasPrefix("git commit") == true)
        #expect(subject?.contains("Fix x") == true && subject?.contains("why") == true, "确认卡上要有完整说明")
        #expect(tools["commit"]?.approvalRequirement(arguments: #"{"summary":"x","amend":true}"#) == .alwaysManual)
        #expect(tools["push"]?.approvalRequirement(arguments: "{}") == .ask(subject: "git push"))
        #expect(tools["push"]?.approvalRequirement(arguments: #"{"force":true}"#) == .alwaysManual)
        #expect(tools["run_git"]?.approvalRequirement(arguments: #"{"args":["status"]}"#) == .ask(subject: "git status"))
        #expect(tools["run_git"]?.approvalRequirement(arguments: #"{"args":["reset","--hard"]}"#) == .alwaysManual)
        for name in ["stage", "unstage", "create_branch", "checkout", "stash", "fetch", "pull"] {
            guard case .ask = tools[name]?.approvalRequirement(arguments: #"{"paths":["a"],"name":"b","action":"push"}"#) else {
                Issue.record("\(name) 应当先问用户")
                continue
            }
        }
    }

    @Test("只读模式：写工具不注册，只剩读工具与 run_git")
    func readOnlyRegistry() {
        let all = Set(GitAgentTools.all(readOnly: false).map(\.schema.name))
        let readOnly = Set(GitAgentTools.all(readOnly: true).map(\.schema.name))
        #expect(readOnly.isSubset(of: all))
        for write in ["stage", "unstage", "commit", "create_branch", "checkout", "stash", "fetch", "pull", "push"] {
            #expect(all.contains(write), "\(write)")
            #expect(!readOnly.contains(write), "\(write)")
        }
        #expect(readOnly.contains("run_git"))
        #expect(readOnly.contains("git_diff"))
    }

    @Test("审批策略：run_git 只读命令直接放行；只读模式下其余一律拒；写工具交给用户")
    func approvalPolicy() async {
        func request(_ tool: String, _ arguments: String) -> AgentApprovalRequest {
            AgentApprovalRequest(toolCallID: UUID().uuidString, toolName: tool, arguments: arguments)
        }
        let normal = GitApprovalPolicy(readOnly: false)
        guard case .allow = await normal.evaluate(request("run_git", #"{"args":["log","-3"]}"#)) else {
            Issue.record("只读 git 命令应当直接放行")
            return
        }
        guard case .askUser = await normal.evaluate(request("run_git", #"{"args":["commit","-m","x"]}"#)) else {
            Issue.record("写 git 命令应当问用户")
            return
        }
        guard case .askUser = await normal.evaluate(request("stage", #"{"paths":["a"]}"#)) else {
            Issue.record("写工具应当问用户")
            return
        }

        let readOnly = GitApprovalPolicy(readOnly: true)
        guard case .allow = await readOnly.evaluate(request("run_git", #"{"args":["status"]}"#)) else {
            Issue.record("只读模式也放行只读命令")
            return
        }
        guard case .deny = await readOnly.evaluate(request("run_git", #"{"args":["checkout","-b","x"]}"#)) else {
            Issue.record("只读模式拒绝写命令")
            return
        }
        guard case .deny = await readOnly.evaluate(request("stage", "{}")) else {
            Issue.record("只读模式拒绝写工具")
            return
        }
    }

    @Test("run_git 在只读仓库里跑写命令：执行前就拒绝（「永远人工」跳过策略也绕不过去）")
    @MainActor
    func runGitRefusesWritesWhenReadOnly() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
        let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        defer { model.stop() }
        let context = GitAgentContext(root: url, client: fixture.environment.client, readOnly: true,
                                      bridge: AgentRepositoryBridge(repository: model, hosting: nil))
        let tool = RunGitTool()
        await #expect(throws: AgentToolFailure.self) {
            _ = try await tool.run(arguments: #"{"args":["reset","--hard","HEAD"]}"#, context: context)
        }
        await #expect(throws: AgentToolFailure.self) {
            _ = try await tool.run(arguments: #"{"args":["branch","topic"]}"#, context: context)
        }
        #expect(try await fixture.git("branch", "--list", "topic", in: url).isEmpty)
        let log = try await tool.run(arguments: #"{"args":["log","--format=%s"]}"#, context: context)
        #expect(log.content.contains("init"))
        #expect(!log.isError)
    }

    // MARK: - 2026-11-18 审查补的用例

    @Test("截断：按字符数截、不误伤多字节文本；超长时只保留开头并注明原始大小")
    func truncation() {
        #expect(GitAgentTools.truncated("short", limit: 10) == "short")
        // 3 万个汉字是 9 万字节，但没超 4 万字符：不该截。
        let cjk = String(repeating: "汉", count: 30_000)
        #expect(GitAgentTools.truncated(cjk, limit: 40_000) == cjk)
        let exact = String(repeating: "a", count: 40_000)
        #expect(GitAgentTools.truncated(exact, limit: 40_000) == exact)
        let long = String(repeating: "汉", count: 50_000)
        let cut = GitAgentTools.truncated(long, limit: 40_000)
        #expect(cut.hasPrefix(String(repeating: "汉", count: 40_000) + "\n…"))
        #expect(cut.contains("150000 字节"), "注明原始大小（字节）：\(cut.suffix(60))")
        #expect(cut.count < 40_100)
    }

    @MainActor
    private func makeContext(_ fixture: UIFixture, _ url: URL, readOnly: Bool = false) async throws -> (GitAgentContext, RepositoryModel) {
        let model = try await fixture.openRepository(url)
        let context = GitAgentContext(root: url, client: fixture.environment.client, readOnly: readOnly,
                                      bridge: AgentRepositoryBridge(repository: model, hosting: nil))
        return (context, model)
    }

    @Test("git_log 能按时间过滤（since / until）")
    @MainActor
    func gitLogDateFilters() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "a\n"], message: "only commit", in: url)
        let (context, model) = try await makeContext(fixture, url)
        defer { model.stop() }
        let tool = GitLogTool()
        #expect(tool.schema.parametersJSON.contains("\"since\"") && tool.schema.parametersJSON.contains("\"until\""))
        // 夹具把提交时间固定在 2026-01-01 起（`UIFixture.git`），所以用确定的日期边界。
        let all = try await tool.run(arguments: "{}", context: context)
        #expect(all.content.contains("only commit"))
        let after = try await tool.run(arguments: #"{"since":"2025-12-01"}"#, context: context)
        #expect(after.content.contains("only commit"))
        let window = try await tool.run(arguments: #"{"since":"2025-12-01","until":"2026-02-01"}"#, context: context)
        #expect(window.content.contains("only commit"))
        let later = try await tool.run(arguments: #"{"since":"2026-06-01"}"#, context: context)
        #expect(!later.content.contains("only commit"))
        let earlier = try await tool.run(arguments: #"{"until":"2025-12-01"}"#, context: context)
        #expect(!earlier.content.contains("only commit"))
    }

    @Test("stash list 只读、不用确认；其余动作照旧要确认")
    @MainActor
    func stashList() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
        let (context, model) = try await makeContext(fixture, url)
        defer { model.stop() }
        let tool = StashTool()
        #expect(tool.approvalRequirement(arguments: #"{"action":"list"}"#) == AgentToolApprovalRequirement.none)
        guard case .ask = tool.approvalRequirement(arguments: #"{"action":"pop"}"#) else {
            Issue.record("pop 应当先问用户")
            return
        }
        #expect(try await tool.run(arguments: #"{"action":"list"}"#, context: context).content == "没有储藏")
        try "changed\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("stash", "push", "-m", "work in progress", in: url)
        let listed = try await tool.run(arguments: #"{"action":"list"}"#, context: context)
        #expect(listed.content.hasPrefix("stash@{0} "))
        #expect(listed.content.contains("work in progress"))
    }

    /// 在 `main` 与 `topic` 上各改同一行再合并：留下一个冲突中的 `a.txt`。
    @MainActor
    private func makeConflict(_ fixture: UIFixture) async throws -> URL {
        let url = try await fixture.makeRepository("repo")
        try await fixture.git("config", "user.name", "uGit Tests", in: url)
        try await fixture.git("config", "user.email", "tests@ugit.invalid", in: url)
        try await fixture.commit(["a.txt": "base\n", "b.txt": "untouched\n"], message: "init", in: url)
        try await fixture.git("checkout", "--quiet", "-b", "topic", in: url)
        try await fixture.commit(["a.txt": "theirs\n"], message: "topic", in: url)
        try await fixture.git("checkout", "--quiet", "-", in: url)
        try await fixture.commit(["a.txt": "ours\n"], message: "main", in: url)
        _ = try? await fixture.git("merge", "--no-edit", "topic", in: url)
        return url
    }

    @Test("resolve_conflict 只能写正在冲突的文件；repo_status 报出进行中的合并")
    @MainActor
    func resolveConflictOnlyTouchesConflicts() async throws {
        let fixture = try UIFixture()
        let url = try await makeConflict(fixture)
        let (context, model) = try await makeContext(fixture, url)
        defer { model.stop() }
        #expect(await UIProbe.waitUntil { model.operationState != nil })

        let status = try await RepoStatusTool().run(arguments: "{}", context: context)
        #expect(status.content.hasPrefix("进行中的操作：合并\n"), "\(status.content)")
        #expect(status.content.contains("UU a.txt"))

        let tool = ResolveConflictTool()
        // 没冲突的文件：拒绝，内容原样。
        await #expect(throws: AgentToolFailure.self) {
            _ = try await tool.run(arguments: #"{"path":"b.txt","action":"write","content":"overwritten\n"}"#, context: context)
        }
        #expect(try String(contentsOf: url.appendingPathComponent("b.txt"), encoding: .utf8) == "untouched\n")

        let read = try await tool.run(arguments: #"{"path":"a.txt","action":"read"}"#, context: context)
        #expect(read.content.contains("<<<<<<< "))
        let written = try await tool.run(arguments: #"{"path":"a.txt","action":"write","content":"merged\n"}"#, context: context)
        #expect(!written.isError)
        #expect(try String(contentsOf: url.appendingPathComponent("a.txt"), encoding: .utf8) == "merged\n")
        #expect(try await fixture.environment.client.conflictedPaths(in: url).isEmpty)
    }
}
