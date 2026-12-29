import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 卡片顶部的「进行中」状态条：合并 / 变基 / 拣选 / 还原停在中途时显示，带冲突数与继续 / 中止。
struct OperationBanner: View {
    let repository: RepositoryModel
    let state: GitOperationState

    static let height: CGFloat = 40

    var body: some View {
        AppKitPane(make: { OperationBannerView(repository: repository, state: state) }, update: { $0.show(state) })
            .id(ObjectIdentifier(repository))
            .frame(height: Self.height)
    }
}

private final class OperationBannerView: NSView {
    private let state: DialogState<GitOperationState>
    private var observation: UDObservation?

    init(repository: RepositoryModel, state initial: GitOperationState) {
        let state = DialogState(initial)
        self.state = state
        super.init(frame: .zero)
        let title = UDLabel(style: UDTextStyle(size: 12.5, line: 18, weight: .medium), lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        let progress = UDLabel(style: .note, lines: 1, yieldsWidth: true)
        progress.cell?.setAccessibilityIdentifier("operation-banner-progress")
        let abort = UDButtonView(String(localized: "中止"), style: .ghost, height: 26) { repository.confirmAbortOperation() }
        let skip = UDButtonView(String(localized: "跳过此提交"), style: .secondary, height: 26) { repository.skipRebaseStep() }
        // 标记都清掉的冲突文件在继续前自动暂存（同 Desktop），不用逐个「标记为已解决」。
        let proceed = UDButtonView("", height: 26) { repository.continueOperation() }
        pin(UDDialogStack.row([UDSymbolView("arrow.triangle.merge", size: 12, weight: .semibold, color: UDNSColor.caution), title, progress, UDDialogStack.spacer(), abort, skip, proceed],
                              spacing: UD.Space.sm), vertical: 0, horizontal: UD.Space.lg)
        observation = UDObservation {
            // 冲突进度：每次 status 刷新（含外部编辑器改文件触发的）时重数各文件剩下的冲突标记。
            let conflicts = repository.changes.conflictSummary, current = state.value
            title.text = Self.title(current)
            title.toolTip = title.text
            progress.text = conflicts.bannerText
            progress.color = conflicts.allReady ? UDNSColor.success : UDNSColor.caution
            skip.isHidden = current.kind != .rebase
            proceed.title = Self.continueTitle(current)
            proceed.toolTip = conflicts.blockReason ?? (conflicts.readyPaths.isEmpty
                ? proceed.title : String(localized: "会先将 \(conflicts.readyPaths.count) 个已清除冲突标记的文件标记为已解决"))
            for button in [abort, skip] { button.isEnabled = !repository.isBusy }
            proceed.isEnabled = conflicts.allReady && !repository.isBusy
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ state: GitOperationState) { if self.state.value != state { self.state.value = state } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.caution.withAlphaComponent(0.10).setFill()
        bounds.fill()
    }

    private static func title(_ state: GitOperationState) -> String {
        switch state {
        case .merge(let info):
            if let source = info.sourceDescription {
                return String(localized: "正在合并 \(source)")
            }
            return String(localized: "正在合并 \(String(info.head.prefix(7)))")
        case .rebase(let info):
            var text = String(localized: "正在变基 \(info.branch ?? String(localized: "分离头指针"))")
            if let step = info.step, let total = info.total {
                text += "（\(step)/\(total)）"
            }
            return text
        case .cherryPick(let head):
            return String(localized: "正在拣选 \(String((head ?? "").prefix(7)))")
        case .revert(let head):
            return String(localized: "正在还原 \(String((head ?? "").prefix(7)))")
        }
    }

    private static func continueTitle(_ state: GitOperationState) -> String {
        state.kind == .merge ? String(localized: "提交合并") : String(localized: "继续")
    }
}
