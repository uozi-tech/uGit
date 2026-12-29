import Foundation
import GitKit
import UDesignKit

/// 「没有本地改动」页的版式判据（纯值，可单测）：整块内容限宽、在栏里竖向居中偏上；栏够高时在建议下面
/// 接一段「最近提交」，按剩余高度决定放几条，放不下就不放（小窗口只留建议，不靠滚动硬塞）。
nonisolated enum NoChangesLayout {
    /// 内容块的最大宽度。
    static let maxContentWidth: CGFloat = 640
    /// 栏窄于这个宽度：建议行的按钮换到文字下面，「最近提交」行不显示作者。
    static let compactWidth: CGFloat = 500
    /// 竖向留白里放在内容块上方的比例（0.5 = 正中）。偏上一点，视觉重心才不显得往下掉。
    static let topBias: CGFloat = 0.42
    static let horizontalPadding: CGFloat = 32
    static let verticalPadding: CGFloat = 24
    /// 标题、建议、最近提交三段之间的间距。
    static let sectionSpacing: CGFloat = 24

    /// 建议行首的图标方块，以及它和文字之间的空。
    static let tileSize: CGFloat = 30
    static let tileSpacing = UD.Space.lg
    /// 文字左缘离行左缘多远（行间细线从这里起）。
    static let textInset = tileSize + tileSpacing

    static let maxRecentCommits = 5
    static let commitRowHeight: CGFloat = 30
    /// 标题块（图标 + 标题 + 一句状态）的估算高度。
    static let headerHeight: CGFloat = 52
    /// 小节标题行（「接下来」「最近提交」）连同它下面的间距。
    static let sectionLabelHeight: CGFloat = 24
    /// 一条建议行的估算高度（标题 + 一行说明 + 上下留白）。
    static let suggestionRowHeight: CGFloat = 52

    /// 栏高 `height` 时「最近提交」放几条（0 = 整段不显示）。
    static func recentCommitLimit(height: CGFloat, suggestionCount: Int) -> Int {
        let fixed = verticalPadding * 2 + headerHeight + sectionSpacing
            + sectionLabelHeight + CGFloat(suggestionCount) * suggestionRowHeight
        let available = height - fixed - sectionSpacing - sectionLabelHeight
        guard available >= commitRowHeight else { return 0 }
        return min(maxRecentCommits, Int(available / commitRowHeight))
    }
}

/// 「最近提交」这一段的状态：没读到之前先占位（读到后内容块不跳），读不到 / 没有提交时整段不显示。
nonisolated enum NoChangesRecentCommits: Equatable {
    case hidden
    case loading
    case loaded([GitCommit])

    /// - Parameters:
    ///   - hasCommits: HEAD 已有提交（新仓库没有可列的）。
    ///   - commits: 历史页的列表（`git log HEAD`，新的在前）。
    ///   - hasLoaded: 历史至少读完过一次（成功或失败）。
    static func resolve(hasCommits: Bool, commits: [GitCommit], hasLoaded: Bool) -> NoChangesRecentCommits {
        guard hasCommits else { return .hidden }
        // 读失败时 `commits` 为空：这里只是顺带的信息，不报错，整段收起（历史页会显示原因和重试）。
        if commits.isEmpty { return hasLoaded ? .hidden : .loading }
        return .loaded(Array(commits.prefix(NoChangesLayout.maxRecentCommits)))
    }
}
