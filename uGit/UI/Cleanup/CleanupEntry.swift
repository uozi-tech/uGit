import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 打开「清理分支与工作树」窗口并指定范围（同 `OpenWindowAction` 的用法）。按值比较时永远相等：
/// 环境里换一个新闭包不该让读它的视图重算。
struct OpenCleanupAction: Equatable {
    var handler: @MainActor (CleanupModel.Scope) -> Void = { _ in }

    @MainActor func callAsFunction(_ scope: CleanupModel.Scope) { handler(scope) }

    static func == (lhs: Self, rhs: Self) -> Bool { true }
}

extension EnvironmentValues {
    /// 主窗口的 `WindowRoot` 接上；工作树页 / 分支页的入口用。
    @Entry var openCleanup = OpenCleanupAction()
}

/// 工作树页 / 分支页标题栏上的「清理已合并…」入口：打开清理窗口，范围限定为本仓库。
final class CleanupEntryButtonView: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel, openCleanup: OpenCleanupAction) {
        super.init(frame: .zero)
        let button = UDIconButtonView(systemImage: "wand.and.sparkles", side: 24, accessibilityName: String(localized: "清理已合并的分支与工作树")) {
            openCleanup(.repository(repository.root.path))
        }
        pin(button)
        observation = UDObservation {
            // 扫过（分支页 / 工作树页出现过）才知道有几项可清理。
            let count = repository.cleanupHints.safeCount
            button.toolTip = count > 0 ? String(localized: "清理已合并的分支与工作树…（\(count) 项可清理）") : String(localized: "清理已合并的分支与工作树…")
            button.setAccessibilityValue(count > 0 ? String(localized: "\(count) 项可清理") : nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 分支页 / 工作树页行上的「已合并」标记（`CleanupHints`）。能直接清理的用成功色；提交已合并但还要确认的
/// （比如检出它的工作树有改动）用提醒色。行里自绘，这里只给说明文字。
enum CleanupMergedBadge {
    static func help(_ hint: CleanupHints.Hint, base: String?) -> String {
        let reasons = hint.reasons.map { CleanupPresentation.reason($0.rawValue) }.joined(separator: String(localized: "、"))
        let lead = hint.verdict == .safe
            ? (base.map { String(localized: "已合并到 \($0)，可以清理") } ?? String(localized: "已合并，可以清理"))
            : (base.map { String(localized: "提交已合并到 \($0)，清理前需要确认") } ?? String(localized: "提交已合并，清理前需要确认"))
        return reasons.isEmpty ? lead : "\(lead)：\(reasons)"
    }
}
