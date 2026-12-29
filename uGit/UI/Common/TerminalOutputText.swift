import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 只读显示 git / hook 的原始输出（失败提示框、克隆 / 新建仓库失败）。
///
/// 经 GitKit 的 `TerminalTranscript` 整理：ANSI 前景色折算到 16 色后映射到主题色（深浅色下都看得清），粗体、斜体、
/// 下划线照画，暗淡只在默认色上变浅；`\r` 刷新的进度只留最终状态，其余控制序列丢掉。反显与背景色不画。
/// 首尾的空行去掉。复制时用 `GitErrorPresentation.plainOutput` 取纯文本。
///
/// 铺满宽度、贴内容高，最高 `maxHeight`，再长在里面滚（`ReadOnlyTextView`：只排看得见的几行）。
struct TerminalOutputText: View {
    private let raw: String
    private let size: CGFloat
    private let maxHeight: CGFloat

    init(_ raw: String, size: CGFloat = 11, maxHeight: CGFloat) {
        self.raw = raw
        self.size = size
        self.maxHeight = maxHeight
    }

    var body: some View {
        ReadOnlyTextView(source: [raw], maxHeight: maxHeight, inset: UD.Space.sm, accessibilityLabel: String(localized: "命令输出")) {
            Self.attributedString(raw, size: size)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - 样式

    private static let magenta = UD.dynNS(.hex(0xD38AEA), .hex(0xA23DBF))
    private static let cyan = UD.dynNS(.hex(0x56C8D8), .hex(0x0F8A9B))
    static let text = NSColor(UD.text2)
    static let dim = NSColor(UD.text3)
    static let red = NSColor(UD.danger)

    /// 16 色 → 主题色。黑 / 白在深浅两种底色上总有一个看不见，统一成正文色；亮黑（灰）是次要文字色。
    private static let palette: [NSColor] = {
        let text = NSColor(UD.text), success = NSColor(UD.success), warning = NSColor(UD.warning), info = NSColor(UD.info)
        return [text, red, success, warning, info, magenta, cyan, text,
                dim, red, success, warning, info, magenta, cyan, text]
    }()

    static func attributedString(_ raw: String, size: CGFloat) -> NSAttributedString {
        let font = DrawFont.mono(size)
        let paragraph = NSMutableParagraphStyle()
        // 上下各自取整（同 SwiftUI `Text`），不然比原来密一点。
        paragraph.minimumLineHeight = font.ascender.rounded(.up) - font.descender.rounded(.down) + font.leading
        let base: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: text, .paragraphStyle: paragraph]
        guard TerminalTranscript.needsProcessing(raw) else {
            return NSAttributedString(string: raw.trimmingCharacters(in: .whitespacesAndNewlines), attributes: base)
        }
        var lines = TerminalTranscript(raw).lines[...]
        while let first = lines.first, first.text.allSatisfy(\.isWhitespace) { lines.removeFirst() }
        while let last = lines.last, last.text.allSatisfy(\.isWhitespace) { lines.removeLast() }

        let result = NSMutableAttributedString()
        var attributes: [TerminalStyle: [NSAttributedString.Key: Any]] = [:]
        for (index, line) in lines.enumerated() {
            if index > 0 { result.append(NSAttributedString(string: "\n", attributes: base)) }
            for run in line.runs {
                let style = attributes[run.style] ?? Self.attributes(run.style, size: size, base: base)
                attributes[run.style] = style
                result.append(NSAttributedString(string: run.text, attributes: style))
            }
        }
        return result
    }

    private static func attributes(_ style: TerminalStyle, size: CGFloat, base: [NSAttributedString.Key: Any]) -> [NSAttributedString.Key: Any] {
        var attributes = base
        if let foreground = style.foreground {
            attributes[.foregroundColor] = palette[Int(foreground.basicIndex)]
        } else if style.isDim {
            attributes[.foregroundColor] = dim
        }
        if style.isBold || style.isItalic {
            let font = DrawFont.mono(size, style.isBold ? .semibold : .regular)
            attributes[.font] = style.isItalic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
        }
        if style.isUnderlined { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        return attributes
    }
}

/// `TerminalOutputText` 的 AppKit 版，带凹槽底。宽度由约束决定，高度贴内容、最高 `maxHeight`，再长在里面滚。
/// 弹窗放不下时先压矮它，下面的按钮不会被顶出去。
final class TerminalOutputView: NSView {
    var text: String { didSet { if text != oldValue { apply() } } }

    private let maxHeight: CGFloat
    private let scroll = ReadOnlyTextScrollView()
    private var height: NSLayoutConstraint?
    private var minimum: NSLayoutConstraint?
    private var measuredWidth: CGFloat = 0

    init(_ text: String = "", maxHeight: CGFloat) {
        self.text = text
        self.maxHeight = maxHeight
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = UD.Layout.wellRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        scroll.textView.textContainerInset = NSSize(width: UD.Space.sm, height: UD.Space.sm)
        scroll.textView.setAccessibilityLabel(String(localized: "命令输出"))
        scroll.autoresizingMask = [.width, .height]
        addSubview(scroll)
        let height = heightAnchor.constraint(equalToConstant: 0)
        height.priority = .init(480)
        height.isActive = true
        self.height = height
        let minimum = heightAnchor.constraint(greaterThanOrEqualToConstant: 0)
        minimum.isActive = true
        self.minimum = minimum
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func apply() {
        scroll.textView.textStorage?.setAttributedString(TerminalOutputText.attributedString(text, size: 11))
        measuredWidth = 0
        needsLayout = true
    }

    override func layout() {
        super.layout()
        guard bounds.width > 0, bounds.width != measuredWidth, let storage = scroll.textView.textStorage else { return }
        measuredWidth = bounds.width
        let inset = UD.Space.sm * 2
        let ideal = ReadOnlyTextView.height(of: storage, width: bounds.width - inset, cap: maxHeight - inset) + inset
        height?.constant = ideal
        minimum?.constant = min(ideal, 60)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(UD.termBg).setFill()
        bounds.fill()
    }
}
