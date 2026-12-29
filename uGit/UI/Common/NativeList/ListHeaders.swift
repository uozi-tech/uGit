import AppKit
import UDesignKit

/// 列表里一组的标题：「未暂存 3」，右边可以放动作。
final class ListSectionHeader: NSView {
    static let height: CGFloat = 28
    var count: Int? { didSet { countLabel.text = count.map(String.init) ?? "" } }

    private let countLabel = UDLabel(style: UDTextStyle(size: 10, line: 14, isMonospaced: true), color: UDNSColor.text3, lines: 1)

    init(_ title: String, count: Int? = nil, trailing: [NSView] = []) {
        super.init(frame: .zero)
        let label = UDLabel(title, style: UDTextStyle(size: 11, line: 14, weight: .medium), color: UDNSColor.text3, lines: 1)
        let row = UDDialogStack.row([label, countLabel, UDDialogStack.spacer()] + trailing, spacing: UD.Space.xs)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        // 和上一组隔开，和自己的行挨近。
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.sm), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.sm),
            row.centerYAnchor.constraint(equalTo: topAnchor, constant: (Self.height + UD.Space.md - UD.Space.xxs) / 2),
        ])
        defer { self.count = count }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 列表里只有一行字的标题。
final class ListCaptionHeader: NSView {
    /// - Parameter bottomInset: 贴着底边放、离底边多远；nil 上下居中。
    init(_ text: String, style: UDTextStyle = UDTextStyle(size: 11, line: 14, weight: .medium), color: NSColor = UDNSColor.text3, inset: CGFloat = UD.Space.sm,
         bottomInset: CGFloat? = nil, truncation: NSLineBreakMode = .byTruncatingTail, isHeading: Bool = false) {
        super.init(frame: .zero)
        let label = UDLabel(text, style: style, color: color, lines: 1, truncation: truncation, yieldsWidth: true)
        if isHeading { label.markAsHeading() }
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset), label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset),
            bottomInset.map { label.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -$0) } ?? label.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 两组之间的一条细线。
final class ListDividerView: NSView {
    init() {
        super.init(frame: .zero)
        let line = BorderLineView()
        line.translatesAutoresizingMaskIntoConstraints = false
        addSubview(line)
        NSLayoutConstraint.activate([
            line.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 2), line.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -2),
            line.centerYAnchor.constraint(equalTo: centerYAnchor), line.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 列表末尾一段会折行的说明。
final class ListNoteView: BlockView {
    init(_ text: String) {
        super.init(frame: .zero)
        pin(UDLabel(text, style: .label, color: UDNSColor.text3), inset: UD.Space.md)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 居中的小转圈（列表还在读下一批）。
final class ListSpinnerView: NSView {
    init(size: NSControl.ControlSize = .mini, label: String? = nil) {
        super.init(frame: .zero)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = size
        spinner.setAccessibilityLabel(label)
        spinner.startAnimation(nil)
        spinner.translatesAutoresizingMaskIntoConstraints = false
        addSubview(spinner)
        NSLayoutConstraint.activate([spinner.centerXAnchor.constraint(equalTo: centerXAnchor), spinner.centerYAnchor.constraint(equalTo: centerYAnchor)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 不带底的小文字按钮，悬停变强调色（组标题右边的「全部暂存」）。
final class QuietTextButton: NSView {
    private let label: UDLabel
    private let onPress: () -> Void
    private var isHovering = false { didSet { label.color = isHovering ? UDNSColor.accentInk : UDNSColor.text3 } }

    init(_ title: String, onPress: @escaping () -> Void) {
        label = UDLabel(title, style: .label, color: UDNSColor.text3, lines: 1)
        self.onPress = onPress
        super.init(frame: .zero)
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        pin(label)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
        setAccessibilityLabel(title)
        addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress() }
    }

    override func accessibilityPerformPress() -> Bool {
        onPress()
        return true
    }
}

/// 悬停的那一行行尾的几个控件。行自己是一个无障碍按钮，这些操作都在它的命名动作里，这里不再单独念。
final class ListAccessoryView: NSView {
    init(_ views: [NSView], spacing: CGFloat) {
        super.init(frame: .zero)
        let row = UDDialogStack.row(views, spacing: spacing)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([row.trailingAnchor.constraint(equalTo: trailingAnchor), row.centerYAnchor.constraint(equalTo: centerYAnchor)])
        setAccessibilityElement(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func accessibilityChildren() -> [Any]? { [] }
}
