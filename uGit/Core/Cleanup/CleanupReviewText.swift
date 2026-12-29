import Foundation

/// 面板执行结果的文字（纯函数，可单测）。
enum CleanupReviewText {
    /// 与命令行应答的 `message` 同一个说法。
    static func headline(_ summary: CleanupCenter.Summary) -> String {
        let attempted = summary.total - summary.skipped
        if summary.cancelled {
            return summary.deleted == 0
                ? String(localized: "已取消，没有删除任何内容")
                : String(localized: "已取消：清理了 \(summary.deleted) / \(attempted) 项")
        }
        guard summary.deleted > 0 else { return String(localized: "没有删除任何内容") }
        return summary.directories > 0
            ? String(localized: "已清理 \(summary.deleted) 项（分支 \(summary.branches)、工作树 \(summary.worktrees)、目录 \(summary.directories)）")
            : String(localized: "已清理 \(summary.deleted) 项（分支 \(summary.branches)、工作树 \(summary.worktrees)）")
    }

    /// 没删的项按原因计数，「·」分隔；都删了返回 `nil`。
    static func counts(_ summary: CleanupCenter.Summary) -> String? {
        var parts: [String] = []
        for status in ["stale", "refused", "failed", "missing", "unsupported"] {
            guard let count = summary.notDeleted[status], count > 0 else { continue }
            let part: String = switch status {
            case "stale": String(localized: "\(count) 项扫描后有变化，已跳过")
            case "refused": String(localized: "\(count) 项被拒绝")
            case "failed": String(localized: "\(count) 项失败")
            case "missing": String(localized: "\(count) 项找不到")
            default: String(localized: "\(count) 项不支持")
            }
            parts.append(part)
        }
        for (status, count) in summary.notDeleted.sorted(by: { $0.key < $1.key })
        where !["stale", "refused", "failed", "missing", "unsupported"].contains(status) && count > 0 {
            parts.append(String(localized: "\(count) 项未删除（\(status)）"))
        }
        if summary.notStarted > 0 { parts.append(String(localized: "\(summary.notStarted) 项因取消没有开始")) }
        if summary.skipped > 0 { parts.append(String(localized: "\(summary.skipped) 项没有勾选")) }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// 怎么找回删掉的东西。
    static func restoreHints(_ summary: CleanupCenter.Summary) -> [String] {
        var hints: [String] = []
        if !summary.logEntries.isEmpty {
            hints.append(String(localized: "删除的分支可以恢复：ugitctl cleanup log 查看清理记录，ugitctl cleanup undo <记录 id> 恢复。"))
        }
        if summary.worktrees > 0 {
            hints.append(String(localized: "工作树里没提交的改动和未跟踪的文件已先归档（保留 30 天），按归档目录里的说明恢复。"))
        }
        if summary.directories > 0 {
            hints.append(String(localized: "目录已移到废纸篓，可以从废纸篓放回。"))
        }
        return hints
    }

    /// 行尾的结果。
    static func label(_ outcome: CleanupCenter.ItemOutcome) -> String {
        switch outcome {
        case .deleted: String(localized: "已删除")
        case .skipped: String(localized: "未勾选")
        case .notStarted: String(localized: "未开始")
        case .notDeleted: String(localized: "未删除")
        }
    }
}
