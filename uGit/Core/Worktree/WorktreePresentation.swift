import Foundation
import GitKit

/// 工作树页的展示规则（纯函数，便于测试）：认出自动生成的名字、列表行的标题与副标题、行尾三列。
nonisolated enum WorktreeNaming {
    /// 末段十六进制至少这么长才算「生成的」（`agent-a3f9` 这种短的不算）。
    static let minimumHexLength = 6
    /// 缩短后末段十六进制留几位。
    static let shortHexLength = 7

    /// 名字看不出用途：形如 `agent-ad9f1a2b011a3fca5`（若干纯字母词 + 一段带数字的十六进制）、一段十六进制、UUID。
    /// AI 工具开的工作树（`.claude/worktrees/agent-…`）多是这样；分支名多半是同一串（`worktree-agent-…`）。
    static func looksGenerated(_ name: String) -> Bool {
        if UUID(uuidString: name) != nil { return true }
        let parts = name.split(whereSeparator: { $0 == "-" || $0 == "_" }).map(String.init)
        guard let last = parts.last, isHexToken(last) else { return false }
        return parts.dropLast().allSatisfy { $0.allSatisfy(\.isLetter) }
    }

    /// 缩短生成的名字：末段十六进制只留 7 位（`agent-ad9f1a2`），UUID 留前 8 位。别的名字原样返回。
    static func shortName(_ name: String) -> String {
        if UUID(uuidString: name) != nil { return String(name.prefix(8)) }
        guard looksGenerated(name) else { return name }
        let start = name.lastIndex(where: { $0 == "-" || $0 == "_" }).map { name.index(after: $0) } ?? name.startIndex
        let tail = name[start...]
        guard tail.count > shortHexLength else { return name }
        return String(name[..<start]) + tail.prefix(shortHexLength)
    }

    /// 分支名与工作树名实质相同（副标题里不再重复分支）：小写、`/` 换成 `-`、去掉 `worktree-` / `wt-` 前缀后相同，
    /// 或者工作树名就是 uGit 默认的目录名 `<仓库>-<分支>`。
    static func branch(_ branch: String, matches name: String, repository: String?) -> Bool {
        let branch = normalize(branch)
        let name = normalize(name)
        if branch == name { return true }
        guard let repository else { return false }
        return name == normalize(repository) + "-" + branch
    }

    /// 工作树在默认位置：uGit 新建时的默认目录（主工作树旁边的 `<仓库>-<分支>`）、主工作树旁边的
    /// `<仓库>-worktrees/` 里，或主工作树下 AI 工具与常见约定的目录（`.claude/worktrees` 等，同清理功能）。
    /// 在默认位置的不在列表里显示路径。
    static func isInDefaultLocation(_ path: String, mainWorktree: String) -> Bool {
        let main = URL(fileURLWithPath: mainWorktree).standardizedFileURL
        let worktree = URL(fileURLWithPath: path).standardizedFileURL
        let parent = worktree.deletingLastPathComponent().path
        let mainParent = main.deletingLastPathComponent().path
        let repository = main.lastPathComponent
        if parent == mainParent && worktree.lastPathComponent.hasPrefix(repository + "-") { return true }
        if parent == (mainParent as NSString).appendingPathComponent(repository + "-worktrees") { return true }
        return GitCleanupPolicy.defaultOrphanDirectoryContainers.contains {
            parent == (main.path as NSString).appendingPathComponent($0)
        }
    }

    private static func isHexToken(_ token: String) -> Bool {
        token.count >= minimumHexLength && token.allSatisfy(\.isHexDigit) && token.contains(where: \.isNumber)
    }

    private static func normalize(_ value: String) -> String {
        var value = value.lowercased().replacingOccurrences(of: "/", with: "-")
        for prefix in ["worktree-", "wt-"] where value.hasPrefix(prefix) {
            value.removeFirst(prefix.count)
        }
        return value
    }
}

/// 工作树列表一行的标题与副标题。
///
/// - 主标题是工作树名；名字是自动生成的（`WorktreeNaming.looksGenerated`）且读到了最后一次提交时，
///   主标题换成提交标题、副标题第一段放缩短的名字；
/// - 副标题：分支名（与工作树名实质相同时省略；分离 HEAD 时是短 SHA）· 最后提交的相对时间
///   · 路径（只在不在默认位置时，主工作树不显示）。
nonisolated struct WorktreeRowText: Equatable {
    enum Part: Equatable {
        /// 缩短的工作树名（等宽）。
        case name(String)
        /// 分支名（等宽）。
        case branch(String)
        /// 分离 HEAD 的短 SHA（等宽）。
        case sha(String)
        /// 最后一次提交的时间（界面格式化成相对时间）。
        case time(Date)
        /// 工作树路径（界面只显示所在目录、缩写 `~`，完整路径在悬停提示里）。
        case path(String)
    }

    var title: String
    /// 主标题是最后一次提交的标题（不是工作树名）。
    var titleIsCommitSubject: Bool
    var parts: [Part]

    static func make(_ worktree: GitWorktree, mainWorktree: String?, lastCommitSubject: String?,
                     lastCommitDate: Date?) -> WorktreeRowText {
        let name = worktree.displayName
        let subject = lastCommitSubject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let generated = !worktree.isMain && !subject.isEmpty && WorktreeNaming.looksGenerated(name)
        var parts: [Part] = []
        if generated { parts.append(.name(WorktreeNaming.shortName(name))) }
        let repository = mainWorktree.map { ($0 as NSString).lastPathComponent }
        if let branch = worktree.branchName {
            if !WorktreeNaming.branch(branch, matches: name, repository: repository) { parts.append(.branch(branch)) }
        } else if let head = worktree.head {
            parts.append(.sha(String(head.prefix(7))))
        }
        if let lastCommitDate { parts.append(.time(lastCommitDate)) }
        if !worktree.isMain, let mainWorktree, !WorktreeNaming.isInDefaultLocation(worktree.path, mainWorktree: mainWorktree) {
            parts.append(.path(worktree.path))
        }
        return WorktreeRowText(title: generated ? subject : name, titleIsCommitSubject: generated, parts: parts)
    }
}

/// 工作树行尾的状态：未提交文件数 / 相对基准分支的 `↑独有` / `↓落后`，各占一列。读不到或为 0 的列留空
/// （不拿 0 冒充「没有」也不显示 0），列宽固定、右对齐，↓ 永远在同一竖线上。
nonisolated struct WorktreeRowIndicator: Equatable {
    var counts: GitBranchStatus.AheadBehind?
    var baseName: String?
    /// 未提交的文件数；读不到为 `nil`。
    var changeCount: Int?

    var changesText: String? { changeCount.flatMap { $0 > 0 ? String($0) : nil } }
    var aheadText: String? { counts.flatMap { $0.ahead > 0 ? "↑\($0.ahead)" : nil } }
    var behindText: String? { counts.flatMap { $0.behind > 0 ? "↓\($0.behind)" : nil } }

    /// 无障碍标签与悬停提示；什么都没有时为 nil。
    var summary: String? {
        var parts: [String] = []
        if let counts, let baseName, aheadText != nil || behindText != nil {
            parts.append(String(localized: "相对 \(baseName) 领先 \(counts.ahead)、落后 \(counts.behind) 个提交"))
        }
        if let changeCount, changeCount > 0 { parts.append(String(localized: "\(changeCount) 个文件未提交")) }
        return parts.isEmpty ? nil : parts.joined(separator: String(localized: "，"))
    }
}

/// 列表里哪几列要占位：整张列表都没有的列不画，有的列每一行都占同样的宽度。
nonisolated struct WorktreeIndicatorColumns: Equatable {
    var changes = false
    var ahead = false
    var behind = false

    static func of(_ indicators: [WorktreeRowIndicator]) -> WorktreeIndicatorColumns {
        WorktreeIndicatorColumns(
            changes: indicators.contains { $0.changesText != nil },
            ahead: indicators.contains { $0.aheadText != nil },
            behind: indicators.contains { $0.behindText != nil }
        )
    }
}

/// 概览「相对 <基准>」卡片下面那句整话。
nonisolated enum WorktreeBaseSentence {
    static func text(base: String, ahead: Int, behind: Int) -> String {
        switch (ahead, behind) {
        case (0, 0): String(localized: "与 \(base) 相同")
        case (let ahead, 0): String(localized: "领先 \(base) \(ahead) 个提交（都还没进 \(base)）")
        case (0, let behind): String(localized: "落后 \(base) \(behind) 个提交（没有独有提交）")
        case (let ahead, let behind): String(localized: "领先 \(base) \(ahead) 个、落后 \(behind) 个提交")
        }
    }
}
