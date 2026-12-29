import AppKit
import CoreText
import GitKit

/// diff 正文：AppKit 自绘、只画可见行（`draw(_:)` 只处理 dirtyRect 里的行）。
///
/// - 行几何来自 `DiffGeometry`，版式（行种类、文本来源、最大列数）来自 `DiffLayout`；
/// - 两种显示：**统一**（一行一条，行号在左侧的 `DiffGutterView`）与**并排**（`DiffSplitLayout` 的
///   行对，左旧右新，各自的行号画在列内）。两种都只画可见行、共用同一份 `CTLine` 行缓存；
/// - 文本用 CoreText 画，`CTLine` 按统一行缓存，普通文字颜色取上下文填充色（不绑在 CTLine 上）；
///   开了语法高亮时 token 颜色绑在 CTLine 上，外观变化时清缓存；每行从版式给的行首状态
///   （`DiffLayout.syntaxState(at:)`，跨行的块注释 / 字符串）开始扫，状态表后台升级上来时清缓存重画；
/// - 行内逐词高亮：配上对的增删行在行底色上再叠一层改动词的底（`DiffInlineHighlights`，只为画到的行算、缓存）；
/// - 不折行，横向滚动；超长行只画前 `DiffLayout.maxDrawnUTF16` 个字符。并排模式的横向滚动由文档宽度
///   多出的部分驱动：两列的文字一起平移（同步滚动），列框、行号、分栏线钉在可视区里；
/// - 鼠标按行选择：单击 / 拖动选一段，shift 扩展，⌘ 单击增减单行；点 hunk 头选中整块；并排时点左列 =
///   删除行、点右列 = 新增行。选区始终是**统一行**下标（`DiffSelection` 与按行暂存不区分模式）；
/// - 折叠行（展开上下文）画成「⋯ 隐藏 N 行 ↓ ↑ 全部」，点按钮经 `onExpand` 交给 `DiffSlot`；
/// - 键盘（U35）：↑↓ 移动当前行（shift 扩展）、n / p 或 ⌥↓ / ⌥↑ 跳下一个 / 上一个 hunk、空格 /
///   ⇧空格翻页、↩ 展开当前折叠行；⌘C 复制、⌘A 全选、esc 清空；⌘ 组合一律不在 `keyDown` 里处理（交给菜单）；
/// - 查找：匹配由 `DiffContainerView` 算好交进来，这里只画高亮。
final class DiffDocumentView: NSView {
    static let textLeading: CGFloat = 22
    static let trailingPadding: CGFloat = 32
    static let maxDrawnUTF16 = DiffLayout.maxDrawnUTF16
    private static let lineCacheLimit = 800
    /// 并排模式：列内行号区左右留白、两个行号之间不需要（每列只有一个号）。
    static let splitNumberPadding: CGFloat = 8

    private(set) var layout: DiffLayout?
    private(set) var mode: DiffViewMode = .unified
    /// 并排版式（只在并排模式下建）。
    private(set) var split: DiffSplitLayout?
    private(set) var geometry: DiffGeometry
    let charWidth: CGFloat
    private let digitWidth: CGFloat
    private let ascent: CGFloat
    private let descent: CGFloat
    private let gutterAscent: CGFloat
    private let gutterDescent: CGFloat

    private var palette: DiffPalette.Resolved?
    private var accentObserver: AccentChangeObserver?
    private var lineCache: [Int: CTLine] = [:]
    /// 行内逐词高亮在 `CTLine` 上的横向区间（x 起止，相对文字起点），跟着行缓存一起失效：区间只按行算一次，
    /// 偏移也只量一次（`CTLineGetOffsetForStringIndex` 每帧都量太贵）。
    private var inlineSpans: [Int: [(start: CGFloat, end: CGFloat)]] = [:]
    /// 行内逐词高亮的缓存（每份版式一个）。
    private var inline: DiffInlineHighlights?
    private var numberCache: [Int: CTLine] = [:]
    private var labelCache: [String: CTLine] = [:]
    private var measuredMaxWidth: CGFloat = 0
    private var widenScheduled = false
    /// 上次排版时的可视宽度（并排模式按它分列）。
    private var lastVisibleWidth: CGFloat = 0

    /// 语法高亮开关（偏好）；语言按文件扩展名选。
    var syntaxHighlighting = true {
        didSet {
            guard syntaxHighlighting != oldValue else { return }
            clearLineCache()
            needsDisplay = true
        }
    }
    private var language: DiffSyntaxLanguage?

    /// 行内逐词高亮（默认开；探针用它在同一轮里量开 / 关的差）。
    var inlineHighlighting = true {
        didSet {
            guard inlineHighlighting != oldValue else { return }
            needsDisplay = true
        }
    }

    private(set) var selection = IndexSet()
    /// 选择变化（行号栏要跟着重画、操作栏要更新）。
    var onSelectionChange: ((IndexSet) -> Void)?
    /// 右键菜单（参数是点中的统一行；选择已按需调整好）。
    var menuProvider: ((Int) -> NSMenu?)?
    /// 点了折叠行上的展开按钮。
    var onExpand: ((DiffExpandAction) -> Void)?
    /// 锚点 / 当前行：显示行下标（统一模式 = 统一行，并排模式 = 行对）。
    private var selectionAnchor: Int?
    private var anchorSide: DiffSide = .right
    /// 键盘当前行（显示行）。
    private(set) var cursor: Int?
    /// 拖动开始时已有的选择（⌘ 拖动时在它基础上追加）。
    private var selectionBase = IndexSet()
    private let markerAdded: CTLine
    private let markerRemoved: CTLine

    /// 交给 VoiceOver 的全文与行偏移（按版式惰性建，换版式清掉；见 `DiffDocumentView+Accessibility`）。
    var accessibilityTextCache: DiffAccessibilityText?

    /// 查找结果（按统一行升序）与当前项下标。
    private(set) var findMatches: [DiffFindMatch] = []
    private(set) var currentMatch: Int?

    override var isFlipped: Bool { true }
    override var isOpaque: Bool { false }
    override var acceptsFirstResponder: Bool { true }

    override init(frame frameRect: NSRect) {
        let font = DiffPalette.font
        ascent = font.ascender
        descent = -font.descender
        charWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        let gutterFont = DiffPalette.gutterFont
        digitWidth = ("0" as NSString).size(withAttributes: [.font: gutterFont]).width
        gutterAscent = gutterFont.ascender
        gutterDescent = -gutterFont.descender
        let lineHeight = ceil(font.ascender - font.descender + font.leading) + 5
        geometry = DiffGeometry(lineHeight: lineHeight)
        markerAdded = Self.makeLine("+", font: font)
        markerRemoved = Self.makeLine("-", font: font)
        super.init(frame: frameRect)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        accentObserver = AccentChangeObserver { [weak self] in
            self?.palette = nil
            self?.needsDisplay = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 文档

    /// 换文档。同一份 diff 的新版式（展开上下文、重载）把选区按 (hunk, 行) 搬过去，并返回 `true`
    /// 表示选区被搬过（调用方要把新选区同步出去）；换了文件则清空。
    @discardableResult
    func setLayout(_ layout: DiffLayout?) -> Bool {
        let previous = self.layout
        self.layout = layout
        clearLineCache()
        inline = layout.map { DiffInlineHighlights(layoutID: $0.id) }
        measuredMaxWidth = 0
        language = layout.flatMap { DiffSyntaxLanguage.forPath($0.file.path) }
        split = mode == .split ? layout.map(DiffSplitLayout.init) : nil
        var remapped = false
        if let previous, let layout, previous.file.path == layout.file.path, !selection.isEmpty {
            selection = previous.remapSelection(selection, to: layout)
            remapped = true
        } else {
            selection = IndexSet()
        }
        selectionAnchor = nil
        selectionBase = IndexSet()
        cursor = nil
        findMatches = []
        currentMatch = nil
        accessibilityTextCache = nil
        updateFrameSize()
        needsDisplay = true
        NSAccessibility.post(element: self, notification: .valueChanged)
        return remapped
    }

    /// 同一份版式换了语法状态表（后台读完新旧全文升级上来）：行不变，只清行缓存重画。
    func adoptSyntax(from layout: DiffLayout) {
        guard let current = self.layout, current.id == layout.id, current.syntax?.id != layout.syntax?.id else { return }
        self.layout = layout
        if syntaxHighlighting, language != nil {
            clearLineCache()
            needsDisplay = true
        }
    }

    /// 切换统一 / 并排。选区（统一行）不变；当前行按所在统一行换算。
    func setMode(_ mode: DiffViewMode) {
        guard mode != self.mode else { return }
        let cursorRow = cursor.flatMap(unifiedRow(forDisplay:))
        self.mode = mode
        split = mode == .split ? layout.map(DiffSplitLayout.init) : nil
        cursor = cursorRow.flatMap(displayRow(forUnified:))
        selectionAnchor = cursor
        selectionBase = IndexSet()
        updateFrameSize()
        needsDisplay = true
    }

    /// 显示行数：统一 = 统一行数，并排 = 行对数。
    var displayRowCount: Int {
        if let split { return split.count }
        return layout?.rowCount ?? 0
    }

    /// 显示行 → 代表它的统一行（并排：优先右列，空位取左列）。
    func unifiedRow(forDisplay row: Int) -> Int? {
        guard row >= 0, row < displayRowCount else { return nil }
        guard let split else { return row }
        let pair = split.pairs[row]
        return pair.row(on: .right) ?? pair.row(on: .left)
    }

    func displayRow(forUnified row: Int) -> Int? {
        guard let layout, row >= 0, row < layout.rowCount else { return nil }
        guard let split else { return row }
        return Int(split.pairOfRow[row])
    }

    private var visibleBounds: NSRect {
        enclosingScrollView?.contentView.bounds ?? visibleRect
    }

    /// 文档尺寸：至少铺满可视区。统一模式横向按最长行估算（绘制时量到更宽的行会再撑开）；并排模式宽 =
    /// 可视宽 + 文字超出一列文字区的部分（多出来的就是两列一起横向滚动的行程）。
    func updateFrameSize() {
        let visible = enclosingScrollView?.contentSize ?? bounds.size
        let rows = displayRowCount
        let estimated = CGFloat(layout?.maxColumns ?? 0) * charWidth
        let textWidth = max(estimated, measuredMaxWidth)
        let width: CGFloat
        if mode == .split {
            let overflow = max(0, textWidth + Self.trailingPadding - splitColumns(visibleWidth: visible.width).textWidth)
            width = visible.width + overflow
        } else {
            width = max(Self.textLeading + textWidth + Self.trailingPadding, visible.width)
        }
        let height = max(geometry.contentHeight(rowCount: rows), visible.height)
        let size = NSSize(width: ceil(width), height: ceil(height))
        if frame.size != size {
            setFrameSize(size)
        }
        if mode == .split, visible.width != lastVisibleWidth {
            needsDisplay = true
        }
        lastVisibleWidth = visible.width
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        invalidatePalette()
    }

    private func invalidatePalette() {
        palette = nil
        // 语法颜色绑在 CTLine 上：外观变了要重建。
        if syntaxHighlighting, language != nil { clearLineCache() }
        labelCache.removeAll(keepingCapacity: true)
        needsDisplay = true
    }

    // MARK: - 查找

    func setFindMatches(_ matches: [DiffFindMatch], current: Int?) {
        findMatches = matches
        currentMatch = current
        needsDisplay = true
    }

    /// 把第 `index` 个匹配设为当前项并滚到可见（不改选区）。
    func showMatch(_ index: Int?) {
        currentMatch = index
        if let index, index < findMatches.count, let row = displayRow(forUnified: findMatches[index].row) {
            scrollRowToVisible(row, centered: true)
        }
        needsDisplay = true
    }

    // MARK: - 绘制

    /// 累计画过的行数（探针用：单帧画的行数应与可见行数成比例，与 diff 总行数无关，见 `DiffScrollCostTests`）。
    /// 并排模式数的是行对。
    private(set) var drawnRowCount = 0

    private struct TextMetrics {
        var lineHeight: CGFloat
        var baselineOffset: CGFloat
        var gutterBaselineOffset: CGFloat
    }

    private var metrics: TextMetrics {
        let lineHeight = geometry.lineHeight
        return TextMetrics(lineHeight: lineHeight,
                           baselineOffset: (lineHeight - (ascent + descent)) / 2 + ascent,
                           gutterBaselineOffset: (lineHeight - (gutterAscent + gutterDescent)) / 2 + gutterAscent)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let layout, let context = NSGraphicsContext.current?.cgContext else { return }
        let palette = resolvedPalette()
        let rows = geometry.rows(intersecting: dirtyRect.minY, dirtyRect.maxY, rowCount: displayRowCount)
        guard !rows.isEmpty else { return }
        drawnRowCount += rows.count

        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        // 内容到底了（比可视区短）：底边两角跟凹槽一样圆（统一模式左边接着行号槽，只圆右下角）。
        let contentBottom = geometry.contentHeight(rowCount: displayRowCount)
        if contentBottom < bounds.height {
            let visible = visibleRect
            context.addPath(DiffContentClip.bottomRounded(CGRect(x: visible.minX, y: 0, width: visible.width, height: contentBottom),
                                                          left: split != nil, right: true))
            context.clip()
        }
        if let split {
            drawSplit(rows: rows, split: split, layout: layout, dirtyRect: dirtyRect, palette: palette, in: context)
        } else {
            drawUnified(rows: rows, layout: layout, dirtyRect: dirtyRect, palette: palette, in: context)
        }
        context.restoreGState()
    }

    private func drawUnified(rows: Range<Int>, layout: DiffLayout, dirtyRect: NSRect, palette: DiffPalette.Resolved, in context: CGContext) {
        let metrics = metrics
        let isFocused = window?.firstResponder === self
        for index in rows {
            let row = layout.rows[index]
            let y = geometry.y(forRow: index)
            let band = CGRect(x: dirtyRect.minX, y: y, width: dirtyRect.width, height: metrics.lineHeight)
            let baseline = y + metrics.baselineOffset

            if row.kind == .gap {
                context.setFillColor(palette.gapBackground)
                context.fill(band)
                drawGap(Int(row.hunk), originX: Self.textLeading, baseline: baseline, palette: palette, in: context)
                drawCursor(at: index, x: visibleBounds.minX, y: y, focused: isFocused, palette: palette, in: context)
                continue
            }
            fillBackground(for: row.kind, band: band, palette: palette, in: context)
            let line = cachedLine(for: index, layout: layout)
            drawInlineChanges(row: index, kind: row.kind, line: line, textX: Self.textLeading, y: y, layout: layout, palette: palette, in: context)
            if selection.contains(index) {
                context.setFillColor(palette.selection)
                context.fill(band)
            }
            drawMarker(for: row.kind, x: 8, baseline: baseline, palette: palette, in: context)
            drawFindHighlights(row: index, line: line, textX: Self.textLeading, y: y, palette: palette, in: context)
            // hunk 头选中时叠了强调色底，info 蓝字压在上面看不清，换回正文色。
            context.setFillColor(row.kind == .hunkHeader && !selection.contains(index) ? palette.hunkText : palette.text)
            context.textPosition = CGPoint(x: Self.textLeading, y: baseline)
            CTLineDraw(line, context)
            drawCursor(at: index, x: visibleBounds.minX, y: y, focused: isFocused, palette: palette, in: context)
        }
    }

    /// 并排模式的列几何（可视区坐标，x 从可视区左边量）。
    struct SplitColumns {
        var columnWidth: CGFloat
        var numberWidth: CGFloat
        /// 一列里文字可用的宽度。
        var textWidth: CGFloat

        func columnX(_ side: DiffSide) -> CGFloat { side == .left ? 0 : columnWidth + 1 }
        func textX(_ side: DiffSide) -> CGFloat { columnX(side) + numberWidth + DiffDocumentView.textLeading }
    }

    func splitColumns(visibleWidth: CGFloat) -> SplitColumns {
        let digits = max(layout?.oldNumberDigits ?? 3, layout?.newNumberDigits ?? 3, 2)
        let numberWidth = ceil(CGFloat(digits) * digitWidth + Self.splitNumberPadding * 2)
        let columnWidth = floor(max(visibleWidth - 1, 0) / 2)
        return SplitColumns(columnWidth: columnWidth, numberWidth: numberWidth,
                            textWidth: max(columnWidth - numberWidth - Self.textLeading, 40))
    }

    private func drawSplit(rows: Range<Int>, split: DiffSplitLayout, layout: DiffLayout, dirtyRect: NSRect,
                           palette: DiffPalette.Resolved, in context: CGContext) {
        let metrics = metrics
        let visible = visibleBounds
        let scrollX = visible.minX
        let columns = splitColumns(visibleWidth: visible.width)
        let isFocused = window?.firstResponder === self

        for index in rows {
            let pair = split.pairs[index]
            let y = geometry.y(forRow: index)
            let baseline = y + metrics.baselineOffset
            let band = CGRect(x: scrollX, y: y, width: visible.width, height: metrics.lineHeight)

            if pair.left == pair.right, pair.left >= 0, layout.rows[Int(pair.left)].kind == .gap || layout.rows[Int(pair.left)].kind == .hunkHeader {
                let row = Int(pair.left)
                if layout.rows[row].kind == .gap {
                    context.setFillColor(palette.gapBackground)
                    context.fill(band)
                    drawGap(Int(layout.rows[row].hunk), originX: scrollX + Self.textLeading, baseline: baseline, palette: palette, in: context)
                } else {
                    context.setFillColor(palette.hunkBackground)
                    context.fill(band)
                    if selection.contains(row) {
                        context.setFillColor(palette.selection)
                        context.fill(band)
                    }
                    let line = cachedLine(for: row, layout: layout)
                    context.setFillColor(selection.contains(row) ? palette.text : palette.hunkText)
                    context.textPosition = CGPoint(x: scrollX + Self.textLeading, y: baseline)
                    CTLineDraw(line, context)
                }
                drawCursor(at: index, x: scrollX, y: y, focused: isFocused, palette: palette, in: context)
                continue
            }

            for side in [DiffSide.left, .right] {
                let cell = CGRect(x: scrollX + columns.columnX(side), y: y, width: columns.columnWidth, height: metrics.lineHeight)
                guard let row = pair.row(on: side) else {
                    context.setFillColor(palette.emptyCell)
                    context.fill(cell)
                    continue
                }
                let kind = layout.rows[row].kind
                fillBackground(for: kind, band: cell, palette: palette, in: context)
                let numberBand = CGRect(x: cell.minX, y: y, width: columns.numberWidth, height: metrics.lineHeight)
                if kind == .added || kind == .removed {
                    context.setFillColor(kind == .added ? palette.addedGutter : palette.removedGutter)
                    context.fill(numberBand)
                } else {
                    context.setFillColor(palette.gutterBackground)
                    context.fill(numberBand)
                }
                if selection.contains(row) {
                    context.setFillColor(palette.selection)
                    context.fill(cell)
                }
                let numbers = layout.lineNumbers(at: row)
                if let number = side == .left ? numbers.old : numbers.new {
                    context.setFillColor(palette.lineNumber)
                    drawNumber(number, rightEdge: cell.minX + columns.numberWidth - Self.splitNumberPadding,
                               baseline: y + metrics.gutterBaselineOffset, in: context)
                }

                // 文字：随文档横向滚动，裁在本列文字区里。
                context.saveGState()
                context.clip(to: CGRect(x: cell.minX + columns.numberWidth, y: y, width: cell.width - columns.numberWidth, height: metrics.lineHeight))
                drawMarker(for: kind, x: cell.minX + columns.numberWidth + 6, baseline: baseline, palette: palette, in: context)
                context.clip(to: CGRect(x: cell.minX + columns.numberWidth + Self.textLeading - 4, y: y,
                                        width: cell.width - columns.numberWidth - Self.textLeading + 4, height: metrics.lineHeight))
                let textX = columns.textX(side)
                let line = cachedLine(for: row, layout: layout)
                drawInlineChanges(row: row, kind: kind, line: line, textX: textX, y: y, layout: layout, palette: palette, in: context)
                drawFindHighlights(row: row, line: line, textX: textX, y: y, palette: palette, in: context)
                context.setFillColor(palette.text)
                context.textPosition = CGPoint(x: textX, y: baseline)
                CTLineDraw(line, context)
                context.restoreGState()
            }
            drawCursor(at: index, x: scrollX + (anchorSide == .left ? 0 : columns.columnWidth + 1), y: y,
                       focused: isFocused, palette: palette, in: context)
        }
        // 分栏线。
        let top = geometry.y(forRow: rows.lowerBound)
        let bottom = geometry.y(forRow: rows.upperBound)
        context.setFillColor(palette.divider)
        context.fill(CGRect(x: scrollX + columns.columnWidth, y: top, width: 1, height: bottom - top))
    }

    private func fillBackground(for kind: DiffLayout.RowKind, band: CGRect, palette: DiffPalette.Resolved, in context: CGContext) {
        switch kind {
        case .added:
            context.setFillColor(palette.addedBackground)
            context.fill(band)
        case .removed:
            context.setFillColor(palette.removedBackground)
            context.fill(band)
        case .hunkHeader:
            context.setFillColor(palette.hunkBackground)
            context.fill(band)
        case .context, .expanded, .gap:
            break
        }
    }

    private func drawMarker(for kind: DiffLayout.RowKind, x: CGFloat, baseline: CGFloat, palette: DiffPalette.Resolved, in context: CGContext) {
        switch kind {
        case .added:
            context.setFillColor(palette.addedMarker)
            context.textPosition = CGPoint(x: x, y: baseline)
            CTLineDraw(markerAdded, context)
        case .removed:
            context.setFillColor(palette.removedMarker)
            context.textPosition = CGPoint(x: x, y: baseline)
            CTLineDraw(markerRemoved, context)
        default:
            break
        }
    }

    /// 键盘当前行：左边一条 2pt 的强调色竖条（只在正文是第一响应者时画）。
    private func drawCursor(at displayRow: Int, x: CGFloat, y: CGFloat, focused: Bool, palette: DiffPalette.Resolved, in context: CGContext) {
        guard focused, cursor == displayRow else { return }
        context.setFillColor(palette.cursor)
        context.fill(CGRect(x: x, y: y, width: 2, height: geometry.lineHeight))
    }

    /// 行内逐词高亮：只有增删行，配对与区间按需算（见 `DiffInlineHighlights`）。
    private func drawInlineChanges(row: Int, kind: DiffLayout.RowKind, line: CTLine, textX: CGFloat, y: CGFloat,
                                   layout: DiffLayout, palette: DiffPalette.Resolved, in context: CGContext) {
        guard inlineHighlighting, kind == .added || kind == .removed, let inline else { return }
        let spans: [(start: CGFloat, end: CGFloat)]
        if let cached = inlineSpans[row] {
            spans = cached
        } else {
            let ranges = inline.ranges(forRow: row, in: layout)
            // 等宽字体：区间之前全是 ASCII 时偏移就是列数 × 字宽；有 CJK / emoji（回退字体、宽度不定）才问
            // CoreText（`CTLineGetOffsetForStringIndex` 第一次问一行要排版，每次十几微秒）。
            let units = ranges.isEmpty ? [] : Array(layout.displayText(at: row).utf16.prefix(ranges.last.map { $0.location + $0.length } ?? 0))
            let asciiEnd = units.firstIndex { $0 >= 0x80 } ?? units.count
            func offset(_ index: Int) -> CGFloat {
                index <= asciiEnd ? CGFloat(index) * charWidth : CTLineGetOffsetForStringIndex(line, index, nil)
            }
            spans = ranges.map { (offset($0.location), offset($0.location + $0.length)) }
            inlineSpans[row] = spans
        }
        guard !spans.isEmpty else { return }
        context.setFillColor(kind == .added ? palette.addedInline : palette.removedInline)
        // 取整到点：轴对齐整点的矩形填充不走抗锯齿，比小数坐标便宜得多（每帧要填上百个）。
        let top = (y + 1).rounded(.down), height = (geometry.lineHeight - 2).rounded(.down)
        for span in spans {
            let start = (textX + span.start).rounded(.down)
            let end = max((textX + span.end).rounded(.up), start + 2)
            context.fill(CGRect(x: start, y: top, width: end - start, height: height))
        }
    }

    /// 探针 / 测试用：这份版式累计算过区间的行对数。
    var inlineComputedPairs: Int { inline?.computedPairs ?? 0 }

    private func drawFindHighlights(row: Int, line: CTLine, textX: CGFloat, y: CGFloat, palette: DiffPalette.Resolved, in context: CGContext) {
        guard !findMatches.isEmpty else { return }
        var index = DiffFinder.firstMatch(atOrAfter: row, in: findMatches)
        while index < findMatches.count, findMatches[index].row == row {
            let range = findMatches[index].range
            let start = CTLineGetOffsetForStringIndex(line, range.location, nil)
            let end = CTLineGetOffsetForStringIndex(line, range.location + range.length, nil)
            let rect = CGRect(x: textX + start, y: y + 1, width: max(end - start, 2), height: geometry.lineHeight - 2)
            if index == currentMatch {
                // 当前匹配：中等浓度的底 + 1pt 实色描边。原先 75% 的实底把文字（尤其浅色语法色）吃掉了。
                context.setFillColor(palette.findCurrent)
                context.fill(rect)
                context.setStrokeColor(palette.findCurrentOutline)
                context.setLineWidth(1)
                context.stroke(rect.insetBy(dx: 0.5, dy: 0.5))
            } else {
                context.setFillColor(palette.findMatch)
                context.fill(rect)
            }
            index += 1
        }
    }

    private func drawNumber(_ number: Int, rightEdge: CGFloat, baseline: CGFloat, in context: CGContext) {
        let line: CTLine
        if let cached = numberCache[number] {
            line = cached
        } else {
            if numberCache.count > 4000 { numberCache.removeAll(keepingCapacity: true) }
            line = Self.makeLine(String(number), font: DiffPalette.gutterFont)
            numberCache[number] = line
        }
        context.textPosition = CGPoint(x: rightEdge - CGFloat(DiffLayout.digits(number)) * digitWidth, y: baseline)
        CTLineDraw(line, context)
    }

    // MARK: 折叠行

    /// 折叠行上的一段：说明文字（`action == nil`）或一个展开按钮。
    struct GapItem: Equatable {
        var label: String
        var action: DiffExpandAction?
    }

    func gapItems(_ gap: Int) -> [GapItem] {
        guard let layout, gap >= 0, gap < layout.gaps.count else { return [] }
        let info = layout.gaps[gap]
        var items: [GapItem] = []
        if let count = info.count {
            items.append(GapItem(label: String(localized: "⋯ 隐藏 \(count) 行"), action: nil))
        } else {
            items.append(GapItem(label: String(localized: "⋯ 后面还有内容"), action: nil))
        }
        for action in layout.expandActions(forGap: gap) {
            switch action {
            case .down(_, let count):
                items.append(GapItem(label: String(localized: "↓ 展开 \(count) 行"), action: action))
            case .up(_, let count):
                items.append(GapItem(label: String(localized: "↑ 展开 \(count) 行"), action: action))
            case .all:
                items.append(GapItem(label: info.count == nil ? String(localized: "展开到文件末尾") : String(localized: "全部展开"), action: action))
            }
        }
        return items
    }

    private static let gapItemSpacing: CGFloat = 16

    /// 折叠行各段的横向区间（文档坐标），绘制与命中测试共用。
    func gapZones(_ gap: Int, originX: CGFloat) -> [(range: ClosedRange<CGFloat>, item: GapItem)] {
        var x = originX
        var zones: [(ClosedRange<CGFloat>, GapItem)] = []
        for item in gapItems(gap) {
            let width = CGFloat(CTLineGetTypographicBounds(label(item), nil, nil, nil))
            zones.append((x - 4...x + width + 4, item))
            x += width + Self.gapItemSpacing
        }
        return zones
    }

    private func label(_ item: GapItem) -> CTLine {
        let key = (item.action == nil ? "t:" : "a:") + item.label
        if let line = labelCache[key] { return line }
        let line = Self.makeLine(item.label, font: item.action == nil ? DiffPalette.gapFont : DiffPalette.gapActionFont)
        labelCache[key] = line
        return line
    }

    private func drawGap(_ gap: Int, originX: CGFloat, baseline: CGFloat, palette: DiffPalette.Resolved, in context: CGContext) {
        for zone in gapZones(gap, originX: originX) {
            context.setFillColor(zone.item.action == nil ? palette.textSecondary : palette.hunkText)
            context.textPosition = CGPoint(x: zone.range.lowerBound + 4, y: baseline)
            CTLineDraw(label(zone.item), context)
        }
    }

    // MARK: 行缓存

    private func resolvedPalette() -> DiffPalette.Resolved {
        if let palette { return palette }
        let resolved = DiffPalette.Resolved(appearance: effectiveAppearance, accent: .resolve())
        palette = resolved
        return resolved
    }

    private func clearLineCache() {
        lineCache.removeAll(keepingCapacity: true)
        inlineSpans.removeAll(keepingCapacity: true)
    }

    private func cachedLine(for index: Int, layout: DiffLayout) -> CTLine {
        if let line = lineCache[index] { return line }
        if lineCache.count >= Self.lineCacheLimit {
            clearLineCache()
        }
        let text = layout.displayText(at: index)
        let line: CTLine
        if syntaxHighlighting, let language, layout.rows[index].kind != .hunkHeader {
            line = Self.makeHighlightedLine(text, language: language, state: layout.syntaxState(at: index), palette: resolvedPalette())
        } else {
            line = Self.makeLine(text, font: DiffPalette.font)
        }
        lineCache[index] = line
        noteWidth(CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil)))
        return line
    }

    /// 实测行宽超过估算时撑开文档（非 ASCII 字符的实际宽度与估算不同）。不在 draw 里改 frame。
    private func noteWidth(_ width: CGFloat) {
        guard width > measuredMaxWidth else { return }
        measuredMaxWidth = width
        let needed = mode == .split
            ? lastVisibleWidth + max(0, width + Self.trailingPadding - splitColumns(visibleWidth: lastVisibleWidth).textWidth)
            : Self.textLeading + width + Self.trailingPadding
        guard needed > frame.width, !widenScheduled else { return }
        widenScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.widenScheduled = false
            self?.updateFrameSize()
        }
    }

    static func makeLine(_ text: String, font: NSFont) -> CTLine {
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font,
            NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String): true,
        ]
        return CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: attributes))
    }

    /// 语法高亮的行：普通文字仍取上下文填充色，token 绑上自己的颜色。
    static func makeHighlightedLine(_ text: String, language: DiffSyntaxLanguage, state: DiffSyntaxState = .normal,
                                    palette: DiffPalette.Resolved) -> CTLine {
        var state = state
        let tokens = DiffSyntaxHighlighter.tokens(text, language: language, state: &state)
        guard !tokens.isEmpty else { return makeLine(text, font: DiffPalette.font) }
        let fromContext = NSAttributedString.Key(kCTForegroundColorFromContextAttributeName as String)
        let foreground = NSAttributedString.Key(kCTForegroundColorAttributeName as String)
        let string = NSMutableAttributedString(string: text, attributes: [.font: DiffPalette.font, fromContext: true])
        let length = string.length
        for token in tokens where token.range.location < length {
            let range = NSRange(location: token.range.location, length: min(token.range.length, length - token.range.location))
            string.addAttributes([fromContext: false, foreground: palette.syntax[token.kind.rawValue]], range: range)
        }
        return CTLineCreateWithAttributedString(string)
    }

    // MARK: - 命中测试

    /// 点在哪个显示行、并排时在哪一列（文档坐标）。
    private func hit(_ event: NSEvent) -> (row: Int, side: DiffSide, point: NSPoint)? {
        let point = convert(event.locationInWindow, from: nil)
        guard let row = geometry.row(atY: point.y, rowCount: displayRowCount) else { return nil }
        var side = DiffSide.right
        if mode == .split {
            let visible = visibleBounds
            side = point.x - visible.minX < splitColumns(visibleWidth: visible.width).columnWidth ? .left : .right
        }
        return (row, side, point)
    }

    /// 显示行是折叠行时，返回点中的展开动作（点在说明文字或空白处为 `nil`）。
    private func gapAction(atDisplayRow row: Int, x: CGFloat) -> (isGap: Bool, action: DiffExpandAction?) {
        guard let layout, let unified = unifiedRow(forDisplay: row), layout.rows[unified].kind == .gap else { return (false, nil) }
        let originX = mode == .split ? visibleBounds.minX + Self.textLeading : Self.textLeading
        let zone = gapZones(Int(layout.rows[unified].hunk), originX: originX).first { $0.range.contains(x) && $0.item.action != nil }
        return (true, zone?.item.action)
    }

    // MARK: - 选择

    /// 单击某显示行（某一侧）选中的统一行。
    private func rowsForClick(_ row: Int, side: DiffSide) -> IndexSet {
        guard let layout else { return IndexSet() }
        if let split { return split.rowsForClick(pair: row, side: side, in: layout) }
        if layout.rows[row].kind == .gap { return IndexSet() }
        if layout.rows[row].kind == .hunkHeader, let range = layout.rowRange(ofHunkAt: row) {
            return IndexSet(integersIn: range)
        }
        return IndexSet(integer: row)
    }

    /// 从锚点拖 / 扩展到某显示行选中的统一行。
    private func rowsForRange(from anchor: Int, to row: Int, side: DiffSide) -> IndexSet {
        guard let layout else { return IndexSet() }
        if let split { return split.rowsForRange(from: anchor, to: row, side: side, in: layout) }
        return IndexSet(integersIn: min(anchor, row)...max(anchor, row))
    }

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        guard let hit = hit(event), layout != nil else { return }
        let gap = gapAction(atDisplayRow: hit.row, x: hit.point.x)
        if gap.isGap {
            cursor = hit.row
            needsDisplay = true
            if let action = gap.action { onExpand?(action) }
            return
        }
        let row = hit.row
        let flags = event.modifierFlags
        cursor = row
        if flags.contains(.shift), let anchor = selectionAnchor {
            setSelection(selectionBase.union(rowsForRange(from: anchor, to: row, side: anchorSide)))
            return
        }
        if flags.contains(.command) {
            // ⌘ 单击：增减这一行（hunk 头增减整块），之后拖动在此基础上追加。
            var next = selection
            let rows = rowsForClick(row, side: hit.side)
            if rows.isSubset(of: selection), !rows.isEmpty { next.subtract(rows) } else { next.formUnion(rows) }
            selectionBase = next
            selectionAnchor = row
            anchorSide = hit.side
            setSelection(next)
            return
        }
        selectionBase = IndexSet()
        selectionAnchor = row
        anchorSide = hit.side
        setSelection(rowsForClick(row, side: hit.side))
    }

    override func mouseDragged(with event: NSEvent) {
        guard let anchor = selectionAnchor, let hit = hit(event) else { return }
        cursor = hit.row
        setSelection(selectionBase.union(rowsForRange(from: anchor, to: hit.row, side: anchorSide)))
        autoscroll(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard let hit = hit(event), layout != nil else { return nil }
        if gapAction(atDisplayRow: hit.row, x: hit.point.x).isGap { return nil }
        let clicked = rowsForClick(hit.row, side: hit.side)
        // 右键点在选择之外：先改成选中这一行（hunk 头为整块）。
        if !clicked.isEmpty, !clicked.isSubset(of: selection) {
            selectionAnchor = hit.row
            anchorSide = hit.side
            selectionBase = IndexSet()
            cursor = hit.row
            setSelection(clicked)
        }
        return menuProvider?(clicked.first ?? unifiedRow(forDisplay: hit.row) ?? 0)
    }

    /// 外部清空选择（比如操作完成后）。
    func clearSelection() {
        selectionAnchor = nil
        selectionBase = IndexSet()
        setSelection(IndexSet())
    }

    private func setSelection(_ rows: IndexSet) {
        guard rows != selection else {
            needsDisplay = true  // 当前行可能变了
            return
        }
        selection = rows
        needsDisplay = true
        onSelectionChange?(rows)
        NSAccessibility.post(element: self, notification: .selectedTextChanged)
    }

    /// ⌘C 写入的剪贴板（测试换成独立的 `NSPasteboard(name:)`）。
    var pasteboard: NSPasteboard = .general

    @objc func copy(_ sender: Any?) {
        guard let layout, !selection.isEmpty else { return }
        pasteboard.clearContents()
        pasteboard.setString(layout.copyText(rows: selection), forType: .string)
    }

    override func selectAll(_ sender: Any?) {
        guard let layout, layout.rowCount > 0 else { return }
        selectionAnchor = 0
        selectionBase = IndexSet()
        setSelection(IndexSet(integersIn: 0..<layout.rowCount))
    }

    override func cancelOperation(_ sender: Any?) {
        clearSelection()
    }

    // MARK: - 查找（交给容器）

    /// 查找动作从正文开始走响应链：交给容器（`NSResponder` 自带的实现不往上转）。
    @objc override func performTextFinderAction(_ sender: Any?) {
        container?.performTextFinderAction(sender)
    }

    @objc func performFindPanelAction(_ sender: Any?) {
        container?.performFindPanelAction(sender)
    }

    private var container: DiffContainerView? {
        var view = superview
        while let current = view {
            if let container = current as? DiffContainerView { return container }
            view = current.superview
        }
        return nil
    }

    override func becomeFirstResponder() -> Bool {
        needsDisplay = true
        return super.becomeFirstResponder()
    }

    override func resignFirstResponder() -> Bool {
        needsDisplay = true
        return super.resignFirstResponder()
    }

    // MARK: - 键盘（U35）

    /// 不带 ⌘ 的按键：↑↓（shift 扩展、⌥ 跳 hunk）、n / p、空格 / ⇧空格、PageUp / PageDown / Home / End、↩。
    /// 带 ⌘ / ⌃ 的一律交给 `super`（经响应链与菜单），不抢全局快捷键。
    override func keyDown(with event: NSEvent) {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask).subtracting([.numericPad, .function, .capsLock])
        guard !flags.contains(.command), !flags.contains(.control), layout != nil else {
            super.keyDown(with: event)
            return
        }
        let characters = event.charactersIgnoringModifiers ?? ""
        let option = flags.contains(.option)
        let shift = flags.contains(.shift)
        switch characters.unicodeScalars.first.map({ Int($0.value) }) {
        case NSDownArrowFunctionKey where option, Int(("n" as UnicodeScalar).value) where flags.isEmpty:
            jumpToHunk(forward: true)
        case NSUpArrowFunctionKey where option, Int(("p" as UnicodeScalar).value) where flags.isEmpty:
            jumpToHunk(forward: false)
        case NSDownArrowFunctionKey:
            moveCursor(by: 1, extending: shift)
        case NSUpArrowFunctionKey:
            moveCursor(by: -1, extending: shift)
        case Int((" " as UnicodeScalar).value):
            scrollPage(down: !shift)
        case NSPageDownFunctionKey:
            scrollPage(down: true)
        case NSPageUpFunctionKey:
            scrollPage(down: false)
        case NSHomeFunctionKey:
            scrollToOffset(0)
        case NSEndFunctionKey:
            scrollToOffset(.greatestFiniteMagnitude)
        case 0x0D, 0x03:  // ↩ / Enter
            expandAtCursor()
        default:
            super.keyDown(with: event)
        }
    }

    /// ↑↓：当前行移一行并单选它；shift 时从锚点扩展到当前行。
    func moveCursor(by offset: Int, extending: Bool = false) {
        let count = displayRowCount
        guard count > 0 else { return }
        let start = cursor ?? selection.first.flatMap(displayRow(forUnified:)) ?? (offset > 0 ? -1 : count)
        let next = min(max(start + offset, 0), count - 1)
        cursor = next
        if extending, let anchor = selectionAnchor {
            setSelection(selectionBase.union(rowsForRange(from: anchor, to: next, side: anchorSide)))
        } else {
            selectionAnchor = next
            selectionBase = IndexSet()
            var rows = rowsForClick(next, side: anchorSide)
            if rows.isEmpty, mode == .split {
                // 这一侧是空位：选另一侧。
                let other: DiffSide = anchorSide == .left ? .right : .left
                rows = rowsForClick(next, side: other)
            }
            // 键盘移到 hunk 头只选头这一行对应的整块会太跳：只在点击时选整块，键盘停在头上不选。
            if let layout, let unified = unifiedRow(forDisplay: next), layout.rows[unified].kind == .hunkHeader {
                rows = IndexSet()
            }
            setSelection(rows)
        }
        scrollRowToVisible(next, centered: false)
    }

    /// n / p：跳到下一个 / 上一个 hunk 头，选中整块，滚到可视区上部。
    func jumpToHunk(forward: Bool) {
        guard let layout else { return }
        let current = cursor.flatMap(unifiedRow(forDisplay:))
        let target = forward ? layout.nextHunkHeader(after: current) : layout.previousHunkHeader(before: current)
        guard let header = target, let display = displayRow(forUnified: header) else {
            NSSound.beep()
            return
        }
        cursor = display
        selectionAnchor = display
        selectionBase = IndexSet()
        setSelection(layout.rowRange(ofHunkAt: header).map { IndexSet(integersIn: $0) } ?? IndexSet(integer: header))
        scrollRowToTop(display)
    }

    func expandAtCursor() {
        guard let cursor, let layout, let unified = unifiedRow(forDisplay: cursor), layout.rows[unified].kind == .gap else {
            NSSound.beep()
            return
        }
        if let action = layout.expandActions(forGap: Int(layout.rows[unified].hunk)).last {
            onExpand?(action)
        }
    }

    func scrollRowToVisible(_ row: Int, centered: Bool) {
        guard let clip = enclosingScrollView?.contentView else { return }
        let y = geometry.y(forRow: row)
        let visible = clip.bounds
        if centered {
            if y < visible.minY || y + geometry.lineHeight > visible.maxY {
                scrollToOffset(y - visible.height / 2)
            }
        } else {
            scrollToVisible(NSRect(x: visible.minX, y: y, width: 1, height: geometry.lineHeight))
            enclosingScrollView?.reflectScrolledClipView(clip)
        }
    }

    /// 把某行放到可视区顶部（留两行余量），跳 hunk 用。
    func scrollRowToTop(_ row: Int) {
        scrollToOffset(geometry.y(forRow: row) - geometry.lineHeight * 2)
    }

    private func scrollPage(down: Bool) {
        guard let clip = enclosingScrollView?.contentView else { return }
        let page = max(clip.bounds.height - geometry.lineHeight * 2, geometry.lineHeight)
        scrollToOffset(clip.bounds.minY + (down ? page : -page))
    }

    /// 竖向滚到 `y`（夹在文档范围内），不做动画。
    func scrollToOffset(_ y: CGFloat) {
        guard let scrollView = enclosingScrollView else { return }
        let clip = scrollView.contentView
        let maxY = max(0, frame.height - clip.bounds.height)
        clip.scroll(to: NSPoint(x: clip.bounds.minX, y: min(max(y, 0), maxY)))
        scrollView.reflectScrolledClipView(clip)
    }
}

extension DiffDocumentView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(copy(_:)) { return !selection.isEmpty }
        if menuItem.action == #selector(performTextFinderAction(_:)) || menuItem.action == #selector(performFindPanelAction(_:)) {
            return layout != nil
        }
        return true
    }
}
