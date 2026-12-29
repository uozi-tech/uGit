import AppKit
import UDesignKit

/// 一段 Markdown 正文的排版（PR 正文、评论、回复预览、助手回复）：连着的段落 / 列表一个文本视图（见 `MarkdownFlow`），
/// 标题、代码、引用、表格、带勾选框的列表各自成块。宽度由外面给，高度问 `height(width:)`。
///
/// 内容变长时（助手边写边排）前面没变的块原样留着，只更新最后那块。
final class MarkdownBodyView: NSView {
    /// 高度可能变了（内容换了）。
    var onChange: (() -> Void)?

    private struct Item {
        let view: NSView
        var height: CGFloat?
    }

    private let actions = MarkdownActions()
    private let dimmed: Bool
    private var markdown: String?
    private var pieces: [MarkdownFlow.Piece] = []
    private var items: [Item] = []
    private var measuredWidth: CGFloat?
    private var accent: UDObservation?

    init(dimmed: Bool = false) {
        self.dimmed = dimmed
        super.init(frame: .zero)
        accent = UDObservation(reading: { AccentNSPalette.resolve().ink }, apply: { [weak self] in self?.applyLinkColor($0) })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    // MARK: 内容

    func show(_ markdown: String, onOpen: ((URL) -> Void)?, onToggleTask: ((Int) -> Void)? = nil) {
        setActions(onOpen: onOpen, onToggleTask: onToggleTask)
        guard markdown != self.markdown else { return }
        self.markdown = markdown
        show(MarkdownDocument(markdown).blocks)
    }

    func show(_ blocks: [MarkdownDocument.Block], onOpen: ((URL) -> Void)?, onToggleTask: ((Int) -> Void)? = nil) {
        setActions(onOpen: onOpen, onToggleTask: onToggleTask)
        show(blocks)
    }

    private func setActions(onOpen: ((URL) -> Void)?, onToggleTask: ((Int) -> Void)?) {
        actions.links.onOpenLink = onOpen
        let changed = (actions.toggleTask == nil) != (onToggleTask == nil)
        actions.toggleTask = onToggleTask
        if changed { applyTogglesTasks() }
    }

    private func applyTogglesTasks() {
        for item in items {
            (item.view as? MarkdownTaskListView)?.togglesTasks = actions.toggleTask != nil
            (item.view as? MarkdownQuoteView)?.body.setActions(onOpen: actions.links.onOpenLink, onToggleTask: actions.toggleTask)
        }
    }

    private func show(_ blocks: [MarkdownDocument.Block]) {
        let new = MarkdownFlow.pieces(blocks)
        guard new != pieces else { return }
        for (index, piece) in new.enumerated() {
            if index < pieces.count {
                if pieces[index] == piece { continue }
                if update(items[index].view, to: piece) {
                    items[index].height = nil
                    continue
                }
                discard(items[index].view)
                items[index] = Item(view: makeView(piece))
            } else {
                items.append(Item(view: makeView(piece)))
            }
            addSubview(items[index].view)
        }
        while items.count > new.count { discard(items.removeLast().view) }
        pieces = new
        needsLayout = true
        onChange?()
    }

    private var linkColor: NSColor { AccentNSPalette.resolve().ink }

    private func makeView(_ piece: MarkdownFlow.Piece) -> NSView {
        switch piece {
        case .flow(let blocks): return makeText(.init(source: "", flow: blocks, style: .paragraph(dimmed: dimmed), linkColor: linkColor))
        case .block(let block):
            switch block {
            case .heading(let level, let text):
                let view = MarkdownNSTextView()
                view.delegate = actions.links
                view.apply(.init(source: text, style: .heading(level), linkColor: linkColor))
                view.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
                return view
            case .paragraph(let text): return makeText(.init(source: text, style: .paragraph(dimmed: dimmed), linkColor: linkColor))
            case .list(let items): return MarkdownTaskListView(items, dimmed: dimmed, actions: actions)
            case .code(_, let text):
                let view = MarkdownCodeView()
                view.show(text)
                return view
            case .quote(let blocks):
                let view = MarkdownQuoteView()
                view.body.show(blocks, onOpen: actions.links.onOpenLink, onToggleTask: actions.toggleTask)
                return view
            case .table(let header, let rows):
                let view = MarkdownTableScrollView()
                view.table.apply(.init(header: header, rows: rows, dimmed: dimmed, linkColor: linkColor), onOpenLink: { [actions] in actions.open($0) })
                return view
            case .rule: return BorderLineView()
            }
        }
    }

    private func makeText(_ content: MarkdownNSTextView.Content) -> NSView {
        let view = MarkdownNSTextView.dequeue()
        view.delegate = actions.links
        view.apply(content)
        return view
    }

    /// 同一类的块就地换内容；不行时返回 false，由调用处重建。
    private func update(_ view: NSView, to piece: MarkdownFlow.Piece) -> Bool {
        switch (view, piece) {
        case (let view as MarkdownNSTextView, .flow(let blocks)) where view.content?.flow != nil:
            view.apply(.init(source: "", flow: blocks, style: .paragraph(dimmed: dimmed), linkColor: linkColor))
        case (let view as MarkdownNSTextView, .block(.heading(let level, let text))) where view.content?.style == .heading(level):
            view.apply(.init(source: text, style: .heading(level), linkColor: linkColor))
        case (let view as MarkdownCodeView, .block(.code(_, let text))):
            view.show(text)
        case (let view as MarkdownQuoteView, .block(.quote(let blocks))):
            view.body.show(blocks, onOpen: actions.links.onOpenLink, onToggleTask: actions.toggleTask)
        case (let view as MarkdownTableScrollView, .block(.table(let header, let rows))):
            view.table.apply(.init(header: header, rows: rows, dimmed: dimmed, linkColor: linkColor), onOpenLink: { [actions] in actions.open($0) })
            view.needsLayout = true
        default: return false
        }
        return true
    }

    private func applyLinkColor(_ color: NSColor) {
        for item in items {
            if let view = item.view as? MarkdownNSTextView, var content = view.content {
                content.linkColor = color
                view.apply(content)
            } else if let table = (item.view as? MarkdownTableScrollView)?.table, var content = table.content {
                content.linkColor = color
                table.apply(content, onOpenLink: { [actions] in actions.open($0) })
            }
        }
    }

    /// 文本视图还回去（离开屏幕、换内容时）；标题的读屏角色改过，不回收。
    private func discard(_ view: NSView) {
        view.removeFromSuperview()
        switch view {
        case let view as MarkdownNSTextView where view.content?.style.isHeading == false: view.enqueue()
        case let view as MarkdownCodeView: view.recycle()
        case let view as MarkdownQuoteView: view.body.recycle()
        default: break
        }
    }

    func recycle() {
        items.forEach { discard($0.view) }
        markdown = nil
        pieces = []
        items = []
    }

    // MARK: 排版

    func height(width: CGFloat) -> CGFloat {
        measure(width)
        return items.indices.reduce(0) { $0 + gap(before: $1) + (items[$1].height ?? 0) }
    }

    private func gap(before index: Int) -> CGFloat {
        index == 0 ? 0 : MarkdownMetrics.spacing(after: pieces[index - 1].last, before: pieces[index].first)
    }

    private func measure(_ width: CGFloat) {
        if measuredWidth != width {
            measuredWidth = width
            for index in items.indices { items[index].height = nil }
        }
        for index in items.indices where items[index].height == nil {
            let width = blockWidth(at: index, available: width)
            items[index].height = switch items[index].view {
            case let view as MarkdownNSTextView: view.fittingSize(width: width).height
            case let view as MarkdownCodeView: view.naturalSize.height
            case let view as MarkdownTaskListView: view.height(width: width)
            case let view as MarkdownQuoteView: view.height(width: width)
            case let view as MarkdownTableScrollView: view.table.contentSize.height
            default: 1
            }
        }
    }

    /// 文字按长文限宽；代码块和表格用满整栏。
    private func blockWidth(at index: Int, available: CGFloat) -> CGFloat {
        pieces[index].first.isReadingText ? min(available, UDTextStyle.readingMaxWidth) : available
    }

    override func layout() {
        super.layout()
        measure(bounds.width)
        var y: CGFloat = 0
        for index in items.indices {
            y += gap(before: index)
            let height = items[index].height ?? 0
            items[index].view.frame = NSRect(x: 0, y: y, width: blockWidth(at: index, available: bounds.width), height: height)
            y += height
        }
    }
}

/// 正文里可交互的两件事：打开链接、勾选任务项（第几个任务项，`MarkdownDocument.tasks` 的下标）。
final class MarkdownActions {
    let links = MarkdownLinkHandler()
    var toggleTask: ((Int) -> Void)?

    func open(_ url: URL) {
        if let open = links.onOpenLink { open(url) } else { NSWorkspace.shared.open(url) }
    }
}

/// 引用：左边一条竖线，里面的文字降一档。
final class MarkdownQuoteView: NSView {
    let body = MarkdownBodyView(dimmed: true)
    private static let bar: CGFloat = 3
    private static let leading = bar + UD.Space.md

    init() {
        super.init(frame: .zero)
        addSubview(body)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    func height(width: CGFloat) -> CGFloat { body.height(width: max(width - Self.leading, 0)) }

    override func layout() {
        super.layout()
        body.frame = NSRect(x: Self.leading, y: 0, width: max(bounds.width - Self.leading, 0), height: bounds.height)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.uw10.setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: Self.bar, height: bounds.height), xRadius: 1.5, yRadius: 1.5).fill()
    }
}

/// 表格比栏宽时横向滚动。
final class MarkdownTableScrollView: HorizontalScrollView {
    let table = MarkdownTableNSView()

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        hasHorizontalScroller = true
        autohidesScrollers = true
        verticalScrollElasticity = .none
        documentView = table
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }
}

/// 带勾选框的列表：勾选框是控件，和文字分开排。
final class MarkdownTaskListView: NSView {
    var togglesTasks: Bool { didSet { if togglesTasks != oldValue { rebuildMarkers() } } }

    private let items: [MarkdownDocument.ListItem]
    private let actions: MarkdownActions
    private var markers: [NSView] = []
    private let texts: [MarkdownNSTextView]
    private let style: MarkdownTextStyle
    private static let itemSpacing = UD.Space.xxs + 1

    init(_ items: [MarkdownDocument.ListItem], dimmed: Bool, actions: MarkdownActions) {
        self.items = items
        self.actions = actions
        togglesTasks = actions.toggleTask != nil
        let style = MarkdownTextStyle.paragraph(dimmed: dimmed)
        self.style = style
        texts = items.map { item in
            let view = MarkdownNSTextView()
            view.delegate = actions.links
            view.apply(.init(source: item.text, style: style, linkColor: AccentNSPalette.resolve().ink))
            return view
        }
        super.init(frame: .zero)
        texts.forEach(addSubview)
        rebuildMarkers()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    private func rebuildMarkers() {
        markers.forEach { $0.removeFromSuperview() }
        markers = items.map { item in
            switch item.marker {
            case .bullet: return label("•")
            case .ordered(let number): return label("\(number).")
            case .task(let done):
                let toggle = togglesTasks ? item.taskIndex : nil
                return MarkdownTaskBox(done: done, text: item.text, onToggle: toggle.map { index in { [actions] in actions.toggleTask?(index) } })
            }
        }
        markers.forEach(addSubview)
        needsLayout = true
    }

    private func label(_ text: String) -> NSView {
        let field = NSTextField(labelWithString: text)
        field.font = DrawFont.digits(MarkdownMetrics.bodySize)
        field.textColor = UDNSColor.text3
        return field
    }

    private func markerWidth(_ index: Int) -> CGFloat { max(MarkdownMetrics.markerWidth, ceil(markers[index].fittingSize.width)) }
    private func textX(_ index: Int) -> CGFloat { CGFloat(items[index].level) * MarkdownMetrics.listIndent + markerWidth(index) + UD.Space.xs }

    func height(width: CGFloat) -> CGFloat {
        items.indices.reduce(CGFloat(max(items.count - 1, 0)) * Self.itemSpacing) { $0 + texts[$1].fittingSize(width: max(width - textX($1), 0)).height }
    }

    override func layout() {
        super.layout()
        let baseline = MarkdownTextMeasurer.firstBaseline(for: style)
        var y: CGFloat = 0
        for index in items.indices {
            let x = textX(index), width = max(bounds.width - x, 0), height = texts[index].fittingSize(width: width).height
            texts[index].frame = NSRect(x: x, y: y, width: width, height: height)
            let marker = markers[index], start = CGFloat(items[index].level) * MarkdownMetrics.listIndent
            if marker is MarkdownTaskBox {
                // 方框对准首行大写字母的中线。
                marker.frame = NSRect(x: start, y: y + baseline - style.font.capHeight / 2 - MarkdownTaskBox.side / 2, width: markerWidth(index), height: MarkdownTaskBox.side)
            } else {
                let size = marker.fittingSize
                let isBullet = if case .bullet = items[index].marker { true } else { false }
                marker.frame = NSRect(x: start + (markerWidth(index) - size.width) / (isBullet ? 2 : 1), y: y + baseline - marker.firstBaselineOffsetFromTop, width: size.width, height: size.height)
            }
            y += height + Self.itemSpacing
        }
    }
}

/// 任务勾选框：可点时悬停亮一档、指针变小手，读屏里是带勾选状态的按钮；不可点时只是个图标。
final class MarkdownTaskBox: NSView {
    static let side: CGFloat = 16
    private let done: Bool
    private let onToggle: (() -> Void)?
    private let symbol: UDSymbolView
    private var isHovering = false { didSet { applyColor() } }

    init(done: Bool, text: String, onToggle: (() -> Void)?) {
        self.done = done
        self.onToggle = onToggle
        symbol = UDSymbolView(done ? "checkmark.square.fill" : "square", size: MarkdownMetrics.bodySize - 1)
        super.init(frame: .zero)
        symbol.translatesAutoresizingMaskIntoConstraints = false
        addSubview(symbol)
        NSLayoutConstraint.activate([symbol.centerXAnchor.constraint(equalTo: centerXAnchor), symbol.centerYAnchor.constraint(equalTo: centerYAnchor)])
        applyColor()
        let state = done ? String(localized: "已完成") : String(localized: "未完成")
        setAccessibilityElement(true)
        if onToggle == nil {
            setAccessibilityRole(.image)
            setAccessibilityLabel(state)
        } else {
            toolTip = done ? String(localized: "标记为未完成") : String(localized: "标记为已完成")
            setAccessibilityRole(.button)
            setAccessibilityLabel(MarkdownInline.plainText(text))
            setAccessibilityValue(state)
            setAccessibilitySelected(done)
            setAccessibilityIdentifier("markdown-task")
            addTrackingArea(NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// 勾上的用强调色（nil 跟随切换）。
    private func applyColor() { symbol.color = done ? nil : isHovering ? UDNSColor.text2 : UDNSColor.text3 }

    override var fittingSize: NSSize { NSSize(width: MarkdownMetrics.markerWidth, height: Self.side) }
    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }
    override func mouseDown(with event: NSEvent) { if onToggle == nil { super.mouseDown(with: event) } }
    override func mouseUp(with event: NSEvent) {
        if bounds.contains(convert(event.locationInWindow, from: nil)) { onToggle?() }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if onToggle != nil { CursorRects.clipped([bounds], to: visibleRect).forEach { addCursorRect($0, cursor: .pointingHand) } }
    }

    override func accessibilityPerformPress() -> Bool {
        onToggle?()
        return onToggle != nil
    }
}
