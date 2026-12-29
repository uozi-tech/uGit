import AppKit
import GitKit
import UDesignKit

/// 底栏左边（执行中）：两行文字（进度与正在清理的仓库；正在做的一步、没删成的数）+ 进度条 + 「取消」。
/// 文字一栏定宽，换步骤时进度条不跟着伸缩。取消后按钮变成「正在停止…」（不能再点），等正在做的那一项 / 那一批做完。
final class CleanupApplyProgressView: NSView {
    private let title = UDLabel(style: UDTextStyle(size: 12, line: 17, weight: .medium), lines: 1, yieldsWidth: true)
    private let failed = UDLabel(style: .label, color: UDNSColor.warning, lines: 1)
    private let detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let bar = UDLinearBarView(height: 4)
    private let cancel: UDButtonView

    init(onCancel: @escaping () -> Void) {
        cancel = UDButtonView(String(localized: "取消"), style: .secondary, height: 28, onPress: onCancel)
        super.init(frame: .zero)
        cancel.keyEquivalent = "\u{1b}"
        cancel.toolTip = String(localized: "做完正在进行的这一步就停下，之后的不再开始；已经删掉的不会恢复（分支 10 秒内可撤销）（Esc 或 ⌘.）")
        cancel.setAccessibilityIdentifier("cleanup-cancel-apply")
        bar.setAccessibilityElement(false)
        let texts = UDDialogStack.group([title, UDDialogStack.row([failed, detail, UDDialogStack.spacer()], spacing: UD.Space.xs)], spacing: 2)
        let width = texts.widthAnchor.constraint(equalToConstant: 360)
        width.priority = .init(485)
        width.isActive = true
        title.cell?.setAccessibilityIdentifier("cleanup-apply-progress")
        bar.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        pin(UDDialogStack.row([texts, bar, cancel], spacing: UD.Space.md))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ progress: CleanupModel.ApplyProgress) {
        title.text = CleanupApplyText.title(progress)
        failed.isHidden = progress.failed == 0
        failed.text = String(localized: "\(progress.failed) 项未删除") + " ·"
        detail.text = CleanupApplyText.detail(progress)
        bar.progress = progress.fraction
        cancel.title = progress.isCancelling ? String(localized: "正在停止…") : String(localized: "取消")
        cancel.isLoading = progress.isCancelling
        cancel.isEnabled = !progress.isCancelling
    }

    /// ⌘.：macOS 里「停止」的惯用快捷键，同 Esc（一个按钮只能挂一个快捷键）。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if !isHiddenOrHasHiddenAncestor, cancel.isEnabled, event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command, event.charactersIgnoringModifiers == "." {
            cancel.performClick(nil)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}
