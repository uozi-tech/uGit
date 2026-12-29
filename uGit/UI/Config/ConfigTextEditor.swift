import AppKit
import SwiftUI
import UDesignKit

/// 配置页右侧的 git config 文本编辑器：语法高亮、行号槽、当前行淡底、出错行标记、制表符缩进。
///
/// 不用 SwiftUI `TextEditor`：它在 macOS 上会按系统设置把直引号换成弯引号、`--` 换成破折号，写进 git config
/// 就成了另一个值。这里的 `NSTextView` 关掉全部自动替换与拼写检查。用 TextKit 1（自己建 `NSLayoutManager`），
/// 行号槽和当前行底都在 `drawBackground(in:)` 里按行片段画，跟着文字一起滚，不用另配 ruler。
struct ConfigTextEditor: NSViewRepresentable {
    @Binding var text: String
    /// git 报错的那一行（从 1 数），画红底和红行号。
    var errorLine: Int?
    /// 每次 `serial` 变化：把光标放到 `line` 行首并滚过去（「跳到出错行」）。
    var reveal: Reveal?
    var accessibilityIdentifier: String?

    struct Reveal: Equatable {
        var line: Int
        var serial: Int
    }

    @Environment(\.appKitScreenHidden) private var screenHidden

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        // 自己拼 OverlayScrollView + NSTextView（`scrollableTextView()` 给的滚动视图拦不住 legacy 滚动条，U18）。
        let scrollView = OverlayScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // 内边距自己定（不让 AppKit 按窗口铬改写，见 `pinContentInsets`）。
        scrollView.pinContentInsets(NSEdgeInsets())

        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        storage.addLayoutManager(layoutManager)
        let container = NSTextContainer(size: NSSize(width: scrollView.contentSize.width, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = false
        layoutManager.addTextContainer(container)
        let textView = ConfigTextView(frame: NSRect(origin: .zero, size: scrollView.contentSize), textContainer: container)
        storage.delegate = context.coordinator.highlighter
        context.coordinator.highlighter.textView = textView

        textView.minSize = NSSize(width: 0, height: 0)
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        scrollView.documentView = textView
        textView.isRichText = false
        textView.importsGraphics = false
        textView.allowsUndo = true
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.isAutomaticSpellingCorrectionEnabled = false
        textView.isContinuousSpellCheckingEnabled = false
        textView.isGrammarCheckingEnabled = false
        textView.isAutomaticLinkDetectionEnabled = false
        textView.smartInsertDeleteEnabled = false
        textView.drawsBackground = false
        textView.usesFindBar = true
        textView.isIncrementalSearchingEnabled = true
        textView.font = ConfigEditorPalette.font
        textView.textColor = ConfigEditorPalette.text
        textView.defaultParagraphStyle = ConfigEditorPalette.paragraphStyle
        textView.typingAttributes = ConfigSyntaxHighlighter.baseAttributes
        textView.textContainerInset = NSSize(width: 0, height: ConfigTextView.verticalInset)
        textView.string = text
        textView.errorLine = errorLine
        textView.delegate = context.coordinator
        if let accessibilityIdentifier { textView.setAccessibilityIdentifier(accessibilityIdentifier) }
        context.coordinator.lastReveal = reveal
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        scrollView.applyScreenHidden(screenHidden)
        context.coordinator.text = $text
        guard let textView = scrollView.documentView as? ConfigTextView else { return }
        textView.errorLine = errorLine
        if textView.string != text {
            context.coordinator.replaceExternally(text, in: textView)
        }
        if let reveal, reveal != context.coordinator.lastReveal {
            context.coordinator.lastReveal = reveal
            textView.revealLine(reveal.line)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var lastReveal: Reveal?
        let highlighter = ConfigSyntaxHighlighter()
        private var applyingExternalChange = false

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard !applyingExternalChange, let textView = notification.object as? NSTextView else { return }
            if text.wrappedValue != textView.string { text.wrappedValue = textView.string }
        }

        /// 外部改了草稿（表单写入、重新载入、撤销修改）：只替换变了的那一段（光标和滚动位置不跳），
        /// 并记进撤销栈（⌘Z 能撤回表单写进来的改动）。
        func replaceExternally(_ newText: String, in textView: NSTextView) {
            let old = textView.string as NSString
            let new = newText as NSString
            let change = Self.changedRange(old: old, new: new)
            let replacement = new.substring(with: NSRange(location: change.location, length: new.length - (old.length - change.length)))
            applyingExternalChange = true
            defer { applyingExternalChange = false }
            if textView.shouldChangeText(in: change, replacementString: replacement) {
                textView.textStorage?.replaceCharacters(in: change, with: replacement)
                textView.didChangeText()
            } else {
                textView.string = newText
            }
        }

        /// 旧文本里需要被替换的区间（去掉公共前缀和后缀）。
        static func changedRange(old: NSString, new: NSString) -> NSRange {
            let limit = min(old.length, new.length)
            var prefix = 0
            while prefix < limit, old.character(at: prefix) == new.character(at: prefix) { prefix += 1 }
            var suffix = 0
            while suffix < limit - prefix,
                  old.character(at: old.length - 1 - suffix) == new.character(at: new.length - 1 - suffix) { suffix += 1 }
            return NSRange(location: prefix, length: old.length - prefix - suffix)
        }
    }
}

// MARK: - 配色与字体

/// 配置编辑器的颜色：语法色直接借 diff 区的 `DiffSyntaxPalette`（即 UD 的代码配色 token），行号 / 槽底 / 出错行
/// 借 `DiffPalette`，不另造一套。这里只有「当前行」底是新的。
enum ConfigEditorPalette {
    static let font = DrawFont.mono(12.5)
    static let sectionFont = DrawFont.mono(12.5, .semibold)
    static let gutterFont = DiffPalette.gutterFont

    static let text = DiffPalette.text
    static let punctuation = DiffPalette.textSecondary
    static let lineNumber = DiffPalette.lineNumber
    static let currentLineNumber = DiffPalette.text
    static let gutterBackground = DiffPalette.gutterBackground
    static let currentLine = UD.dynNS(.white(0.045), .black(0.035))
    static let errorLine = DiffPalette.removedBackground
    static let errorMarker = DiffPalette.removedMarker

    /// 按 `ConfigSyntaxKind.rawValue` 取。
    static let colors: [NSColor] = ConfigSyntaxKind.allCases.map { kind in
        switch kind {
        case .punctuation: punctuation
        case .section, .boolean, .escape: DiffSyntaxPalette.keyword
        case .subsection, .quoted: DiffSyntaxPalette.string
        case .key: DiffSyntaxPalette.type
        case .number: DiffSyntaxPalette.number
        case .value: text
        case .comment: DiffSyntaxPalette.comment
        }
    }

    /// 一个空格的宽度（等宽字体）。
    static let spaceWidth: CGFloat = (" " as NSString).size(withAttributes: [.font: font]).width

    /// 制表符按 4 格显示；行距稍松一点。
    static let paragraphStyle: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.tabStops = []
        style.defaultTabInterval = spaceWidth * 4
        style.lineSpacing = 2
        return style
    }()
}

// MARK: - 高亮

/// 文本存储的代理：每次改字后，按 `ConfigSyntax.rehighlightRange` 只给受影响的行重新上色。
final class ConfigSyntaxHighlighter: NSObject, NSTextStorageDelegate {
    weak var textView: ConfigTextView?

    static let baseAttributes: [NSAttributedString.Key: Any] = [
        .font: ConfigEditorPalette.font,
        .foregroundColor: ConfigEditorPalette.text,
        .paragraphStyle: ConfigEditorPalette.paragraphStyle,
    ]

    /// 在 `willProcessEditing` 里上色：之后存储才做字体修正（`fixAttributes`），等宽字体里没有的字（中文注释）
    /// 会换成后备字体。放到 `didProcessEditing` 里设字体会盖掉修正，中文就画不出来了。
    func textStorage(_ textStorage: NSTextStorage, willProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        Self.highlight(textStorage, edited: editedRange)
    }

    func textStorage(_ textStorage: NSTextStorage, didProcessEditing editedMask: NSTextStorageEditActions,
                     range editedRange: NSRange, changeInLength delta: Int) {
        guard editedMask.contains(.editedCharacters) else { return }
        textView?.textDidMutate()
    }

    /// 改字之后在存储上重新着色（只改受影响行的属性，不改字）。
    static func highlight(_ storage: NSTextStorage, edited: NSRange) {
        let (range, tokens) = ConfigSyntax.rehighlightRange(in: storage.mutableString, edited: edited)
        guard range.length > 0 else { return }
        storage.setAttributes(baseAttributes, range: range)
        for token in tokens {
            storage.addAttribute(.foregroundColor, value: ConfigEditorPalette.colors[token.kind.rawValue], range: token.range)
            if token.kind == .section {
                storage.addAttribute(.font, value: ConfigEditorPalette.sectionFont, range: token.range)
            }
        }
    }
}

// MARK: - 文本视图

/// 带行号槽的 `NSTextView`：文字容器整体右移一个槽宽（`textContainerOrigin`），槽、当前行、出错行都画在背景里。
final class ConfigTextView: NSTextView {
    static let verticalInset: CGFloat = 10
    /// 槽和文字之间的空隙。
    static let textGap: CGFloat = 12
    static let trailingPadding: CGFloat = 12

    /// 出错行（从 1 数）。
    var errorLine: Int? {
        didSet { if errorLine != oldValue { setNeedsDisplay(visibleRect) } }
    }

    private(set) var gutterWidth: CGFloat = 0
    private var cachedLineStarts: [Int]?

    private static let digitWidth: CGFloat = ("0" as NSString).size(withAttributes: [.font: ConfigEditorPalette.gutterFont]).width

    /// 各行行首（改字后重算，按需）。
    var lineStarts: [Int] {
        if let cachedLineStarts { return cachedLineStarts }
        let starts = ConfigSyntax.lineStarts(in: textStorage?.mutableString ?? "")
        cachedLineStarts = starts
        return starts
    }

    override var textContainerOrigin: NSPoint {
        NSPoint(x: gutterWidth + Self.textGap, y: textContainerInset.height)
    }

    /// 改了字：行数变了就调槽宽。
    func textDidMutate() {
        cachedLineStarts = nil
        updateGutterWidth()
    }

    private func updateGutterWidth() {
        let digits = max(2, String(lineStarts.count).count)
        let width = (CGFloat(digits) * Self.digitWidth + 20).rounded(.up)
        guard width != gutterWidth else { return }
        gutterWidth = width
        invalidateTextContainerOrigin()
        updateContainerSize()
        setNeedsDisplay(visibleRect)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if gutterWidth == 0 { updateGutterWidth() }
        updateContainerSize()
    }

    private func updateContainerSize() {
        let width = max(40, bounds.width - gutterWidth - Self.textGap - Self.trailingPadding)
        guard let textContainer, textContainer.containerSize.width != width else { return }
        textContainer.containerSize = NSSize(width: width, height: CGFloat.greatestFiniteMagnitude)
    }

    override func setSelectedRanges(_ ranges: [NSValue], affinity: NSSelectionAffinity, stillSelecting: Bool) {
        super.setSelectedRanges(ranges, affinity: affinity, stillSelecting: stillSelecting)
        // 当前行底跟着光标走。
        setNeedsDisplay(visibleRect)
    }

    // MARK: 缩进

    /// Tab：选区跨行时整块缩进，否则插一个制表符。
    override func insertTab(_ sender: Any?) {
        let selection = selectedRange()
        let text = string as NSString
        if selection.length > 0, text.substring(with: selection).contains("\n") {
            transformSelectedLines(ConfigIndentation.indent)
        } else {
            insertText("\t", replacementRange: selection)
        }
    }

    /// ⇧Tab：选中的行（或光标所在行）减一级缩进。
    override func insertBacktab(_ sender: Any?) {
        transformSelectedLines(ConfigIndentation.outdent)
    }

    /// 回车：新行沿用这一行的缩进，节头之后缩进一个制表符。
    override func insertNewline(_ sender: Any?) {
        let selection = selectedRange()
        let text = string as NSString
        let line = text.lineRange(for: NSRange(location: selection.location, length: 0))
        let before = text.substring(with: NSRange(location: line.location, length: selection.location - line.location))
        insertText("\n" + ConfigIndentation.newlineIndentation(after: before), replacementRange: selection)
    }

    private func transformSelectedLines(_ transform: (String) -> String) {
        let text = string as NSString
        let lines = text.lineRange(for: selectedRange())
        let original = text.substring(with: lines)
        let replaced = transform(original)
        guard replaced != original, shouldChangeText(in: lines, replacementString: replaced) else { return }
        textStorage?.replaceCharacters(in: lines, with: replaced)
        didChangeText()
        let length = (replaced as NSString).length - (replaced.hasSuffix("\n") ? 1 : 0)
        setSelectedRange(NSRange(location: lines.location, length: max(0, length)))
    }

    // MARK: 点按

    /// 文字以换行结尾时，最后那一行是空的「额外行片段」（行号槽里有号）。NSTextView 点它（或它下方的空白）
    /// 会把插入点放到上一行行尾，看起来就是「最后一行点不到」。这里把这种单击直接放到文末。
    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        if event.clickCount == 1, event.modifierFlags.intersection([.shift, .command, .option]).isEmpty,
           isAtOrBelowTrailingEmptyLine(point) {
            window?.makeFirstResponder(self)
            let end = (string as NSString).length
            setSelectedRange(NSRange(location: end, length: 0))
            return
        }
        super.mouseDown(with: event)
    }

    /// 视图坐标 `point` 落在结尾空行上或其下方。
    func isAtOrBelowTrailingEmptyLine(_ point: NSPoint) -> Bool {
        guard let layoutManager, let textContainer else { return false }
        layoutManager.ensureLayout(for: textContainer)
        let extra = layoutManager.extraLineFragmentRect
        guard extra.height > 0, (string as NSString).length > 0 else { return false }
        return point.y - textContainerOrigin.y >= extra.minY
    }

    override func characterIndexForInsertion(at point: NSPoint) -> Int {
        guard let window else { return super.characterIndexForInsertion(at: point) }
        let local = convert(window.convertPoint(fromScreen: point), from: nil)
        return isAtOrBelowTrailingEmptyLine(local) ? (string as NSString).length : super.characterIndexForInsertion(at: point)
    }

    // MARK: 跳转

    /// 光标放到第 `line` 行（从 1 数）行首并滚过去。
    func revealLine(_ line: Int) {
        let starts = lineStarts
        let index = min(max(line - 1, 0), starts.count - 1)
        let location = min(starts[index], (string as NSString).length)
        setSelectedRange(NSRange(location: location, length: 0))
        scrollRangeToVisible(NSRange(location: location, length: 0))
        window?.makeFirstResponder(self)
    }

    // MARK: 绘制

    override func drawBackground(in rect: NSRect) {
        super.drawBackground(in: rect)
        guard let layoutManager, let textContainer else { return }
        let origin = textContainerOrigin
        let starts = lineStarts
        let length = (string as NSString).length

        ConfigEditorPalette.gutterBackground.setFill()
        NSRect(x: 0, y: rect.minY, width: gutterWidth, height: rect.height).fill()

        /// 第 `index` 行（从 0 数）占的竖向范围（视图坐标）。
        func lineFrame(_ index: Int) -> NSRect? {
            guard index < starts.count else { return nil }
            let start = starts[index]
            if start >= length {
                let extra = layoutManager.extraLineFragmentRect
                guard extra.height > 0 else { return nil }
                return NSRect(x: 0, y: extra.minY + origin.y, width: bounds.width, height: extra.height)
            }
            let end = index + 1 < starts.count ? starts[index + 1] : length
            let glyphs = layoutManager.glyphRange(forCharacterRange: NSRange(location: start, length: max(end - start, 1)),
                                                  actualCharacterRange: nil)
            guard glyphs.length > 0 else { return nil }
            let first = layoutManager.lineFragmentRect(forGlyphAt: glyphs.location, effectiveRange: nil)
            let last = layoutManager.lineFragmentRect(forGlyphAt: NSMaxRange(glyphs) - 1, effectiveRange: nil)
            return NSRect(x: 0, y: first.minY + origin.y, width: bounds.width, height: last.maxY - first.minY)
        }

        let selection = selectedRange()
        let caretLine = ConfigSyntax.lineIndex(containing: selection.location, starts: starts)
        if selection.length == 0, let frame = lineFrame(caretLine), frame.intersects(rect) {
            ConfigEditorPalette.currentLine.setFill()
            frame.fill()
        }
        let errorIndex = errorLine.map { $0 - 1 }
        if let errorIndex, let frame = lineFrame(errorIndex), frame.intersects(rect) {
            ConfigEditorPalette.errorLine.setFill()
            frame.fill()
            ConfigEditorPalette.errorMarker.setFill()
            NSRect(x: 0, y: frame.minY, width: 2, height: frame.height).fill()
        }

        // 行号：只画与重绘区相交的行。
        let containerRect = rect.offsetBy(dx: -origin.x, dy: -origin.y)
        let glyphRange = layoutManager.glyphRange(forBoundingRect: containerRect, in: textContainer)
        let characters = layoutManager.characterRange(forGlyphRange: glyphRange, actualGlyphRange: nil)
        let textLineHeight = layoutManager.defaultLineHeight(for: ConfigEditorPalette.font)
        let numberHeight = layoutManager.defaultLineHeight(for: ConfigEditorPalette.gutterFont)
        var index = ConfigSyntax.lineIndex(containing: characters.location, starts: starts)
        while index < starts.count, starts[index] <= NSMaxRange(characters) {
            defer { index += 1 }
            guard let frame = lineFrame(index), frame.maxY >= rect.minY else { continue }
            if frame.minY > rect.maxY { break }
            let color: NSColor = index == errorIndex ? ConfigEditorPalette.errorMarker
                : index == caretLine ? ConfigEditorPalette.currentLineNumber : ConfigEditorPalette.lineNumber
            let label = String(index + 1) as NSString
            let attributes: [NSAttributedString.Key: Any] = [.font: ConfigEditorPalette.gutterFont, .foregroundColor: color]
            let width = label.size(withAttributes: attributes).width
            let y = frame.minY + (textLineHeight - numberHeight) / 2
            label.draw(at: NSPoint(x: gutterWidth - 10 - width, y: y), withAttributes: attributes)
        }
    }
}
