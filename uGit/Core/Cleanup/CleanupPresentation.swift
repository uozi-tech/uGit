import Foundation
import GitKit

/// 清理结论与原因码的界面文案（GitKit 只给 rawValue）。命令行的审阅面板与以后的清理窗口共用。
nonisolated enum CleanupPresentation {
    static func verdict(_ rawValue: String) -> String {
        switch GitCleanupVerdict(rawValue: rawValue) {
        case .safe: String(localized: "可清理")
        case .review: String(localized: "需确认")
        case .keep: String(localized: "保留")
        case nil: rawValue
        }
    }

    /// 列表行的图标（SF Symbol）。
    static func symbol(kind: String) -> String {
        switch kind {
        case "worktree": "folder"
        case "directory": "questionmark.folder"
        case "remote_branch": "cloud"
        default: "arrow.triangle.branch"
        }
    }

    static func reason(_ rawValue: String) -> String {
        guard let reason = GitCleanupReason(rawValue: rawValue) else { return rawValue }
        return switch reason {
        case .mergedAncestor: String(localized: "已合并")
        case .patchEquivalent: String(localized: "等价提交已在主分支")
        case .contentInBase: String(localized: "内容已在主分支")
        case .pullRequestMerged: String(localized: "PR 已合并")
        case .uniqueCommits: String(localized: "有未合并的提交")
        case .orphanHistory: String(localized: "与主分支无共同祖先")
        case .upstreamGone: String(localized: "远端分支已删除")
        case .recentActivity: String(localized: "最近有提交")
        case .prunable: String(localized: "目录已不存在")
        case .ignoredOnly: String(localized: "只剩忽略的文件")
        case .uncommittedLanded: String(localized: "未提交的改动已在主分支")
        case .uncommittedUnlanded: String(localized: "有未提交的改动")
        case .protectedDefault: String(localized: "默认分支")
        case .protectedPattern: String(localized: "受保护的分支")
        case .currentHead: String(localized: "当前分支")
        case .checkedOut: String(localized: "检出在工作树中")
        case .mainWorktree: String(localized: "主工作树")
        case .locked: String(localized: "已锁定")
        case .openPullRequest: String(localized: "有打开的 PR")
        case .inUse: String(localized: "正在使用")
        case .evidenceUnavailable: String(localized: "无法判断")
        case .orphanDirectory: String(localized: "不属于任何工作树的目录")
        case .otherRepository: String(localized: "别的仓库")
        }
    }
}
