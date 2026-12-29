import AppKit
import SwiftUI
import UDesignKit

/// 点链接：注入了 `onOpenLink` 就交给它，否则让 `NSTextView` 按系统默认打开。
final class MarkdownLinkHandler: NSObject, NSTextViewDelegate {
    var onOpenLink: ((URL) -> Void)?

    func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
        guard let onOpenLink, let url = MarkdownNSTextView.url(from: link) else { return false }
        onOpenLink(url)
        return true
    }
}

/// 一段文字的样式：字号、字重、颜色档、行内代码字号、行距、要不要按宽度折行（表格单元格不折行，横向滚动）。
struct MarkdownTextStyle: Hashable {
    enum Tone: Hashable {
        case primary
        case secondary
    }

    var size: CGFloat
    var weight: NSFont.Weight = .regular
    var tone: Tone = .primary
    var codeSize: CGFloat
    var lineSpacing: CGFloat = 0
    var wraps = true
    /// 原样排（围栏代码）：不解析行内语法。
    var isVerbatim = false
    var isHeading = false

    static let code = MarkdownTextStyle(size: 12, codeSize: 12, lineSpacing: UDTextStyle.code.extraLeading, wraps: false, isVerbatim: true)

    static func paragraph(dimmed: Bool) -> MarkdownTextStyle {
        MarkdownTextStyle(size: MarkdownMetrics.bodySize, tone: dimmed ? .secondary : .primary,
                          codeSize: UDTextStyle.readingCodeSize, lineSpacing: UDTextStyle.reading.extraLeading)
    }

    static func heading(_ level: Int) -> MarkdownTextStyle {
        let style = MarkdownMetrics.headingStyle(level)
        return MarkdownTextStyle(size: style.size, weight: .semibold, tone: level <= 3 ? .primary : .secondary, codeSize: style.size - 1, lineSpacing: style.extraLeading, isHeading: true)
    }

    static func tableHeader() -> MarkdownTextStyle {
        MarkdownTextStyle(size: MarkdownMetrics.bodySize - 1, weight: .semibold, tone: .secondary,
                          codeSize: MarkdownMetrics.bodySize - 2, wraps: false)
    }

    static func tableCell(dimmed: Bool) -> MarkdownTextStyle {
        MarkdownTextStyle(size: MarkdownMetrics.bodySize - 1, tone: dimmed ? .secondary : .primary,
                          codeSize: MarkdownMetrics.bodySize - 2, wraps: false)
    }

    var font: NSFont { isVerbatim ? DrawFont.mono(size, weight) : DrawFont.system(size, weight) }
}

/// AppKit 侧的固定配色（同 `UD.text` / `UD.text2` / `UD.uw06` 的取值；`UD.dynNS` 随外观解析，只建一次）。
enum MarkdownNSPalette {
    static let text = UD.dynNS(.hex(0xD9D9D9), .hex(0x1F1F1F))
    static let text2 = UD.dynNS(.white(0.65), .hex(0x595959))
    static let codeFill = UD.dynNS(.white(0.075), .black(0.085))

    static func color(_ tone: MarkdownTextStyle.Tone) -> NSColor {
        tone == .primary ? text : text2
    }
}

/// Markdown 正文里的文字：只读、可选中、无背景、无内边距的 `NSTextView`（TextKit 1：量高度用同一套排版参数，量出来的就是显示出来的）。
/// 链接字符带 `.link`：上面是小手，点击走 delegate。内容没变就不重设文字。
final class MarkdownNSTextView: NSTextView {
    struct Content: Equatable {
        var source: String
        var flow: [MarkdownDocument.Block]?
        var style: MarkdownTextStyle
        var linkColor: NSColor
    }

    /// 滚出去的留几个给滚进来的用：建一个 `NSTextView`（选区管理、手势、TextKit 对象）和拆掉它，比把文字排进去还贵。
    private static var pool: [MarkdownNSTextView] = []
    private static let poolCapacity = 24

    static func dequeue() -> MarkdownNSTextView { pool.popLast() ?? MarkdownNSTextView() }

    func enqueue() {
        delegate = nil
        guard Self.pool.count < Self.poolCapacity else { return }
        setSelectedRange(NSRange(location: 0, length: 0))
        Self.pool.append(self)
    }

    private(set) var content: Content?
    /// 上次量的结果（宽度 → 尺寸）；内容变了清空。
    private var measured: [CGFloat?: CGSize] = [:]

    convenience init() {
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        storage.addLayoutManager(layout)
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        MarkdownTextMeasurer.configure(container)
        layout.addTextContainer(container)
        self.init(frame: .zero, textContainer: container)
        isEditable = false
        isSelectable = true
        isRichText = true
        drawsBackground = false
        textContainerInset = .zero
        isVerticallyResizable = false
        isHorizontallyResizable = false
        isAutomaticLinkDetectionEnabled = false
        usesFindBar = false
        allowsUndo = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
    }

    func apply(_ new: Content) {
        guard new != content else { return }
        let styleChanged = new.style != content?.style
        let linkChanged = new.linkColor != content?.linkColor
        let textChanged = new.source != content?.source || new.flow != content?.flow || styleChanged
        content = new
        if textChanged {
            textStorage?.setAttributedString(new.flow.map { MarkdownFlow.attributed($0, style: new.style) }
                ?? MarkdownInline.nsAttributed(new.source, style: new.style))
            measured = [:]
        }
        if styleChanged {
            textContainer?.widthTracksTextView = new.style.wraps
            if !new.style.wraps {
                textContainer?.size = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            }
        }
        if linkChanged {
            linkTextAttributes = [
                .foregroundColor: new.linkColor,
                .cursor: NSCursor.pointingHand,
            ]
        }
        window?.invalidateCursorRects(for: self)
    }

    /// `width` 为 nil 时不折行（自然宽度）。
    ///
    /// SwiftUI 布局时会拿一串不同的宽度来问（0、极小值、无穷、实际宽度…），每问一次都真排版的话，长正文里几百段
    /// 文字就要排几千遍；极窄宽度下几乎每个字都断行，ICU 断行迭代是大头（点开大 PR 要等半秒多）。所以：
    /// - 先量一次自然宽度；建议宽度不比它窄 → 必然单行，直接给单行尺寸（宽度按折行规则占满建议宽度）。
    /// - 建议宽度比 `minimumMeasuredWidth` 还窄（SwiftUI 在探最小尺寸，不是真要按它摆）→ 不排版，按单行高度报。
    /// - 其余宽度真排一次，按宽度缓存。
    func fittingSize(width: CGFloat?) -> CGSize {
        let natural = naturalSize()
        guard let width else { return natural }
        if width >= natural.width { return CGSize(width: width, height: natural.height) }
        if width < Self.minimumMeasuredWidth { return CGSize(width: width, height: natural.height) }
        let key = width.rounded(.down)
        if let cached = measured[key] { return cached }
        let size = MarkdownTextMeasurer.size(of: attributedString(), width: key)
        measured[key] = CGSize(width: width, height: size.height)
        return measured[key]!
    }

    /// 比这还窄的建议宽度不真排版（见 `fittingSize`）。
    static let minimumMeasuredWidth: CGFloat = 24

    private func naturalSize() -> CGSize {
        if let cached = measured[nil] { return cached }
        let size = MarkdownTextMeasurer.size(of: attributedString(), width: nil)
        measured[nil] = size
        return size
    }

    // MARK: - 行内代码的浅底

    /// 行内代码字符带的属性（值为 true）。
    static let inlineCode = NSAttributedString.Key("uGitMarkdownInlineCode")
    /// 浅底的左右内边距（约 0.3em，照 GitHub 的 `padding: .2em .4em` 量级）、与紧挨着的字之间再空出的距离、圆角。
    static let codeHorizontalPadding: CGFloat = 4
    static let codeOuterGap: CGFloat = 2
    private static let codeCornerRadius: CGFloat = 4

    /// 给行内代码前后留出真实的排版空间（像网页里 `padding` 占位一样），浅底画在这段空间里、不压到前后的字：
    /// 代码前一个字符、代码最后一个字符各加 `.kern`（内边距；挨着的不是空白 / 行尾时再加 `codeOuterGap`）。
    /// 前一个是换行时不加（行首没有字可挨）。
    static func reserveInlineCodePadding(in text: NSMutableAttributedString) {
        let string = text.string as NSString
        let full = NSRange(location: 0, length: text.length)
        func isSpace(_ index: Int) -> Bool {
            guard index >= 0, index < string.length else { return true }
            guard let scalar = Unicode.Scalar(string.character(at: index)) else { return false }
            return CharacterSet.whitespacesAndNewlines.contains(scalar)
        }
        func isNewline(_ index: Int) -> Bool {
            guard index >= 0, index < string.length, let scalar = Unicode.Scalar(string.character(at: index)) else { return true }
            return CharacterSet.newlines.contains(scalar)
        }
        var ranges: [NSRange] = []
        text.enumerateAttribute(inlineCode, in: full) { value, range, _ in
            if value != nil, range.length > 0 { ranges.append(range) }
        }
        for range in ranges {
            let before = range.location - 1
            if before >= 0, !isNewline(before) {
                let kern = codeHorizontalPadding + (isSpace(before) ? 0 : codeOuterGap)
                text.addAttribute(.kern, value: kern, range: NSRange(location: before, length: 1))
            }
            let last = NSMaxRange(range) - 1
            let kern = codeHorizontalPadding + (isSpace(last + 1) ? 0 : codeOuterGap)
            text.addAttribute(.kern, value: kern, range: NSRange(location: last, length: 1))
        }
    }

    /// 不用 `.backgroundColor`：TextKit 按选区的样子画它，代码折到下一行时上一行的底一直拉到行尾、
    /// 边缘也不贴字形（看着压到前后的字上）。改成每一行里那段字形各画一块圆角底：左右是 `reserveInlineCodePadding`
    /// 留出的内边距，高度按等宽字体的字高。
    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        let rects = codeBackgroundRects().filter { $0.intersects(rect) }
        guard !rects.isEmpty else { return }
        MarkdownNSPalette.codeFill.setFill()
        for codeRect in rects {
            NSBezierPath(roundedRect: codeRect, xRadius: Self.codeCornerRadius, yRadius: Self.codeCornerRadius).fill()
        }
    }

    /// 行内代码每一行那段的浅底矩形（视图坐标）：绘制和测试都用它。
    func codeBackgroundRects() -> [NSRect] {
        guard let storage = textStorage, let layoutManager, let textContainer, storage.length > 0 else { return [] }
        let origin = textContainerOrigin
        var rects: [NSRect] = []
        storage.enumerateAttribute(Self.inlineCode, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard value != nil, range.length > 0 else { return }
            let font = storage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont ?? DrawFont.mono(12)
            let codeGlyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            guard codeGlyphs.length > 0 else { return }
            layoutManager.enumerateLineFragments(forGlyphRange: codeGlyphs) { fragment, _, _, lineGlyphs, _ in
                let part = NSIntersectionRange(lineGlyphs, codeGlyphs)
                guard part.length > 0 else { return }
                // 折行处行尾的空白不算（字形不可见，底拉过去像多出一截）。
                var last = NSMaxRange(part) - 1
                while last > part.location,
                      let scalar = (storage.string as NSString).substring(with: NSRange(
                        location: layoutManager.characterIndexForGlyph(at: last), length: 1)).unicodeScalars.first,
                      CharacterSet.whitespacesAndNewlines.contains(scalar) {
                    last -= 1
                }
                let trimmed = NSRange(location: part.location, length: last - part.location + 1)
                let bounds = layoutManager.boundingRect(forGlyphRange: trimmed, in: textContainer)
                let baseline = fragment.minY + layoutManager.location(forGlyphAt: trimmed.location).y
                let top = baseline - font.ascender - 1
                let height = font.ascender - font.descender + 2
                // 左：这段是代码开头时，前面已留出内边距；折行续上的那段贴着行首（左边没有字，不往外伸）。
                let startX = fragment.minX + layoutManager.location(forGlyphAt: trimmed.location).x
                let left = trimmed.location == codeGlyphs.location
                    ? startX - Self.codeHorizontalPadding
                    : max(fragment.minX, startX - Self.codeHorizontalPadding)
                // 右：到下一个字形的起点为止（代码末尾的字带着内边距 + 间隔的 kern，减掉间隔）；
                // 这段在行尾、后面没有字时按字形右缘再加内边距。
                let next = NSMaxRange(trimmed)
                let right: CGFloat
                if next < NSMaxRange(lineGlyphs) {
                    let nextX = fragment.minX + layoutManager.location(forGlyphAt: next).x
                    if next == NSMaxRange(codeGlyphs) {
                        let nextChar = layoutManager.characterIndexForGlyph(at: next)
                        let gap = nextChar < storage.length
                            && !CharacterSet.whitespacesAndNewlines.contains(
                                (storage.string as NSString).substring(with: NSRange(location: nextChar, length: 1)).unicodeScalars.first ?? " ")
                            ? Self.codeOuterGap : 0
                        right = nextX - gap
                    } else {
                        right = bounds.maxX + Self.codeHorizontalPadding
                    }
                } else {
                    right = bounds.maxX + (next == NSMaxRange(codeGlyphs) ? 0 : Self.codeHorizontalPadding)
                }
                let codeRect = NSRect(x: left, y: top, width: right - left, height: height)
                guard codeRect.width.isFinite, codeRect.height.isFinite, codeRect.width > 0 else { return }
                rects.append(codeRect.offsetBy(dx: origin.x, dy: origin.y))
            }
        }
        return rects
    }

    // MARK: - 链接

    /// 链接字符所在的矩形（视图坐标）：光标矩形和测试都用它。
    func linkRects() -> [NSRect] {
        guard let storage = textStorage, let layoutManager, let textContainer, storage.length > 0 else { return [] }
        var rects: [NSRect] = []
        storage.enumerateAttribute(.link, in: NSRange(location: 0, length: storage.length)) { value, range, _ in
            guard value != nil else { return }
            let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
            layoutManager.enumerateEnclosingRects(
                forGlyphRange: glyphs, withinSelectedGlyphRange: NSRange(location: NSNotFound, length: 0), in: textContainer
            ) { rect, _ in
                rects.append(rect.offsetBy(dx: self.textContainerOrigin.x, dy: self.textContainerOrigin.y))
            }
        }
        return rects
    }

    /// 链接上一律是小手：`NSTextView` 自己也会加，但放在 SwiftUI 宿主里时不一定生效，这里显式补上。
    override func resetCursorRects() {
        super.resetCursorRects()
        for rect in linkCursorRects() {
            addCursorRect(rect, cursor: .pointingHand)
        }
    }

    /// 要挂小手的矩形：链接矩形与可见区的交集，只留非空、有限的。
    ///
    /// 链接整段滚出可见区（或视图还没进可见区，`visibleRect` 为空）时交集是 `CGRect.null`（原点无穷大），
    /// `addCursorRect` 收到它直接抛 NSInternalInconsistencyException、整个 App 闪退（点开 PR 正文时撞到过）。
    func linkCursorRects() -> [NSRect] {
        CursorRects.clipped(linkRects(), to: visibleRect)
    }

    /// 正文拆成了很多段 `NSTextView`：点进别的段落时把这里的选中清掉，同一时间只有一处选中（像网页一样）。
    override func resignFirstResponder() -> Bool {
        let resigned = super.resignFirstResponder()
        if resigned { setSelectedRange(NSRange(location: selectedRange().location, length: 0)) }
        return resigned
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        window?.invalidateCursorRects(for: self)
    }

    /// 第 `index` 个字符上的链接（测试与点击用）。
    func link(at index: Int) -> URL? {
        guard let storage = textStorage, index >= 0, index < storage.length else { return nil }
        return Self.url(from: storage.attribute(.link, at: index, effectiveRange: nil) as Any)
    }

    static func url(from link: Any) -> URL? {
        if let url = link as? URL { return url }
        if let string = link as? String { return URL(string: string) }
        return nil
    }
}

/// 量文字尺寸：一套共享的 TextKit 1 排版对象，参数和 `MarkdownNSTextView` 一致。
enum MarkdownTextMeasurer {
    private static let storage = NSTextStorage()
    private static let layoutManager: NSLayoutManager = {
        let manager = NSLayoutManager()
        storage.addLayoutManager(manager)
        manager.addTextContainer(container)
        return manager
    }()
    private static let container: NSTextContainer = {
        let container = NSTextContainer(size: NSSize(width: 100, height: CGFloat.greatestFiniteMagnitude))
        configure(container)
        return container
    }()

    static func configure(_ container: NSTextContainer) {
        container.lineFragmentPadding = 0
        container.widthTracksTextView = true
        container.heightTracksTextView = false
    }

    static func size(of text: NSAttributedString, width: CGFloat?) -> CGSize {
        storage.setAttributedString(text)
        container.size = NSSize(width: width ?? CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        layoutManager.ensureLayout(for: container)
        let used = layoutManager.usedRect(for: container)
        storage.setAttributedString(NSAttributedString())
        // 宽度：折行时占满建议宽度（左对齐、选中拖拽区域完整）；不折行时取文字自然宽度。
        return CGSize(width: width ?? ceil(used.width), height: ceil(used.height))
    }

    /// 首行基线到视图顶边的距离（列表标记对齐用）。
    static func firstBaseline(for style: MarkdownTextStyle) -> CGFloat {
        layoutManager.defaultBaselineOffset(for: style.font)
    }
}
