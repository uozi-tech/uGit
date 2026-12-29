import AgentKit
import AgentRuntime
import Foundation
import GitKit
import UControlKit

/// 内置助手的 git 工具集（计划 §6.1）。读工具自动运行；写工具要用户确认；`push --force`、
/// `reset --hard`、`clean -f`、删远端分支、改写历史（amend / rebase）永远人工确认（`.alwaysManual`，
/// 审批策略与「本会话允许」都越不过去）。
///
/// 工具结果是给模型看的纯文本（截断到 `GitAgentTools.outputLimit`），失败作为 `isError` 交回。
nonisolated enum GitAgentTools {
    /// 单个工具结果的字符上限：大 diff 截断并附说明，避免一次把上下文撑爆。
    static let outputLimit = 40_000

    static func all(readOnly: Bool) -> [any AgentTool<GitAgentContext>] {
        // run_git 跑写命令时也算仓库上的写操作（只读命令不占用）。
        let runGit = RepositoryWriteTool(base: RunGitTool(repositoryReadOnly: readOnly)) { arguments in
            let args = (try? strings(GitAgentTools.arguments(arguments), "args")) ?? []
            return RunGitTool.isReadOnly(args) ? nil : String(localized: "助手正在运行 git \(args.first ?? "")…")
        }
        let read: [any AgentTool<GitAgentContext>] = [
            RepoStatusTool(), GitLogTool(), GitDiffTool(), ShowCommitTool(), BlameTool(), ListBranchesTool(),
            ListWorktreesTool(), runGit, DraftCommitMessageTool(), CIStatusTool(), ListPullRequestsTool(),
            DraftPullRequestTool(),
        ]
        guard !readOnly else { return read }
        func writing(_ tool: any AgentTool<GitAgentContext>, _ title: String) -> any AgentTool<GitAgentContext> {
            RepositoryWriteTool(base: tool) { _ in title }
        }
        let write: [any AgentTool<GitAgentContext>] = [
            writing(StageTool(unstage: false), String(localized: "助手正在暂存…")),
            writing(StageTool(unstage: true), String(localized: "助手正在取消暂存…")),
            writing(CommitTool(), String(localized: "助手正在提交…")),
            writing(CreateBranchTool(), String(localized: "助手正在新建分支…")),
            writing(CheckoutTool(), String(localized: "助手正在切换分支…")),
            RepositoryWriteTool(base: StashTool()) { arguments in
                let action = string((try? GitAgentTools.arguments(arguments)) ?? [:], "action")
                return action == "list" ? nil : String(localized: "助手正在操作储藏…")
            },
            writing(NetworkTool(kind: .fetch), String(localized: "助手正在获取…")),
            writing(NetworkTool(kind: .pull), String(localized: "助手正在拉取…")),
            writing(NetworkTool(kind: .push), String(localized: "助手正在推送…")),
            RepositoryWriteTool(base: ResolveConflictTool()) { arguments in
                let action = string((try? GitAgentTools.arguments(arguments)) ?? [:], "action")
                return action == "write" ? String(localized: "助手正在解决冲突…") : nil
            },
        ]
        return read + write
    }

    // MARK: - 共用

    static func arguments(_ json: String) throws -> [String: Any] {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            if json.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return [:] }
            throw AgentToolFailure("参数不是 JSON 对象")
        }
        return object
    }

    static func string(_ args: [String: Any], _ key: String) -> String? {
        guard let value = args[key] as? String else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func strings(_ args: [String: Any], _ key: String) -> [String] {
        (args[key] as? [Any])?.compactMap { $0 as? String }.filter { !$0.isEmpty } ?? []
    }

    /// 截到 `limit` 个字符。先比字节数（UTF-8 字符串上是 O(1)，字节数不超过就一定没超字符数），
    /// 超了也只走到第 `limit` 个字符为止——不为了报「原来多少字符」把几十 MB 的 diff 整个数一遍。
    static func truncated(_ text: String, limit: Int = outputLimit) -> String {
        let bytes = text.utf8.count
        guard bytes > limit, let end = text.index(text.startIndex, offsetBy: limit, limitedBy: text.endIndex),
              end < text.endIndex else { return text }
        return String(text[..<end]) + "\n…（输出过长已截断：只保留前 \(limit) 个字符，原 \(bytes) 字节；可缩小范围或指定路径再查）"
    }

    /// 只读 git 命令（不抢可选锁），退出码非 0 也把输出交回。
    static func runRead(_ arguments: [String], context: GitAgentContext) async throws -> String {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = Set(0...255)
        let output = try await context.client.runner.run(["--no-pager", "-c", "color.ui=false"] + arguments, in: context.root, options: options)
        return render(output)
    }

    static func render(_ output: GitOutput) -> String {
        var text = output.stdoutString
        // hook 的颜色、`\r` 进度对模型只是噪声，也白占出站预算。stdout 不动（可能是文件内容）。
        let stderr = GitErrorPresentation.plainOutput(output.stderrString)
        if !stderr.isEmpty { text += (text.isEmpty ? "" : "\n") + "[stderr]\n" + stderr }
        if output.exitCode != 0 { text += "\n[exit \(output.exitCode)]" }
        return truncated(text.isEmpty ? "(无输出)" : text)
    }

    /// 仓库里的相对路径：越出仓库根、进 `.git/` 的拒绝（同命令行通道的规则）。
    static func repositoryPaths(_ paths: [String], context: GitAgentContext) throws -> [String] {
        try paths.map { path in
            do throws(ControlFailure) {
                return try ManagedRepositoryResolver.relativePath(path, inRepository: context.root.path)
            } catch {
                throw AgentToolFailure(error.message)
            }
        }
    }

    static func schema(_ name: String, _ description: String, _ properties: String, required: [String] = []) -> AgentToolSchema {
        let requiredJSON = required.map { "\"\($0)\"" }.joined(separator: ",")
        return AgentToolSchema(
            name: name, description: description,
            parametersJSON: "{\"type\":\"object\",\"properties\":{\(properties)},\"required\":[\(requiredJSON)]}")
    }

    static let reasonProperty = "\"reason\":{\"type\":\"string\",\"description\":\"一句话说明为什么要做这一步（显示在确认卡上）\"}"

    // MARK: - 永远人工确认的 git 命令

    /// `run_git` 的参数是不是「永远人工确认」那一类（规则见 `GitCommandRules.isAlwaysManual`）。
    static func isAlwaysManual(_ args: [String]) -> Bool {
        GitCommandRules.isAlwaysManual(args)
    }
}

// MARK: - 写操作登记

/// 包一层：这次调用会改仓库时（`title` 返回非 nil），经 `AgentRepositoryBridge.write` 占用仓库的 `activity`
/// ——状态栏显示「助手正在…」、与界面里的操作互斥、⌘Q 时退出确认算它在跑（`QuitGuard`）。
/// 名字、说明、审批要求原样转给被包的工具。
nonisolated struct RepositoryWriteTool: AgentTool {
    let base: any AgentTool<GitAgentContext>
    let title: @Sendable (String) -> String?

    init(base: any AgentTool<GitAgentContext>, title: @escaping @Sendable (String) -> String?) {
        self.base = base
        self.title = title
    }

    var schema: AgentToolSchema { base.schema }

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        base.approvalRequirement(arguments: arguments)
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        guard let title = title(arguments) else { return try await base.run(arguments: arguments, context: context) }
        let base = base
        return try await context.bridge.write(title) { try await base.run(arguments: arguments, context: context) }
    }
}

// MARK: - 读

nonisolated struct RepoStatusTool: AgentTool {
    let schema = GitAgentTools.schema("repo_status", "当前分支、上游与领先 / 落后、进行中的操作，以及已暂存 / 未暂存 / 未跟踪 / 冲突的文件。", "")

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        var text = try await GitAgentTools.runRead(["status", "--branch", "--porcelain=v1", "--untracked-files=all"], context: context)
        // `--porcelain` 的输出不报合并 / 变基这类进行中的操作（说明里答应了要有），从仓库状态补一行。
        if let operation = await context.bridge.operationInProgress() {
            text = "进行中的操作：\(operation)\n" + text
        }
        return AgentToolResult(content: text)
    }
}

nonisolated struct GitLogTool: AgentTool {
    let schema = GitAgentTools.schema(
        "git_log", "提交历史。可按路径、作者、时间、范围（如 main..feature）过滤。",
        "\"range\":{\"type\":\"string\"},\"paths\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"author\":{\"type\":\"string\"},"
            + "\"since\":{\"type\":\"string\",\"description\":\"只看这之后的提交：日期或相对时间，如 2026-11-01、1 week ago\"},"
            + "\"until\":{\"type\":\"string\",\"description\":\"只看这之前的提交，写法同 since\"},"
            + "\"limit\":{\"type\":\"integer\",\"description\":\"默认 30，最多 200\"}")

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        let limit = min(max((args["limit"] as? Int) ?? 30, 1), 200)
        var command = ["log", "--format=%h %ad %an%d%n    %s", "--date=short", "--max-count=\(limit)"]
        if let author = GitAgentTools.string(args, "author") { command.append("--author=\(author)") }
        // 值拼在 `--since=` 后面，不会被 git 当成另一个选项。
        if let since = GitAgentTools.string(args, "since") { command.append("--since=\(since)") }
        if let until = GitAgentTools.string(args, "until") { command.append("--until=\(until)") }
        if let range = GitAgentTools.string(args, "range") {
            guard !range.hasPrefix("-") else { throw AgentToolFailure("range 不能以 - 开头") }
            command.append(range)
        }
        command.append("--")
        command += try GitAgentTools.repositoryPaths(GitAgentTools.strings(args, "paths"), context: context)
        return AgentToolResult(content: try await GitAgentTools.runRead(command, context: context))
    }
}

nonisolated struct GitDiffTool: AgentTool {
    let schema = GitAgentTools.schema(
        "git_diff", "查看 diff：unstaged（工作区）、staged（暂存区）、commit（某个提交）、range（两个修订之间，如 main...feature）。大 diff 会截断，先看 stat 再按路径细看。",
        "\"target\":{\"type\":\"string\",\"enum\":[\"unstaged\",\"staged\",\"commit\",\"range\"]},\"revision\":{\"type\":\"string\",\"description\":\"commit 的修订或 range 的范围\"},\"paths\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}},\"stat\":{\"type\":\"boolean\",\"description\":\"只看文件统计\"}",
        required: ["target"])

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        let paths = try GitAgentTools.repositoryPaths(GitAgentTools.strings(args, "paths"), context: context)
        let stat = (args["stat"] as? Bool) == true ? ["--stat"] : []
        var command: [String]
        switch GitAgentTools.string(args, "target") ?? "unstaged" {
        case "staged":
            command = ["diff", "--cached"] + stat
        case "commit":
            guard let revision = GitAgentTools.string(args, "revision"), !revision.hasPrefix("-") else { throw AgentToolFailure("commit 需要 revision") }
            command = ["show", "--format=%H%n%an <%ae>%n%ad%n%n%B"] + stat + [revision]
        case "range":
            guard let revision = GitAgentTools.string(args, "revision"), !revision.hasPrefix("-") else { throw AgentToolFailure("range 需要 revision") }
            command = ["diff"] + stat + [revision]
        default:
            command = ["diff"] + stat
        }
        command += ["--"] + paths
        return AgentToolResult(content: try await GitAgentTools.runRead(command, context: context))
    }
}

nonisolated struct ShowCommitTool: AgentTool {
    let schema = GitAgentTools.schema("show_commit", "一个提交的说明与改动统计（要看完整补丁用 git_diff target=commit）。",
                                      "\"revision\":{\"type\":\"string\"}", required: ["revision"])

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        guard let revision = GitAgentTools.string(args, "revision"), !revision.hasPrefix("-") else { throw AgentToolFailure("缺少 revision") }
        return AgentToolResult(content: try await GitAgentTools.runRead(["show", "--stat", "--format=fuller", revision, "--"], context: context))
    }
}

nonisolated struct BlameTool: AgentTool {
    let schema = GitAgentTools.schema("blame", "逐行查看某个文件是谁、在哪个提交改的。可限定行号范围。",
                                      "\"path\":{\"type\":\"string\"},\"start\":{\"type\":\"integer\"},\"end\":{\"type\":\"integer\"},\"revision\":{\"type\":\"string\"}",
                                      required: ["path"])

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        guard let raw = GitAgentTools.string(args, "path") else { throw AgentToolFailure("缺少 path") }
        let path = try GitAgentTools.repositoryPaths([raw], context: context)[0]
        var command = ["blame", "--date=short"]
        if let start = args["start"] as? Int {
            let end = (args["end"] as? Int) ?? start + 50
            command.append("-L\(start),\(max(start, end))")
        }
        if let revision = GitAgentTools.string(args, "revision"), !revision.hasPrefix("-") { command.append(revision) }
        command += ["--", path]
        return AgentToolResult(content: try await GitAgentTools.runRead(command, context: context))
    }
}

nonisolated struct ListBranchesTool: AgentTool {
    let schema = GitAgentTools.schema("list_branches", "本地与远端分支（含上游与领先 / 落后）。", "")

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        AgentToolResult(content: try await GitAgentTools.runRead(["branch", "-a", "-vv"], context: context))
    }
}

nonisolated struct ListWorktreesTool: AgentTool {
    let schema = GitAgentTools.schema("list_worktrees", "这个仓库的全部 worktree。", "")

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        AgentToolResult(content: try await GitAgentTools.runRead(["worktree", "list"], context: context))
    }
}

/// 任意 git 命令。只读命令（`GitCommandRules.isReadOnly`：status / log / diff / show / blame / reflog …）自动运行；
/// 其余进审批；强推 / reset --hard / clean -f / 改写历史永远人工确认。只读模式下只放行只读命令。
nonisolated struct RunGitTool: AgentTool {
    /// 仓库开着只读模式（建工具表时定下；执行时还会再按 `context.readOnly` 查一遍）。
    var repositoryReadOnly = false

    let schema = GitAgentTools.schema(
        "run_git", "运行一条 git 命令（不含开头的 git），在当前仓库里执行。只读命令直接运行，其余需要用户确认。"
            + "有专用工具时优先用专用工具（推送 / 拉取 / 获取要用 push / pull / fetch：run_git 不带 uGit 里的账号凭据）。",
        "\"args\":{\"type\":\"array\",\"items\":{\"type\":\"string\"},\"description\":\"参数数组，如 [\\\"log\\\",\\\"-5\\\"]\"}," + GitAgentTools.reasonProperty,
        required: ["args"])

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        let args = (try? GitAgentTools.strings(GitAgentTools.arguments(arguments), "args")) ?? []
        let subject = "git " + ShellCommandApprovalPolicy.shellJoin(args)
        // 只读仓库里写命令反正要被拒：交给审批策略直接拒掉，不弹一张点了「允许」也跑不了的卡。
        return GitAgentTools.isAlwaysManual(args) && !repositoryReadOnly ? .alwaysManual : .ask(subject: subject)
    }

    static func isReadOnly(_ args: [String]) -> Bool {
        GitCommandRules.isReadOnly(args)
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = GitAgentTools.strings(try GitAgentTools.arguments(arguments), "args")
        guard !args.isEmpty else { throw AgentToolFailure("缺少 args") }
        let readOnly = Self.isReadOnly(args)
        if context.readOnly || repositoryReadOnly, !readOnly {
            throw AgentToolFailure("仓库处于只读模式，只能运行只读 git 命令")
        }
        var options = readOnly ? GitRunOptions.readOnly : GitRunOptions(environment: ["GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "true"])
        options.acceptedExitCodes = Set(0...255)
        options.timeout = .seconds(120)
        let output = try await context.client.runner.run(args, in: context.root, options: options)
        if !readOnly { await context.bridge.refresh() }
        return AgentToolResult(content: GitAgentTools.render(output), isError: output.exitCode != 0)
    }
}

nonisolated struct DraftCommitMessageTool: AgentTool {
    let schema = GitAgentTools.schema(
        "draft_commit_message", "用 uGit 配置的模型与提示词，根据暂存区写一条提交信息，并回填到提交编辑区（用户可以改；不会提交）。",
        "\"amend\":{\"type\":\"boolean\"}")

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let amend = (try GitAgentTools.arguments(arguments)["amend"] as? Bool) ?? false
        let (title, description) = try await context.bridge.draftCommitMessage(amend: amend)
        try await context.bridge.fillCommitMessage(summary: title, description: description ?? "")
        return AgentToolResult(content: "已回填到提交编辑区：\n\(title)" + (description.map { "\n\n\($0)" } ?? ""))
    }
}

nonisolated struct DraftPullRequestTool: AgentTool {
    let schema = GitAgentTools.schema(
        "draft_pull_request",
        "为当前分支起草 PR：按相对目标分支（base，缺省是仓库默认分支）的提交与 diff 用 uGit 配置的模型写标题和正文"
            + "（也可以直接给 title / body），填进 uGit 的新建 PR 表单并切到 PR 页。不会创建 PR，由用户在表单里确认。",
        "\"base\":{\"type\":\"string\"},\"title\":{\"type\":\"string\"},\"body\":{\"type\":\"string\"}")

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        let reply = try await context.bridge.draftPullRequest(
            base: GitAgentTools.string(args, "base"), title: GitAgentTools.string(args, "title"), body: GitAgentTools.string(args, "body"))
        return AgentToolResult(content: reply)
    }
}

nonisolated struct CIStatusTool: AgentTool {
    let schema = GitAgentTools.schema("ci_status", "托管平台上某个 ref（缺省当前分支）的 CI 汇总与每项检查。", "\"ref\":{\"type\":\"string\"}")

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let ref = GitAgentTools.string(try GitAgentTools.arguments(arguments), "ref")
        return AgentToolResult(content: try await context.bridge.ciStatus(ref: ref))
    }
}

nonisolated struct ListPullRequestsTool: AgentTool {
    let schema = GitAgentTools.schema("list_pull_requests", "托管平台上这个仓库打开着的 PR。", "")

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        AgentToolResult(content: try await context.bridge.pullRequests())
    }
}

// MARK: - 写

nonisolated struct StageTool: AgentTool {
    let unstage: Bool

    var schema: AgentToolSchema {
        GitAgentTools.schema(
            unstage ? "unstage" : "stage",
            unstage ? "把文件移出暂存区（不改工作区）。" : "暂存文件（含删除与未跟踪文件）。",
            "\"paths\":{\"type\":\"array\",\"items\":{\"type\":\"string\"}}," + GitAgentTools.reasonProperty, required: ["paths"])
    }

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        let paths = (try? GitAgentTools.strings(GitAgentTools.arguments(arguments), "paths")) ?? []
        return .ask(subject: (unstage ? "取消暂存：\n" : "暂存：\n") + paths.joined(separator: "\n"))
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let paths = try GitAgentTools.repositoryPaths(GitAgentTools.strings(try GitAgentTools.arguments(arguments), "paths"), context: context)
        guard !paths.isEmpty else { throw AgentToolFailure("缺少 paths") }
        if unstage {
            try await context.client.unstage(paths: paths, in: context.root)
        } else {
            try await context.client.stage(paths: paths, in: context.root)
        }
        await context.bridge.refresh()
        return AgentToolResult(content: (unstage ? "已取消暂存 " : "已暂存 ") + "\(paths.count) 个路径")
    }
}

nonisolated struct CommitTool: AgentTool {
    let schema = GitAgentTools.schema(
        "commit", "提交暂存区。确认卡上会显示完整说明。amend 会改写上一次提交，永远需要用户确认。",
        "\"summary\":{\"type\":\"string\"},\"description\":{\"type\":\"string\"},\"amend\":{\"type\":\"boolean\"}," + GitAgentTools.reasonProperty,
        required: ["summary"])

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        let args = (try? GitAgentTools.arguments(arguments)) ?? [:]
        let message = GitCommitMessage.compose(summary: GitAgentTools.string(args, "summary") ?? "", description: GitAgentTools.string(args, "description") ?? "")
        if (args["amend"] as? Bool) == true { return .alwaysManual }
        return .ask(subject: "git commit\n\n" + message)
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        guard let summary = GitAgentTools.string(args, "summary") else { throw AgentToolFailure("缺少 summary") }
        let message = GitCommitMessage.compose(summary: summary, description: GitAgentTools.string(args, "description") ?? "")
        let sha = try await context.client.commit(message: message, amend: (args["amend"] as? Bool) == true, in: context.root)
        await context.bridge.refresh()
        return AgentToolResult(content: "已提交 \(sha)")
    }
}

nonisolated struct CreateBranchTool: AgentTool {
    let schema = GitAgentTools.schema(
        "create_branch", "新建分支（可选起点），可同时切过去。",
        "\"name\":{\"type\":\"string\"},\"start_point\":{\"type\":\"string\"},\"checkout\":{\"type\":\"boolean\"}," + GitAgentTools.reasonProperty,
        required: ["name"])

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        let args = (try? GitAgentTools.arguments(arguments)) ?? [:]
        return .ask(subject: "新建分支 \(GitAgentTools.string(args, "name") ?? "")" + (GitAgentTools.string(args, "start_point").map { "（起点 \($0)）" } ?? ""))
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        guard let name = GitAgentTools.string(args, "name"), await context.client.isValidBranchName(name, in: context.root) else {
            throw AgentToolFailure("分支名无效")
        }
        try await context.client.createBranch(name, startPoint: GitAgentTools.string(args, "start_point"),
                                              checkout: (args["checkout"] as? Bool) ?? false, in: context.root)
        await context.bridge.refresh()
        return AgentToolResult(content: "已新建分支 \(name)")
    }
}

nonisolated struct CheckoutTool: AgentTool {
    let schema = GitAgentTools.schema("checkout", "切换到本地分支（工作区有冲突的改动时 git 会拒绝）。",
                                      "\"branch\":{\"type\":\"string\"}," + GitAgentTools.reasonProperty, required: ["branch"])

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        .ask(subject: "切换到 \(GitAgentTools.string((try? GitAgentTools.arguments(arguments)) ?? [:], "branch") ?? "")")
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        guard let branch = GitAgentTools.string(try GitAgentTools.arguments(arguments), "branch"), !branch.hasPrefix("-") else {
            throw AgentToolFailure("缺少 branch")
        }
        try await context.client.switchBranch(branch, in: context.root)
        await context.bridge.refresh()
        return AgentToolResult(content: "已切换到 \(branch)")
    }
}

nonisolated struct StashTool: AgentTool {
    let schema = GitAgentTools.schema(
        "stash", "储藏：list（列出，只读）、push（含未跟踪）、pop / apply（最近一条或按 index）。",
        "\"action\":{\"type\":\"string\",\"enum\":[\"list\",\"push\",\"pop\",\"apply\"]},\"message\":{\"type\":\"string\"},\"index\":{\"type\":\"integer\"}," + GitAgentTools.reasonProperty,
        required: ["action"])

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        let args = (try? GitAgentTools.arguments(arguments)) ?? [:]
        // 列出储藏是只读的，不用问。
        if GitAgentTools.string(args, "action") == "list" { return .none }
        return .ask(subject: "git stash \(GitAgentTools.string(args, "action") ?? "")" + ((args["index"] as? Int).map { " stash@{\($0)}" } ?? ""))
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        let action = GitAgentTools.string(args, "action") ?? "push"
        let result: String
        switch action {
        case "list":
            let stashes = try await context.client.stashes(in: context.root)
            let lines = stashes.map { "stash@{\($0.index)} \($0.sha.prefix(7)) \($0.message)" }
            return AgentToolResult(content: lines.isEmpty ? "没有储藏" : lines.joined(separator: "\n"))
        case "push":
            let sha = try await context.client.stashPush(message: GitAgentTools.string(args, "message"), in: context.root)
            result = sha.map { "已储藏 \($0.prefix(7))" } ?? "没有可储藏的改动"
        case "pop", "apply":
            let stashes = try await context.client.stashes(in: context.root)
            let index = (args["index"] as? Int) ?? 0
            guard stashes.indices.contains(index) else { throw AgentToolFailure("没有 stash@{\(index)}") }
            let sha = stashes[index].sha
            let outcome = action == "pop" ? try await context.client.stashPop(sha: sha, in: context.root)
                : try await context.client.stashApply(sha: sha, in: context.root)
            switch outcome {
            case .completed:
                result = "已\(action == "pop" ? "弹出" : "应用") stash@{\(index)}"
            case .conflicts(let files):
                // 冲突时 git 保留这条储藏；把冲突文件列给模型，别丢给它一个 Swift 枚举的调试输出。
                result = "应用 stash@{\(index)} 时有冲突（这条储藏还在），需要解决：\n" + files.joined(separator: "\n")
            }
        default:
            throw AgentToolFailure("不支持的 action：\(action)")
        }
        await context.bridge.refresh()
        return AgentToolResult(content: result)
    }
}

nonisolated struct NetworkTool: AgentTool {
    enum Kind { case fetch, pull, push }
    let kind: Kind

    var schema: AgentToolSchema {
        switch kind {
        case .fetch: GitAgentTools.schema("fetch", "从所有 remote 获取（用 uGit 里的账号凭据）。", GitAgentTools.reasonProperty)
        case .pull: GitAgentTools.schema("pull", "拉取当前分支的上游。", GitAgentTools.reasonProperty)
        case .push: GitAgentTools.schema("push", "推送当前分支（没有上游时顺带设置）。force 会覆盖远端历史，永远需要用户确认。",
                                         "\"force\":{\"type\":\"boolean\"}," + GitAgentTools.reasonProperty)
        }
    }

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        switch kind {
        case .fetch: return .ask(subject: "git fetch --all")
        case .pull: return .ask(subject: "git pull")
        case .push:
            let force = ((try? GitAgentTools.arguments(arguments))?["force"] as? Bool) == true
            return force ? .alwaysManual : .ask(subject: "git push")
        }
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let force = (try GitAgentTools.arguments(arguments)["force"] as? Bool) == true
        let message: String
        switch kind {
        case .fetch: message = try await context.bridge.network(.fetch)
        case .pull: message = try await context.bridge.network(.pull)
        case .push: message = try await context.bridge.network(.push(force: force))
        }
        await context.bridge.refresh()
        return AgentToolResult(content: message)
    }
}

/// 冲突：`read` 读出带冲突标记的文件；`write` 写入解决后的内容并标记为已解决（确认卡展示新内容）。
nonisolated struct ResolveConflictTool: AgentTool {
    let schema = GitAgentTools.schema(
        "resolve_conflict", "解决合并冲突（只对正在冲突的文件有效，冲突文件见 repo_status）。action=read 读出带 <<<<<<< 标记的文件；"
            + "action=write 用 content（完整的文件内容）覆盖文件并 git add 标记为已解决。",
        "\"path\":{\"type\":\"string\"},\"action\":{\"type\":\"string\",\"enum\":[\"read\",\"write\"]},\"content\":{\"type\":\"string\"}," + GitAgentTools.reasonProperty,
        required: ["path", "action"])

    func approvalRequirement(arguments: String) -> AgentToolApprovalRequirement {
        let args = (try? GitAgentTools.arguments(arguments)) ?? [:]
        guard GitAgentTools.string(args, "action") == "write" else { return .none }
        return .ask(subject: "写入并标记已解决：\(GitAgentTools.string(args, "path") ?? "")\n\n" + ((args["content"] as? String) ?? ""))
    }

    func run(arguments: String, context: GitAgentContext) async throws -> AgentToolResult {
        let args = try GitAgentTools.arguments(arguments)
        guard let raw = GitAgentTools.string(args, "path") else { throw AgentToolFailure("缺少 path") }
        let path = try GitAgentTools.repositoryPaths([raw], context: context)[0]
        let url = context.root.appendingPathComponent(path)
        if GitAgentTools.string(args, "action") == "write" {
            if context.readOnly { throw AgentToolFailure("仓库处于只读模式") }
            guard let content = args["content"] as? String else { throw AgentToolFailure("缺少 content") }
            if content.contains("<<<<<<< ") || content.contains(">>>>>>> ") {
                throw AgentToolFailure("content 里还有冲突标记，没有写入")
            }
            // 只写正在冲突的文件：这个工具是「解决冲突」，不是任意覆盖仓库里的文件。
            guard try await context.client.conflictedPaths(in: context.root).contains(path) else {
                throw AgentToolFailure("\(path) 不在冲突中，没有写入（resolve_conflict 只能写有冲突的文件）")
            }
            try content.write(to: url, atomically: true, encoding: .utf8)
            try await context.client.markResolved(paths: [path], in: context.root)
            await context.bridge.refresh()
            return AgentToolResult(content: "已写入并标记 \(path) 为已解决")
        }
        let text = try String(contentsOf: url, encoding: .utf8)
        return AgentToolResult(content: GitAgentTools.truncated(text))
    }
}
