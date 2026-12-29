import AppKit
import HostingKit
import SwiftUI
import UDesignKit

// PR 与 Issue 详情栏共用的 AppKit 小件：标题区、状态标签、可关掉的错误行、带选择面板的元数据行。

/// 一小块有底色的内容（状态标签、分支名、Issue 标签）：内容竖向居中，左右留白。
final class ChipView: NSView {
    private let radius: CGFloat
    private let fill: () -> NSColor
    private let stroke: (() -> NSColor)?

    /// - Parameter fill: 画的时候现取：半透明的动态颜色要按当时的外观算。
    init(_ content: NSView, height: CGFloat, padding: CGFloat, radius: CGFloat? = nil, fill: @escaping () -> NSColor, stroke: (() -> NSColor)? = nil) {
        self.radius = radius ?? height / 2
        self.fill = fill
        self.stroke = stroke
        super.init(frame: .zero)
        content.translatesAutoresizingMaskIntoConstraints = false
        addSubview(content)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: height), content.centerYAnchor.constraint(equalTo: centerYAnchor),
            content.leadingAnchor.constraint(equalTo: leadingAnchor, constant: padding), content.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -padding),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        fill().setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        guard let stroke else { return }
        stroke().setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5).stroke()
    }

    /// 状态小标签（PR：进行中 / 草稿 / 已合并 / 已关闭；Issue：进行中 / 已关闭）。
    static func state(symbol: String, title: String, tint: NSColor) -> ChipView {
        let label = UDLabel(title, style: UDTextStyle(size: 11, line: 15, weight: .medium), color: tint, lines: 1)
        return ChipView(UDDialogStack.row([UDSymbolView(symbol, size: 9, weight: .semibold, color: tint), label], spacing: 3), height: 18, padding: UD.Space.xs) {
            tint.withAlphaComponent(0.14)
        }
    }

    /// 分支名：很长时中间截断，不把这一行撑出栏外。
    static func branch(_ name: String) -> ChipView {
        let label = UDLabel(name, style: .metric, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        label.toolTip = name
        label.widthAnchor.constraint(lessThanOrEqualToConstant: 240).isActive = true
        return ChipView(label, height: 18, padding: UD.Space.xs, radius: UD.Radius.xs) { UDNSColor.uw05 }
    }

    /// GitHub 样式的 Issue 标签：日间用标签色铺满、字按亮度取黑 / 白；暗夜用淡底 + 半透明边。没有颜色的用中性灰底。
    static func issueLabel(_ label: HostingLabel) -> ChipView {
        let style = IssueLabelColor.style(label.color)
        let text = UDLabel(label.name, style: UDTextStyle(size: 11.5, line: 16, weight: .medium), color: NSColor(style.text), lines: 1, yieldsWidth: true)
        let chip = ChipView(text, height: 21, padding: 8, fill: { NSColor(style.fill) }, stroke: { NSColor(style.stroke) })
        chip.toolTip = label.description ?? label.name
        return chip
    }
}

/// 折行的一排里的一格：同样的行高，头像、文字、标签的中线才在一条线上。
enum DetailCell {
    static func row(_ views: [NSView], height: CGFloat = 20, spacing: CGFloat = UD.Space.xs) -> NSView {
        let row = UDDialogStack.row(views, spacing: spacing)
        row.heightAnchor.constraint(equalToConstant: height).isActive = true
        return row
    }

    static func text(_ text: String, color: NSColor = UDNSColor.text3, height: CGFloat = 20) -> NSView {
        row([UDLabel(text, style: .note, color: color, lines: 1, yieldsWidth: true)], height: height)
    }

    /// 头像 + login。
    static func user(_ user: HostingUser?, height: CGFloat = 20, trailing: [NSView] = []) -> NSView {
        let login = user?.login ?? "?"
        let name = UDLabel(user?.login ?? "", style: UDTextStyle(size: 12, line: 17, weight: .medium), lines: 1, yieldsWidth: true)
        return row([AccountAvatarView(url: user?.avatarURL, fallback: login, size: 18), name] + trailing, height: height)
    }
}

/// 标题 + 编号（可选中、可折行），下面一排「状态 · 谁 · 什么时候」，放不下就折行。
final class HostingTitleView: NSView {
    private let title = NSTextField(wrappingLabelWithString: "")
    private let meta = FlowView(spacing: UD.Space.xs)
    private var titleText = "", number = 0

    init() {
        super.init(frame: .zero)
        title.allowsEditingTextAttributes = true
        title.isSelectable = true
        title.setContentCompressionResistancePriority(.init(490), for: .horizontal)
        pin(UDDialogStack.group([title, meta], spacing: UD.Space.sm))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(title text: String, number: Int, meta views: [NSView]) {
        if text != titleText || number != self.number {
            titleText = text
            self.number = number
            let paragraph = NSMutableParagraphStyle()
            paragraph.minimumLineHeight = 22
            let string = NSMutableAttributedString(string: text, attributes: [.font: DrawFont.system(16, .semibold), .foregroundColor: UDNSColor.text, .paragraphStyle: paragraph])
            string.append(NSAttributedString(string: "  #\(number)", attributes: [.font: DrawFont.mono(13), .foregroundColor: UDNSColor.text3, .paragraphStyle: paragraph]))
            title.attributedStringValue = string
        }
        meta.views = views
    }
}

/// 一行可关掉的错误说明（红字可选中复制，右边 ×）。`text` 为 nil 时整行不占位置。
final class ErrorLineView: NSView {
    var text: String? {
        didSet {
            label.text = text ?? ""
            isHidden = text == nil
        }
    }
    var onDismiss: () -> Void

    private let label = UDLabel(style: UDTextStyle(size: 11.5, line: 18), color: UDNSColor.danger)

    init(onDismiss: @escaping () -> Void = {}) {
        self.onDismiss = onDismiss
        super.init(frame: .zero)
        label.isSelectable = true
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        let close = UDIconButtonView(systemImage: "xmark", side: 18, accessibilityName: String(localized: "关闭")) { [weak self] in self?.onDismiss() }
        close.toolTip = String(localized: "关闭")
        let row = UDDialogStack.row([label, close], spacing: UD.Space.xs)
        row.alignment = .top
        pin(row)
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 详情栏里的一行元数据（PR 的评审人；Issue 的标签、负责人、里程碑）：左边灰字标题，中间是值，能改时右边一个按钮弹出
/// 选择面板；写回中转圈；失败原因在下面一行。
final class HostingMetaRowView: NSView {
    private let values: FlowView
    private let spinner = NSProgressIndicator()
    private let edit: UDIconButtonView
    private let error: ErrorLineView
    private var shownKey: String?

    /// - Parameters:
    ///   - spacing: 值之间的间距。
    ///   - onOpen: 打开面板时（读候选项）。
    init(title: String, editSymbol: String, editHelp: String, identifier: String, spacing: CGFloat = UD.Space.md, picker: @escaping () -> HostingPicker,
         onOpen: @escaping () -> Void, onDismissError: @escaping () -> Void = {}) {
        values = FlowView(spacing: spacing)
        edit = UDIconButtonView(systemImage: editSymbol, side: 22, accessibilityName: editHelp)
        error = ErrorLineView(onDismiss: onDismissError)
        super.init(frame: .zero)
        let name = DetailCell.text(title, height: 22)
        name.widthAnchor.constraint(greaterThanOrEqualToConstant: 44).isActive = true
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        // 值占满中间，编辑按钮一律靠右，几行上下对齐。
        values.setContentHuggingPriority(.init(1), for: .horizontal)
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let row = UDDialogStack.row([name, values, spinner, edit], spacing: UD.Space.sm)
        row.alignment = .top
        pin(UDDialogStack.group([row, error], spacing: UD.Space.xs))

        let panel = UDDropdownPanel(width: HostingPickerView.width, alignment: .trailing) { panel in
            HostingPickerView(picker()) { [weak panel] in panel?.close() }
        }
        panel.onOpenChange = { [weak edit] in edit?.style = $0 ? .filled : .plain }
        edit.toolTip = editHelp
        edit.setAccessibilityIdentifier("\(identifier)-edit")
        edit.onPress = { [weak edit] in
            guard let edit else { return }
            if !panel.isOpen { onOpen() }
            panel.toggle(from: edit)
        }
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// - Parameter key: 值没变就不重建。
    func show(_ key: String, values make: () -> [NSView], canEdit: Bool, isBusy: Bool = false, error text: String? = nil) {
        if key != shownKey {
            shownKey = key
            values.views = make()
        }
        edit.isHidden = !canEdit
        spinner.isHidden = !isBusy
        if isBusy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        if error.text != text { error.text = text }
    }

    /// 没有值时的一句灰字（「还没有请人审查」「无」）。
    static func placeholder(_ text: String) -> NSView { DetailCell.text(text, color: UDNSColor.text4, height: 22) }
}
