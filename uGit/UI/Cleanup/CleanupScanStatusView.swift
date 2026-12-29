import AppKit
import UDesignKit

/// 清理窗口「正在扫描 / 扫描已取消」的样子：
///
/// - `.prominent`：还没有任何结果（首次扫描、首次扫描被取消）——占满整张卡，居中。
/// - `.inline`：已经有结果（首次扫描中途已到的仓库、重扫、取消后留下的结果）——列表顶上一条。
///
/// 写明「正在扫描 3 / 12 个仓库」、正在扫哪些（多个时只列前两个，`CleanupScanText.runningSummary`），有进度就画进度条；
/// 动作位放「取消」或「重新扫描」。
final class CleanupScanStatusView: NSView {
    enum Style { case prominent, inline }

    struct Content {
        var title: String
        var detail: String?
        /// 0...1；nil = 没有进度条。
        var progress: Double?
        /// 转圈（扫描中）；取消之后的状态不转。
        var isSpinning = true
        var action: (title: String, run: () -> Void)?
    }

    private let title: UDLabel
    private let detail: UDLabel
    private let bar: UDLinearBarView
    private let spinner = NSProgressIndicator()
    private let stopped: UDSymbolView
    private let button: UDButtonView

    init(style: Style) {
        let isInline = style == .inline
        title = UDLabel(style: UDTextStyle(size: isInline ? 12 : 13, line: isInline ? 17 : 18, weight: .medium), color: isInline ? UDNSColor.text : UDNSColor.text2,
                        lines: isInline ? 1 : 0, yieldsWidth: true)
        detail = UDLabel(style: isInline ? .label : .note, color: UDNSColor.text3, lines: isInline ? 1 : 2, yieldsWidth: true)
        bar = UDLinearBarView(height: isInline ? 3 : 4)
        stopped = UDSymbolView("stop.circle", size: isInline ? 12 : 26, weight: isInline ? .regular : .light, color: isInline ? UDNSColor.text3 : UDNSColor.text4)
        button = UDButtonView("", style: .secondary, height: isInline ? 24 : 28)
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = isInline ? .mini : .small
        button.setAccessibilityIdentifier("cleanup-scan-action")
        if isInline {
            let texts = UDDialogStack.group([title, detail, bar], spacing: 3)
            texts.setHuggingPriority(.init(1), for: .horizontal)
            pin(BorderBoxView(UDDialogStack.row([spinner, stopped, texts, button], spacing: UD.Space.sm), inset: UD.Space.sm))
        } else {
            title.alignment = .center
            detail.alignment = .center
            let column = NSStackView(views: [spinner, stopped, title, bar, detail, button])
            column.orientation = .vertical
            column.alignment = .centerX
            column.spacing = UD.Space.md
            column.translatesAutoresizingMaskIntoConstraints = false
            addSubview(column)
            NSLayoutConstraint.activate([
                bar.widthAnchor.constraint(equalToConstant: 240), column.widthAnchor.constraint(lessThanOrEqualToConstant: 380),
                column.centerXAnchor.constraint(equalTo: centerXAnchor), column.centerYAnchor.constraint(equalTo: centerYAnchor),
                column.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: UD.Space.xl),
            ])
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("cleanup-scan-status")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ content: Content) {
        title.text = content.title
        detail.text = content.detail ?? ""
        detail.toolTip = content.detail
        detail.isHidden = content.detail?.isEmpty != false
        bar.isHidden = content.progress == nil
        bar.progress = content.progress ?? 0
        spinner.isHidden = !content.isSpinning
        if content.isSpinning { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        stopped.isHidden = content.isSpinning
        button.isHidden = content.action == nil
        button.title = content.action?.title ?? ""
        button.onPress = content.action?.run
    }
}

/// 扫描状态的文字（纯函数，可单测）。
nonisolated enum CleanupScanText {
    /// 「正在扫描 3 / 12 个仓库」/「正在重新扫描 3 / 12 个仓库」。
    static func progressTitle(completed: Int, total: Int, initial: Bool) -> String {
        initial
            ? String(localized: "正在扫描 \(String(completed)) / \(String(total)) 个仓库")
            : String(localized: "正在重新扫描 \(String(completed)) / \(String(total)) 个仓库")
    }

    /// 正在扫的仓库：一个写名字，两个都写，再多只写前两个加「等 N 个」（一行放得下）。
    static func runningSummary(_ running: [String]) -> String? {
        switch running.count {
        case 0: return nil
        case 1: return String(localized: "正在扫：\(running[0])")
        case 2: return String(localized: "正在扫：\(running[0])、\(running[1])")
        default: return String(localized: "正在扫：\(running[0])、\(running[1]) 等 \(running.count) 个")
        }
    }

    /// 首次扫描整卡状态里的说明：扫的范围；先获取远端时提醒要多等一会儿。
    static func scopeDetail(scope: String, fetchFirst: Bool) -> String {
        fetchFirst
            ? String(localized: "范围：\(scope)。会先获取远端并读取 PR，可能要多等一会儿。")
            : String(localized: "范围：\(scope)")
    }
}
