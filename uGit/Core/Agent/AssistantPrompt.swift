import Foundation
import GitKit

/// 内置助手的 system prompt：每一步重建（仓库、分支、进行中的操作、改动概况、当前页与选中的文件 / 提交、只读模式）。
nonisolated enum AssistantPrompt {
    struct Snapshot: Sendable, Equatable {
        var repositoryPath: String
        var repositoryTitle: String
        var branch: String?
        var upstream: String?
        var ahead: Int = 0
        var behind: Int = 0
        var operation: String?
        var staged: Int = 0
        var unstaged: Int = 0
        var untracked: Int = 0
        var conflicted: Int = 0
        var section: String
        var selectedFile: String?
        var selectedCommit: String?
        var readOnly: Bool
        /// 今天的日期（`2026-11-18`）；nil 时不写。
        var today: String?
    }

    static func build(_ snapshot: Snapshot) -> String {
        var lines: [String] = [
            "你是 uGit（macOS 上的 Git 客户端）内置的 Git 助手。用中文回答，简洁、具体。",
            "你通过工具读取和操作当前仓库。先用读工具弄清楚情况再动手；不要编造提交、分支或文件内容。",
            "写操作（暂存、提交、切分支、储藏、获取 / 拉取 / 推送、解决冲突）会弹出确认卡由用户决定；",
            "强推、reset --hard、clean -f、删除远端分支、改写已有提交（amend / rebase）永远需要用户逐次确认。",
            "用户拒绝时不要换个方式绕过去，说明情况并给出建议。",
            "工具输出过长会截断：大 diff 先用 git_diff 的 stat 看文件统计，再按 paths 细看；较早的工具输出可能被折叠，需要细节时重新调用。",
            "",
            "# 当前仓库",
            "- 路径：\(snapshot.repositoryPath)（\(snapshot.repositoryTitle)）",
            "- 分支：\(snapshot.branch ?? "分离头指针")" + (snapshot.upstream.map { "，上游 \($0)，领先 \(snapshot.ahead) / 落后 \(snapshot.behind)" } ?? "，没有上游"),
            "- 改动：已暂存 \(snapshot.staged)，未暂存 \(snapshot.unstaged)，未跟踪 \(snapshot.untracked)，冲突 \(snapshot.conflicted)",
        ]
        if let operation = snapshot.operation { lines.append("- 进行中：\(operation)") }
        lines.append("- 用户正在看：\(snapshot.section)")
        if let today = snapshot.today { lines.append("- 今天：\(today)") }
        if let file = snapshot.selectedFile { lines.append("- 选中的文件：\(file)") }
        if let commit = snapshot.selectedCommit { lines.append("- 选中的提交：\(commit)") }
        if snapshot.readOnly {
            lines.append("- **只读模式**：只能读，不能改动仓库（写工具不可用，run_git 只放行只读命令）。")
        }
        return lines.joined(separator: "\n")
    }
}
