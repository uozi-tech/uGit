import AppKit

/// diff 的查找框（⌘F）：浮在 `DiffContainerView` 右上角的一块圆角小面板（同 GitHub Desktop），盖在正文上、
/// 不把正文往下挤。是容器里的原生子视图，不是 `.popover`。
///
/// 输入框 + 「n / 总数」+ 上一个 / 下一个 + 关闭。↩ 下一个、⇧↩ 上一个、esc 关闭（字段编辑器的
/// `insertNewline:` / `cancelOperation:` 命令），⌘G / ⇧⌘G 由容器处理。输入框不画焦点框（ux-lessons G6）。
final class DiffFindBar: NSView, NSTextFieldDelegate {
    static let height: CGFloat = 36
    /// 面板最宽多少；容器窄时贴着左右边距收窄。
    static let maxWidth: CGFloat = 360
    /// 离容器右边、上边的距离。
    static let inset: CGFloat = 10

    let field = NSTextField(frame: .zero)
    private let statusLabel = NSTextField(labelWithString: "")
    private let previousButton = NSButton(frame: .zero)
    private let nextButton = NSButton(frame: .zero)
    private let closeButton = NSButton(frame: .zero)

    var onQueryChange: ((String) -> Void)?
    var onNext: (() -> Void)?
    var onPrevious: (() -> Void)?
    var onClose: (() -> Void)?

    /// 「3 / 17」「无匹配」。
    var status: String {
        get { statusLabel.stringValue }
        set { statusLabel.stringValue = newValue }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        field.placeholderString = String(localized: "在 diff 中查找")
        field.font = DiffPalette.findFont
        field.bezelStyle = .roundedBezel
        field.focusRingType = .none
        field.delegate = self
        field.setAccessibilityLabel(String(localized: "在 diff 中查找"))
        field.cell?.sendsActionOnEndEditing = false

        statusLabel.font = DiffPalette.findFont
        statusLabel.textColor = DiffPalette.textSecondary
        statusLabel.lineBreakMode = .byTruncatingTail

        configure(previousButton, symbol: "chevron.up", label: String(localized: "上一个匹配"), action: #selector(previous))
        configure(nextButton, symbol: "chevron.down", label: String(localized: "下一个匹配"), action: #selector(next))
        configure(closeButton, symbol: "xmark", label: String(localized: "关闭查找"), action: #selector(close))
        statusLabel.alignment = .right
        for view in [field, statusLabel, previousButton, nextButton, closeButton] as [NSView] { addSubview(view) }
        wantsLayer = true
        layer?.shadowOpacity = 1
        layer?.shadowRadius = 10
        layer?.shadowOffset = CGSize(width: 0, height: -3)
        layer?.shadowColor = NSColor.black.withAlphaComponent(0.18).cgColor
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(String(localized: "在 diff 中查找"))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func configure(_ button: NSButton, symbol: String, label: String, action: Selector) {
        button.image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        button.isBordered = false
        button.imagePosition = .imageOnly
        button.target = self
        button.action = action
        button.toolTip = label
        button.setAccessibilityLabel(label)
    }

    override var isFlipped: Bool { true }

    /// 在宽 `width` 的容器里，面板放在哪（右上角）。
    static func frame(in width: CGFloat) -> NSRect {
        let panelWidth = min(maxWidth, max(width - inset * 2, 160))
        return NSRect(x: max(inset, width - panelWidth - inset), y: inset, width: panelWidth, height: height)
    }

    override func layout() {
        super.layout()
        let midY = bounds.midY
        // 从右往左：关闭、下一个、上一个、计数；输入框占余下的。
        closeButton.frame = NSRect(x: bounds.width - 28, y: midY - 11, width: 22, height: 22)
        nextButton.frame = NSRect(x: closeButton.frame.minX - 24, y: midY - 11, width: 22, height: 22)
        previousButton.frame = NSRect(x: nextButton.frame.minX - 24, y: midY - 11, width: 22, height: 22)
        statusLabel.frame = NSRect(x: previousButton.frame.minX - 62, y: midY - 8, width: 58, height: 16)
        field.frame = NSRect(x: 8, y: midY - 11, width: max(60, statusLabel.frame.minX - 14), height: 22)
        layer?.shadowPath = CGPath(roundedRect: bounds, cornerWidth: Self.cornerRadius, cornerHeight: Self.cornerRadius, transform: nil)
    }

    static let cornerRadius: CGFloat = 9

    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: Self.cornerRadius, yRadius: Self.cornerRadius)
        DiffPalette.findPanelBackground.setFill()
        path.fill()
        DiffPalette.findPanelBorder.setStroke()
        path.lineWidth = 1
        path.stroke()
    }

    // MARK: 动作

    @objc private func previous() { onPrevious?() }
    @objc private func next() { onNext?() }
    @objc private func close() { onClose?() }

    func controlTextDidChange(_ notification: Notification) {
        onQueryChange?(field.stringValue)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)):
            // ⇧↩：只认正在派发的这个回车键（currentEvent 可能是很久以前的事件）。
            if let event = NSApp.currentEvent, event.type == .keyDown, event.keyCode == 36, event.modifierFlags.contains(.shift) {
                onPrevious?()
            } else {
                onNext?()
            }
            return true
        case #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)), #selector(NSResponder.insertBacktab(_:)):
            onPrevious?()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            onClose?()
            return true
        default:
            return false
        }
    }
}
