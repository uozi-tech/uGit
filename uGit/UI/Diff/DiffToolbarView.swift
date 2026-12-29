import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// diff 工具条的尺寸：一行、控件同高（查找钮、空白下拉、分段控件）。
nonisolated enum DiffToolbarMetrics {
    static let rowHeight: CGFloat = 28
    static let controlHeight: CGFloat = 24
    /// 工具条比这窄时分段控件只留图标。
    static let compactWidth: CGFloat = 560
    /// 工具条右端还有调用方的动作（更改页）时，比这窄就把控件与动作都收成图标。
    static let compactWidthWithActions: CGFloat = 760
}

/// diff 工具条左边的文件标题。历史 / 图谱 / 储藏页只给路径；更改页再带状态字母与分区名（「未暂存」等）。
struct DiffToolbarHeader {
    /// 当前文件的路径（更改页的重命名是「原路径 → 新路径」）；nil 时显示 `placeholder`。
    var path: String?
    var placeholder = String(localized: "未选择文件")
    /// 路径前的状态徽标（M / A / D …）。
    var statusCode: Character?
    /// 路径后的灰色说明（分区名）。
    var detail: String?
}

/// 工具条最右的一个动作（更改页的暂存 / 取消暂存 / 丢弃）。
struct DiffToolbarAction {
    var title: String
    var systemImage: String
    var style: UDButtonKind = .secondary
    var disabled = false
    var run: () -> Void
}

/// 工具条一行：左边文件标题（中间截断）与 +/−，右边查找、空白、统一 / 并排（图片是四种看法，SVG 加文本 / 图片）和调用方的动作。
/// 有内容（或正在为某个文件加载）时才有右边的控件；控件统一 `DiffToolbarMetrics.controlHeight` 高，窄了收成图标。
final class DiffToolbarView: NSView {
    /// SwiftUI 那边每次重算送进来的值；`slot` 与偏好的变化自己观察。
    struct Input {
        var header: DiffToolbarHeader?
        var actions: [DiffToolbarAction] = []
        var onFind: () -> Void = {}
    }

    private let slot: DiffSlot
    private let preferences: DiffPreferences
    private var input = Input()
    private let title = DiffTitleView()
    private let source: UDSegmentedView<Bool>
    private let imageMode: UDSegmentedView<DiffImageMode>
    private let find: UDGlyphButtonView
    private let whitespace: UDPickerView<GitDiffWhitespace>
    private let viewMode: UDSegmentedView<DiffViewMode>
    private let actionRow = UDDialogStack.row([], spacing: UD.Space.xs)
    private var shownActions: [String] = []
    private var isCompact = false
    private var observation: UDObservation?

    init(slot: DiffSlot, preferences: DiffPreferences) {
        self.slot = slot
        self.preferences = preferences
        let font = UDNSFont.font(11.5, weight: .medium), height = DiffToolbarMetrics.controlHeight
        source = UDSegmentedView(selection: false, options: [(false, String(localized: "文本")), (true, String(localized: "图片"))], font: font, height: height) {
            slot.setPrefersImage($0)
        }
        source.toolTip = String(localized: "SVG 可以按文本或按图片比较")
        imageMode = UDSegmentedView(selection: preferences.imageMode, options: DiffImageMode.allCases.map { ($0, $0.title) }, font: font, height: height) {
            preferences.imageMode = $0
        }
        find = UDGlyphButtonView(icon: .sf("magnifyingglass"), size: CGSize(width: height + 2, height: height), help: String(localized: "在 diff 中查找（⌘F）"))
        find.setAccessibilityLabel(String(localized: "查找"))
        whitespace = UDPickerView(selection: preferences.whitespace, options: GitDiffWhitespace.allCases.map { ($0, $0.title) }, menuWidth: 230,
                                  menuAlignment: .trailing, height: height, accessibilityName: String(localized: "空白")) { preferences.whitespace = $0 }
        whitespace.menuHead = String(localized: "比较时的空白处理")
        whitespace.toolTip = String(localized: "忽略空白时不能按行暂存")
        viewMode = UDSegmentedView(selection: preferences.viewMode, options: [(.unified, String(localized: "统一")), (.split, String(localized: "并排"))],
                                   font: font, height: height) { preferences.viewMode = $0 }
        viewMode.toolTip = String(localized: "统一视图 / 左旧右新的并排视图")
        super.init(frame: .zero)
        find.onPress = { [weak self] in self?.input.onFind() }
        // 路径先让，控件保持完整。
        for control in [source, imageMode, find, whitespace, viewMode] as [NSView] { control.setContentCompressionResistancePriority(.init(493), for: .horizontal) }
        let row = UDDialogStack.row([title, UDDialogStack.spacer(), source, imageMode, find, whitespace, viewMode, actionRow], spacing: UD.Space.xs)
        row.setCustomSpacing(UD.Space.sm, after: viewMode)
        pin(row)
        heightAnchor.constraint(equalToConstant: DiffToolbarMetrics.rowHeight).isActive = true
        observation = UDObservation { [weak self] in self?.refresh() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ input: Input) {
        self.input = input
        updateCompact()
        refresh()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if updateCompact() { refresh() }
    }

    /// 只在跨过阈值时变，拖栏宽不逐像素重排。
    @discardableResult
    private func updateCompact() -> Bool {
        guard bounds.width > 0 else { return false }
        let compact = bounds.width < (input.actions.isEmpty ? DiffToolbarMetrics.compactWidth : DiffToolbarMetrics.compactWidthWithActions)
        guard compact != isCompact else { return false }
        isCompact = compact
        source.symbol = compact ? { $0 ? "photo" : "doc.plaintext" } : nil
        viewMode.symbol = compact ? { $0 == .split ? "square.split.2x1" : "square.split.1x2" } : nil
        return true
    }

    // MARK: - 内容

    private var loadedContent: DiffContent? {
        if case .loaded(let content) = slot.state { return content }
        return nil
    }

    private var isSVG: Bool {
        guard let path = slot.request?.paths.last ?? slot.state.textLayout?.file.path else { return false }
        return DiffImageFormat.canShowAsImage(path)
    }

    /// 有没有右边的控件；空态 / 储藏页的占位不需要。
    static func hasControls(_ slot: DiffSlot) -> Bool {
        switch slot.state {
        case .idle, .failed: return false
        case .loading: return slot.request != nil
        case .loaded(let content):
            switch content {
            case .text, .image: return true
            case .empty: return slot.request != nil && slot.whitespace != .none
            default:
                guard let path = slot.request?.paths.last else { return false }
                return DiffImageFormat.canShowAsImage(path)
            }
        }
    }

    private var hasTextControls: Bool {
        switch loadedContent {
        case .text: true
        case .empty: slot.whitespace != .none
        case nil: slot.request != nil
        default: false
        }
    }

    private func refresh() {
        let layout = slot.state.textLayout, hasControls = Self.hasControls(slot)
        title.isHidden = input.header == nil
        if let header = input.header { title.show(header, stats: layout.map { ($0.addedCount, $0.removedCount) }) }

        source.isHidden = !(hasControls && isSVG && slot.request != nil)
        source.selection = slot.prefersImage
        if case .image(let pair) = loadedContent, pair.old?.decoded == true, pair.new?.decoded == true { imageMode.isHidden = false } else { imageMode.isHidden = true }
        imageMode.selection = preferences.imageMode

        let hasText = hasControls && hasTextControls
        for control in [find, viewMode] as [NSView] { control.isHidden = !hasText }
        find.isEnabled = layout != nil
        viewMode.selection = preferences.viewMode
        whitespace.isHidden = !hasText || slot.request == nil
        whitespace.selection = preferences.whitespace
        let compact = isCompact
        whitespace.buttonLabel = { $0 == .none || compact ? String(localized: "空白") : String(localized: "忽略空白") }
        whitespace.labelColor = preferences.whitespace == .none ? UDNSColor.text2 : UDNSColor.accentInk
        refreshActions()
    }

    private func refreshActions() {
        let shown = input.actions.map { "\($0.title)|\($0.systemImage)|\($0.style)|\(isCompact)" }
        if shown != shownActions {
            shownActions = shown
            actionRow.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for (index, action) in input.actions.enumerated() {
                let run = { [weak self] in
                    guard let self, input.actions.indices.contains(index) else { return }
                    input.actions[index].run()
                }
                let button: NSButton = isCompact
                    ? UDGlyphButtonView(icon: .sf(action.systemImage), size: CGSize(width: DiffToolbarMetrics.controlHeight + 2, height: DiffToolbarMetrics.controlHeight),
                                        help: action.title, onPress: run)
                    : UDButtonView(action.title, style: action.style, height: DiffToolbarMetrics.controlHeight, onPress: run)
                button.setContentCompressionResistancePriority(.init(493), for: .horizontal)
                actionRow.addArrangedSubview(button)
            }
            actionRow.isHidden = shown.isEmpty
        }
        for (view, action) in zip(actionRow.arrangedSubviews, input.actions) { (view as? NSButton)?.isEnabled = !action.disabled }
    }
}

/// 工具条左边的文件标题：[状态徽标] 路径（中间截断）[分区名] +增 −删。没有路径时是灰色占位。
final class DiffTitleView: NSView {
    private let badge = FileStatusBadgeView()
    private let path = UDLabel(style: .code, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private let stats = DiffStatView()

    init() {
        super.init(frame: .zero)
        let row = UDDialogStack.row([badge, path, detail, stats], spacing: UD.Space.xs)
        row.setCustomSpacing(UD.Space.sm, after: detail)
        pin(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ header: DiffToolbarHeader, stats counts: (added: Int, removed: Int)? = nil) {
        badge.isHidden = header.path == nil || header.statusCode == nil
        if let code = header.statusCode { badge.code = code }
        path.text = header.path ?? header.placeholder
        path.style = header.path == nil ? .label : .code
        path.color = header.path == nil ? UDNSColor.text3 : UDNSColor.text
        path.isSelectable = header.path != nil
        path.toolTip = header.path
        detail.text = header.detail ?? ""
        detail.isHidden = header.path == nil || header.detail == nil
        stats.isHidden = header.path == nil || counts == nil
        if let counts { stats.show(added: counts.added, removed: counts.removed) }
    }
}

/// `+12 −3` 的增删统计；读屏是一句话，不逐个念符号。
final class DiffStatView: NSView {
    private let added = UDLabel(style: .metric, color: UDNSColor.success, lines: 1)
    private let removed = UDLabel(style: .metric, color: UDNSColor.danger, lines: 1)

    init() {
        super.init(frame: .zero)
        for label in [added, removed] { label.setContentCompressionResistancePriority(.init(491), for: .horizontal) }
        pin(UDDialogStack.row([added, removed], spacing: UD.Space.xs))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityChildren([])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(added addedCount: Int, removed removedCount: Int) {
        added.text = "+\(addedCount)"
        removed.text = "−\(removedCount)"
        setAccessibilityLabel(String(localized: "增加 \(addedCount) 行，删除 \(removedCount) 行"))
    }
}

/// diff 下方的一行：按行操作的按钮，或为什么不能按行操作。
final class DiffLineActionBar: NSView {
    private let message = UDLabel(style: .label, color: UDNSColor.text3, lines: 2)
    private let discard = UDButtonView(String(localized: "丢弃所选…"), style: .ghost, height: 26)
    private let unstage = UDButtonView(String(localized: "取消暂存所选"), style: .secondary, height: 26)
    private let stage = UDButtonView(String(localized: "暂存所选"), height: 26)

    init() {
        super.init(frame: .zero)
        message.setContentHuggingPriority(.init(1), for: .horizontal)
        pin(UDDialogStack.row([message, discard, unstage, stage], spacing: UD.Space.sm))
        heightAnchor.constraint(equalToConstant: 26).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// - Parameter blocked: 不能按行操作的原因；有它就不给按钮。
    func show(blocked: String?, lines: Set<GitDiffLineID>, actions: DiffLineActions?, isBusy: Bool) {
        message.text = blocked ?? String(localized: "已选 \(lines.count) 行改动")
        message.color = blocked == nil ? UDNSColor.text2 : UDNSColor.text3
        let actions = blocked == nil ? actions : nil
        discard.isHidden = actions?.canDiscard != true
        unstage.isHidden = actions?.canUnstage != true
        stage.isHidden = actions?.canStage != true
        discard.onPress = { actions?.perform(.discard, lines) }
        unstage.onPress = { actions?.perform(.unstage, lines) }
        stage.onPress = { actions?.perform(.stage, lines) }
        for button in [discard, unstage, stage] { button.isEnabled = !isBusy }
    }
}
