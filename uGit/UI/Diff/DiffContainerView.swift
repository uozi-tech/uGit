import AppKit
import CoreText
import GitKit
import SwiftUI

/// 行号栏：放在滚动视图左边（不在剪辑视图里），横向滚动时不动；纵向按剪辑视图的偏移画对应的行。
/// 只在统一模式下显示（并排模式的行号画在各列里）。
///
/// 没用 `NSRulerView`：嵌在 SwiftUI 里时 `NSScrollView.tile()` 不给标尺让位，正文会被标尺盖住。
final class DiffGutterView: NSView {
    /// 累计画过的行号行数（探针用，同 `DiffDocumentView.drawnRowCount`）。
    private(set) var drawnRowCount = 0

    weak var document: DiffDocumentView?
    weak var clipView: NSClipView?
    private var palette: DiffPalette.Resolved?
    private var accentObserver: AccentChangeObserver?
    private var numberCache: [Int: CTLine] = [:]
    private let digitWidth: CGFloat
    private let ascent: CGFloat
    private let descent: CGFloat
    static let padding: CGFloat = 8
    static let columnGap: CGFloat = 10

    override init(frame frameRect: NSRect) {
        let font = DiffPalette.gutterFont
        digitWidth = ("0" as NSString).size(withAttributes: [.font: font]).width
        ascent = font.ascender
        descent = -font.descender
        super.init(frame: frameRect)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
        accentObserver = AccentChangeObserver { [weak self] in
            self?.palette = nil
            self?.needsDisplay = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    /// 旧 / 新行号两列的宽度（至少两位数宽）。
    private func columnWidths(for layout: DiffLayout?) -> (CGFloat, CGFloat) {
        (CGFloat(max(layout?.oldNumberDigits ?? 3, 2)) * digitWidth,
         CGFloat(max(layout?.newNumberDigits ?? 3, 2)) * digitWidth)
    }

    var preferredWidth: CGFloat {
        let (old, new) = columnWidths(for: document?.layout)
        return ceil(Self.padding * 2 + Self.columnGap + old + new)
    }

    func documentDidChange() {
        numberCache.removeAll(keepingCapacity: true)
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        palette = nil
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let palette = self.palette ?? DiffPalette.Resolved(appearance: effectiveAppearance, accent: .resolve())
        self.palette = palette
        // 内容到底了：槽也只画到内容底边，左下角跟凹槽一样圆（与正文的右下角一起成一个圆角块）。
        if let document, document.layout != nil, document.mode == .unified {
            let bottom = document.geometry.contentHeight(rowCount: document.displayRowCount) - (clipView?.bounds.origin.y ?? 0)
            if bottom < bounds.height {
                context.addPath(DiffContentClip.bottomRounded(CGRect(x: 0, y: 0, width: bounds.width, height: max(0, bottom)),
                                                              left: true, right: false))
                context.clip()
            }
        }
        context.setFillColor(palette.gutterBackground)
        context.fill(dirtyRect)
        guard let document, let layout = document.layout, document.mode == .unified else { return }

        let geometry = document.geometry
        // 本视图的 y=0 对应文档里剪辑视图顶边的位置。
        let offset = clipView?.bounds.origin.y ?? 0
        let rows = geometry.rows(intersecting: dirtyRect.minY + offset, dirtyRect.maxY + offset, rowCount: layout.rowCount)
        guard !rows.isEmpty else { return }
        drawnRowCount += rows.count

        let (oldWidth, newWidth) = columnWidths(for: layout)
        let oldRight = Self.padding + oldWidth
        let newRight = oldRight + Self.columnGap + newWidth

        context.saveGState()
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        let lineHeight = geometry.lineHeight
        let baselineOffset = (lineHeight - (ascent + descent)) / 2 + ascent
        let selection = document.selection

        for index in rows {
            let row = layout.rows[index]
            let y = geometry.y(forRow: index) - offset
            let band = CGRect(x: 0, y: y, width: bounds.width, height: lineHeight)
            switch row.kind {
            case .added:
                context.setFillColor(palette.addedGutter)
                context.fill(band)
            case .removed:
                context.setFillColor(palette.removedGutter)
                context.fill(band)
            case .hunkHeader:
                context.setFillColor(palette.hunkBackground)
                context.fill(band)
            case .gap:
                context.setFillColor(palette.gapBackground)
                context.fill(band)
            case .context, .expanded:
                break
            }
            if selection.contains(index) {
                context.setFillColor(palette.selection)
                context.fill(band)
            }
            let numbers = layout.lineNumbers(at: index)
            context.setFillColor(palette.lineNumber)
            let baseline = y + baselineOffset
            if let old = numbers.old {
                draw(number: old, rightEdge: oldRight, baseline: baseline, in: context)
            }
            if let new = numbers.new {
                draw(number: new, rightEdge: newRight, baseline: baseline, in: context)
            }
        }
        context.restoreGState()
    }

    private func draw(number: Int, rightEdge: CGFloat, baseline: CGFloat, in context: CGContext) {
        let line: CTLine
        if let cached = numberCache[number] {
            line = cached
        } else {
            if numberCache.count > 4000 { numberCache.removeAll(keepingCapacity: true) }
            line = DiffDocumentView.makeLine(String(number), font: DiffPalette.gutterFont)
            numberCache[number] = line
        }
        let width = CGFloat(DiffLayout.digits(number)) * digitWidth
        context.textPosition = CGPoint(x: rightEdge - width, y: baseline)
        CTLineDraw(line, context)
    }

    // 点行号栏也能按行选择（转交给正文）。
    override func mouseDown(with event: NSEvent) { document?.mouseDown(with: event) }
    override func mouseDragged(with event: NSEvent) { document?.mouseDragged(with: event) }
}

/// 查找条 + 行号栏 + 滚动视图的容器：自己排布，监听滚动同步行号栏（并排模式下横向滚动时重画正文的
/// 钉住部分），并负责查找（⌘F / ⌘G / ⇧⌘G）。
///
/// 查找走响应链：主菜单的「查找…」等项（`performTextFinderAction:` / `performFindPanelAction:`）
/// 从第一响应者（正文）一路上来到这里；菜单里没有这些项时，`performKeyEquivalent` 先让主菜单试，
/// 菜单不接才自己处理 ⌘F / ⌘G（只在焦点在本 diff 里时，不抢别处的快捷键，ux-lessons G5）。
final class DiffContainerView: NSView {
    let scrollView: NSScrollView = OverlayScrollView()
    let document = DiffDocumentView(frame: .zero)
    let gutter = DiffGutterView(frame: .zero)
    let findBar = DiffFindBar(frame: .zero)
    var onSelectionChange: ((IndexSet) -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var lastScrollX: CGFloat = 0

    private var findTask: Task<Void, Never>?
    private(set) var findQuery = ""
    private(set) var findTruncated = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.documentView = document
        gutter.document = document
        gutter.clipView = scrollView.contentView
        document.onSelectionChange = { [weak self] rows in
            guard let self else { return }
            self.gutter.needsDisplay = true
            self.onSelectionChange?(rows)
        }
        findBar.isHidden = true
        findBar.onQueryChange = { [weak self] query in self?.search(query, debounce: true) }
        findBar.onNext = { [weak self] in self?.findNext(forward: true) }
        findBar.onPrevious = { [weak self] in self?.findNext(forward: false) }
        findBar.onClose = { [weak self] in self?.hideFindBar() }
        addSubview(scrollView)
        addSubview(gutter)
        addSubview(findBar)

        let clip = scrollView.contentView
        clip.postsBoundsChangedNotifications = true
        observers.append(NotificationCenter.default.addObserver(forName: NSView.boundsDidChangeNotification, object: clip, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.clipBoundsChanged() }
        })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        findTask?.cancel()
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    override var isFlipped: Bool { true }

    private func clipBoundsChanged() {
        gutter.needsDisplay = true
        // 并排模式：列框 / 行号 / 分栏线钉在可视区里，横向滚动时整块重画（只画可见行）。
        let x = scrollView.contentView.bounds.minX
        if document.mode == .split, x != lastScrollX {
            document.needsDisplay = true
        }
        lastScrollX = x
    }

    override func layout() {
        super.layout()
        // 查找框浮在右上角、盖在正文上，不占正文的高度。
        findBar.frame = DiffFindBar.frame(in: bounds.width)
        let gutterWidth = document.mode == .split ? 0 : min(gutter.preferredWidth, bounds.width)
        gutter.isHidden = document.mode == .split
        gutter.frame = NSRect(x: 0, y: 0, width: gutterWidth, height: bounds.height)
        scrollView.frame = NSRect(x: gutterWidth, y: 0, width: bounds.width - gutterWidth, height: bounds.height)
        document.updateFrameSize()
    }

    func setLayout(_ layout: DiffLayout) {
        let sameFile = document.layout?.file.path == layout.file.path
        let previousOffset = scrollView.contentView.bounds.origin
        let remapped = document.setLayout(layout)
        gutter.documentDidChange()
        needsLayout = true
        layoutSubtreeIfNeeded()
        // 同一文件重载（文件监听刷新、展开上下文）保持滚动位置；换文件回到顶部。
        document.scroll(sameFile ? previousOffset : .zero)
        scrollView.reflectScrolledClipView(scrollView.contentView)
        gutter.needsDisplay = true
        if remapped {
            // 选区搬到了新版式上（行下标变了）：同步出去。不在视图更新期间直接写被观察的状态。
            let rows = document.selection
            DispatchQueue.main.async { [weak self] in self?.onSelectionChange?(rows) }
        }
        if !findBar.isHidden, !findQuery.isEmpty { search(findQuery, debounce: false) }
    }

    /// 统一 / 并排。
    func setMode(_ mode: DiffViewMode) {
        guard mode != document.mode else { return }
        let anchorRow = document.cursor.flatMap(document.unifiedRow(forDisplay:))
            ?? topVisibleUnifiedRow()
        document.setMode(mode)
        needsLayout = true
        layoutSubtreeIfNeeded()
        // 换模式后尽量停在原来那一行附近。
        if let anchorRow, let display = document.displayRow(forUnified: anchorRow) {
            document.scrollToOffset(document.geometry.y(forRow: display) - document.geometry.lineHeight * 2)
        }
        gutter.needsDisplay = true
        document.needsDisplay = true
    }

    private func topVisibleUnifiedRow() -> Int? {
        let geometry = document.geometry
        guard let display = geometry.row(atY: scrollView.contentView.bounds.minY + geometry.lineHeight * 2,
                                          rowCount: document.displayRowCount) else { return nil }
        return document.unifiedRow(forDisplay: display)
    }

    // MARK: - 查找

    var isFindBarVisible: Bool { !findBar.isHidden }

    /// ⌘F：出现查找条、聚焦输入框（有上次的词就全选，直接打字替换）。
    func showFindBar() {
        guard document.layout != nil else { return }
        if findBar.isHidden {
            findBar.isHidden = false
            needsLayout = true
            layoutSubtreeIfNeeded()
        }
        window?.makeFirstResponder(findBar.field)
        findBar.field.selectText(nil)
        if !findQuery.isEmpty { search(findQuery, debounce: false) }
    }

    /// esc / 关闭按钮：收起查找条、清掉高亮，焦点还给正文。
    func hideFindBar() {
        findTask?.cancel()
        findBar.isHidden = true
        document.setFindMatches([], current: nil)
        needsLayout = true
        window?.makeFirstResponder(document)
    }

    /// ⌘G / ⇧⌘G / 查找条里的 ↩：跳到下一个 / 上一个匹配（回绕）。查找条没出现时先出现。
    func findNext(forward: Bool) {
        if findBar.isHidden || findQuery.isEmpty {
            showFindBar()
            return
        }
        let matches = document.findMatches
        guard !matches.isEmpty else {
            NSSound.beep()
            return
        }
        let next: Int
        if let current = document.currentMatch {
            next = (current + (forward ? 1 : -1) + matches.count) % matches.count
        } else {
            let row = document.cursor.flatMap(document.unifiedRow(forDisplay:)) ?? 0
            next = DiffFinder.nearest(in: matches, from: row, forward: forward) ?? 0
        }
        document.showMatch(next)
        updateFindStatus()
    }

    /// 在后台查（10 万行也不卡输入），结果回来后高亮全部、当前项放在当前行之后最近的那个。
    func search(_ query: String, debounce: Bool) {
        findQuery = query
        findTask?.cancel()
        guard let layout = document.layout, !query.isEmpty else {
            findTruncated = false
            document.setFindMatches([], current: nil)
            updateFindStatus()
            return
        }
        let from = document.cursor.flatMap(document.unifiedRow(forDisplay:)) ?? topVisibleUnifiedRow() ?? 0
        findTask = Task { [weak self] in
            if debounce { try? await Task.sleep(for: .milliseconds(120)) }
            guard !Task.isCancelled else { return }
            let result = await Self.runSearch(query, in: layout)
            guard !Task.isCancelled, let self, self.document.layout?.id == layout.id, self.findQuery == query else { return }
            self.findTruncated = result.truncated
            let current = DiffFinder.nearest(in: result.matches, from: from, forward: true)
            self.document.setFindMatches(result.matches, current: nil)
            self.document.showMatch(current)
            self.updateFindStatus()
        }
    }

    @concurrent
    private static func runSearch(_ query: String, in layout: DiffLayout) async -> (matches: [DiffFindMatch], truncated: Bool) {
        DiffFinder.search(query, in: layout, isCancelled: { Task.isCancelled })
    }

    /// 等进行中的查找跑完（测试用）。
    func waitForSearch() async {
        await findTask?.value
    }

    private func updateFindStatus() {
        let matches = document.findMatches
        if findQuery.isEmpty {
            findBar.status = ""
        } else if matches.isEmpty {
            findBar.status = String(localized: "无匹配")
        } else {
            let total = findTruncated ? "\(matches.count)+" : "\(matches.count)"
            let current = document.currentMatch.map { "\($0 + 1)" } ?? "–"
            findBar.status = "\(current) / \(total)"
        }
    }

    /// 主菜单「查找」子菜单的项（`NSTextFinder.Action` 的 tag）从第一响应者沿响应链到这里。
    @objc override func performTextFinderAction(_ sender: Any?) {
        handleFind(tag: (sender as? NSValidatedUserInterfaceItem)?.tag ?? NSTextFinder.Action.showFindInterface.rawValue)
    }

    /// 老式的「查找面板」动作（`NSFindPanelAction`，tag 编号与上面相同）。
    @objc func performFindPanelAction(_ sender: Any?) {
        handleFind(tag: (sender as? NSValidatedUserInterfaceItem)?.tag ?? NSTextFinder.Action.showFindInterface.rawValue)
    }

    private func handleFind(tag: Int) {
        switch NSTextFinder.Action(rawValue: tag) {
        case .nextMatch: findNext(forward: true)
        case .previousMatch: findNext(forward: false)
        case .hideFindInterface: hideFindBar()
        case .setSearchString:
            // 「用所选内容查找」：取选中的第一行文字。
            if let layout = document.layout, let row = document.selection.first {
                let text = layout.displayText(at: row).trimmingCharacters(in: .whitespaces)
                findBar.field.stringValue = text
                showFindBar()
                search(text, debounce: false)
            }
        default: showFindBar()
        }
    }

    /// 焦点在本 diff 里（正文或查找框）。
    private var hasFocus: Bool {
        guard let responder = window?.firstResponder else { return false }
        if responder === document { return true }
        if let editor = responder as? NSText, editor.delegate === findBar.field { return true }
        return responder === findBar.field
    }

    private var isEditingFindField: Bool {
        guard let editor = window?.firstResponder as? NSText else { return false }
        return editor.delegate === findBar.field
    }

    /// ⌘F / ⌘G / ⇧⌘G 的兜底：主菜单先试（有「查找」项时它会经响应链回到 `performTextFinderAction`），
    /// 菜单不接、且焦点在本 diff 里时才自己处理。查找框正在编辑时 ⌘G / ⇧⌘G 直接处理：字段编辑器自己
    /// 实现了 `performTextFinderAction:` 却没有查找条，菜单项落到它身上就是空操作。
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        let key = event.charactersIgnoringModifiers?.lowercased() ?? ""
        guard hasFocus, flags == .command || flags == [.command, .shift], key == "f" || key == "g" else {
            return super.performKeyEquivalent(with: event)
        }
        if key == "g", isEditingFindField {
            findNext(forward: !flags.contains(.shift))
            return true
        }
        if NSApp.mainMenu?.performKeyEquivalent(with: event) == true { return true }
        if key == "f", flags == .command {
            showFindBar()
            return true
        }
        if key == "g" {
            findNext(forward: !flags.contains(.shift))
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

extension DiffContainerView: NSMenuItemValidation {
    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        if menuItem.action == #selector(performTextFinderAction(_:)) || menuItem.action == #selector(performFindPanelAction(_:)) {
            return document.layout != nil
        }
        return true
    }
}

/// diff 区支持的按行操作（右键菜单 + 操作栏）。`nil` 表示只读（历史、储藏）。
struct DiffLineActions {
    var canStage = false
    var canUnstage = false
    var canDiscard = false
    /// 对选中的行执行操作。
    var perform: (LineAction, Set<GitDiffLineID>) -> Void
}

/// SwiftUI 包装。
struct DiffTextView: NSViewRepresentable {
    let layout: DiffLayout
    /// 选择同步到这里（按行操作要用）；`nil` 时选择只用于复制。
    var selection: DiffSelection?
    var actions: DiffLineActions?
    var mode: DiffViewMode = .unified
    var syntaxHighlighting = true
    /// 工具栏放大镜按一次加一：变了就弹出查找条。
    var findRequest = 0
    /// 点折叠行的展开按钮。
    var onExpand: ((DiffExpandAction) -> Void)?
    /// 所在页被保活藏起来时隐藏原生视图（I 形光标矩形不漏到上层，见 `appKitScreenHidden`）。
    @Environment(\.appKitScreenHidden) private var screenHidden

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> DiffContainerView {
        let view = DiffContainerView(frame: .zero)
        context.coordinator.parent = self
        view.onSelectionChange = { [weak coordinator = context.coordinator, weak view] rows in
            guard let coordinator, let view else { return }
            coordinator.parent?.selection?.set(rows, layoutID: view.document.layout?.id)
        }
        view.document.menuProvider = { [weak coordinator = context.coordinator, weak view] _ in
            guard let coordinator, let view else { return nil }
            return coordinator.menu(for: view.document)
        }
        view.document.onExpand = { [weak coordinator = context.coordinator] action in
            coordinator?.parent?.onExpand?(action)
        }
        view.document.syntaxHighlighting = syntaxHighlighting
        view.setMode(mode)
        context.coordinator.findRequest = findRequest
        // 不在这里写 `selection`（视图更新期间改被观察的状态会再触发一轮更新）：
        // 版式换了之后旧选择的 layoutID 对不上，`DiffSelection.lineIDs(in:)` 自然返回空。
        view.setLayout(layout)
        return view
    }

    func updateNSView(_ view: DiffContainerView, context: Context) {
        context.coordinator.parent = self
        view.applyScreenHidden(screenHidden)
        view.document.syntaxHighlighting = syntaxHighlighting
        view.setMode(mode)
        if context.coordinator.findRequest != findRequest {
            context.coordinator.findRequest = findRequest
            DispatchQueue.main.async { [weak view] in view?.showFindBar() }
        }
        guard view.document.layout?.id != layout.id else {
            // 同一份版式换了语法状态表（后台读完全文升级上来）。
            view.document.adoptSyntax(from: layout)
            // 外部清空了选择（操作完成）：视图跟着清。
            if let selection, selection.rows.isEmpty, !view.document.selection.isEmpty {
                view.document.clearSelection()
            }
            return
        }
        view.setLayout(layout)
    }

    @MainActor
    final class Coordinator: NSObject {
        var parent: DiffTextView?
        var findRequest = 0

        func menu(for document: DiffDocumentView) -> NSMenu? {
            let menu = NSMenu()
            if let parent, let actions = parent.actions, let layout = document.layout {
                let lines = layout.lineIDs(forRows: document.selection)
                let count = lines.count
                let blocked = layout.lineStagingBlock != nil
                func add(_ title: String, _ action: LineAction) {
                    let item = NSMenuItem(title: title, action: #selector(runAction(_:)), keyEquivalent: "")
                    item.target = self
                    item.representedObject = MenuPayload(action: action, lines: lines)
                    item.isEnabled = count > 0 && !blocked
                    menu.addItem(item)
                }
                if actions.canStage { add(String(localized: "暂存选中的 \(count) 行"), .stage) }
                if actions.canUnstage { add(String(localized: "取消暂存选中的 \(count) 行"), .unstage) }
                if actions.canDiscard { add(String(localized: "丢弃选中的 \(count) 行…"), .discard) }
                if blocked, !menu.items.isEmpty {
                    let note = NSMenuItem(title: String(localized: "忽略空白时不能按行操作"), action: nil, keyEquivalent: "")
                    note.isEnabled = false
                    menu.addItem(note)
                }
                if !menu.items.isEmpty { menu.addItem(.separator()) }
            }
            let copy = NSMenuItem(title: String(localized: "复制"), action: #selector(DiffDocumentView.copy(_:)), keyEquivalent: "c")
            copy.target = document
            menu.addItem(copy)
            return menu
        }

        private final class MenuPayload: NSObject {
            let action: LineAction
            let lines: Set<GitDiffLineID>
            init(action: LineAction, lines: Set<GitDiffLineID>) {
                self.action = action
                self.lines = lines
            }
        }

        @objc private func runAction(_ sender: NSMenuItem) {
            guard let payload = sender.representedObject as? MenuPayload else { return }
            parent?.actions?.perform(payload.action, payload.lines)
        }
    }
}
