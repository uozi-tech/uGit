import AppKit
import SwiftUI
import UDesignKit

/// `NativeList` 的表格：整表一个跟踪区算悬停行（滚动期间不更新，停下补发），点击在抬起时送出，按键转给协调器。
final class NativeListTable: NSTableView {
    weak var owner: (any NativeListOwner)?
    var takesFocus = false
    /// 挂上窗口后把焦点拿过来（一次）。
    var requestsInitialFocus = false
    private(set) var hoveredRow = -1
    private(set) var dropRow = -1
    let scrollHover = ScrollHoverSuppression()
    private var trackingArea: NSTrackingArea?
    private var accentObserver: AccentChangeObserver?
    private var pressed: (row: Int, onCheckbox: Bool)?
    /// 跟踪区数量（结构测试用：整表只有一个）。
    var installedTrackingAreaCount: Int { trackingAreas.filter { $0.owner === self }.count }

    func cell(at row: Int) -> NativeListCell? {
        guard row >= 0, row < numberOfRows else { return nil }
        return view(atColumn: 0, row: row, makeIfNecessary: false) as? NativeListCell
    }

    // MARK: 尺寸

    /// 末行下留白算进表格高度（不用内边距：压在里面的行点不到，见 `GraphTable`）。
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(NSSize(width: newSize.width, height: max(newSize.height, owner?.contentHeight ?? 0)))
    }

    /// 列表宽度变了：行高随内容的列表要重新量。
    override func tile() {
        super.tile()
        owner?.widthChanged(to: frame.width)
    }

    /// 视口变高时按行高重新定高：滚动视图会把文档视图设成跟着视口等量加高，不重定就在末行下多出一截空白。
    override func resize(withOldSuperviewSize oldSize: NSSize) {
        super.resize(withOldSuperviewSize: oldSize)
        tile()
    }

    // MARK: 焦点

    override var acceptsFirstResponder: Bool { takesFocus }
    override var mouseDownCanMoveWindow: Bool { false }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        updateTrackingAreas()
        if accentObserver == nil {
            accentObserver = AccentChangeObserver { [weak self] in self?.owner?.accentChanged() }
        }
        scrollHover.onBegin = { [weak self] in self?.setHovered(-1) }
        scrollHover.onSettle = { [weak self] in self?.rehoverAtPointer() }
        scrollHover.attach(to: enclosingScrollView)
        if requestsInitialFocus {
            requestsInitialFocus = false
            DispatchQueue.main.async { [weak self, weak window] in
                // 页面保活时藏着的列表也会挂上窗口：焦点给了它，方向键就作用在看不见的列表上。
                guard let self, let window, self.window === window, !self.isHiddenOrHasHiddenAncestor, !(window.firstResponder is NSText) else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    // MARK: 悬停

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        // 弹层窗口不是 key 时也要有悬停，所以按 App 是否在前台算。
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseEntered(with event: NSEvent) { hover(event) }
    override func mouseMoved(with event: NSEvent) { hover(event) }
    override func mouseExited(with event: NSEvent) { setHovered(-1, pointerMoved: true) }

    private func hover(_ event: NSEvent) {
        guard !scrollHover.isScrolling else { return }
        let point = convert(event.locationInWindow, from: nil)
        setHovered(visibleRect.contains(point) ? row(at: point) : -1, pointerMoved: true)
    }

    /// 换了数据、滚动停下后按指针位置重新算悬停行。指针没动，所以不算用户指过来（不改 ⌘K 的高亮）。
    func rehoverAtPointer() {
        guard let window, window.isVisible, !scrollHover.isScrolling else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHovered(visibleRect.contains(point) ? row(at: point) : -1)
    }

    func setHovered(_ row: Int, pointerMoved: Bool = false) {
        let row = owner?.isElement(row) == true ? row : -1
        if pointerMoved { owner?.pointerMoved(to: row) }
        guard row != hoveredRow else { return }
        let old = hoveredRow
        hoveredRow = row
        cell(at: old)?.isHovered = false
        cell(at: row)?.isHovered = true
        owner?.hoverChanged(from: old, to: row)
    }

    /// 换数据前：旧行号作废，不通知。
    func clearHover() {
        cell(at: hoveredRow)?.isHovered = false
        hoveredRow = -1
        pressed = nil
    }

    // MARK: 点击

    override func mouseDown(with event: NSEvent) {
        if takesFocus { window?.makeFirstResponder(self) }
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        guard owner?.isElement(row) == true else { return pressed = nil }
        pressed = (row, isOnCheckbox(point, row: row))
    }

    override func mouseDragged(with event: NSEvent) {}

    override func mouseUp(with event: NSEvent) {
        defer { pressed = nil }
        guard let pressed else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard visibleRect.contains(point), row(at: point) == pressed.row else { return }
        if pressed.onCheckbox {
            if isOnCheckbox(point, row: pressed.row) { owner?.toggleCheckbox(pressed.row) }
        } else if event.clickCount == 2, event.modifierFlags.isDisjoint(with: [.command, .shift]) {
            // 按着 ⌘ / ⇧ 连点是在增减选择，不当双击。
            owner?.doubleClick(pressed.row)
        } else {
            owner?.click(pressed.row, modifiers: event.modifierFlags)
        }
    }

    private func isOnCheckbox(_ point: NSPoint, row: Int) -> Bool {
        guard let cell = cell(at: row), let rect = cell.checkboxRect else { return false }
        return rect.insetBy(dx: -2, dy: -2).contains(cell.convert(point, from: self))
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        owner?.menu(for: row(at: convert(event.locationInWindow, from: nil)))
    }

    // MARK: 键盘

    override func keyDown(with event: NSEvent) {
        if let key = Self.key(for: event), owner?.handle(key) == true { return }
        super.keyDown(with: event)
    }

    static func key(for event: NSEvent) -> NativeListKey? {
        let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
        if modifiers == .command, event.charactersIgnoringModifiers == "a" { return .selectAll }
        guard modifiers.subtracting(.shift).isEmpty else { return nil }
        switch event.keyCode {
        case 126: return .up(extend: modifiers == .shift)
        case 125: return .down(extend: modifiers == .shift)
        case 123: return .left
        case 124: return .right
        case 36, 76: return .enter
        case 49: return .space
        case 53: return .escape
        default: return nil
        }
    }

    override func selectAll(_ sender: Any?) {
        _ = owner?.handle(.selectAll)
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        item.action == #selector(selectAll(_:)) ? takesFocus : super.validateUserInterfaceItem(item)
    }

    // MARK: 拖放（从别处拖到行上）

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation { draggingUpdated(sender) }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let row = row(at: convert(sender.draggingLocation, from: nil))
        setDropRow(owner?.acceptsDrop(row) == true ? row : -1)
        return dropRow >= 0 ? .copy : []
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) { setDropRow(-1) }
    override func draggingEnded(_ sender: any NSDraggingInfo) { setDropRow(-1) }
    override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool { dropRow >= 0 }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        let row = dropRow
        setDropRow(-1)
        return row >= 0 && owner?.performDrop(row) == true
    }

    private func setDropRow(_ row: Int) {
        guard row != dropRow else { return }
        cell(at: dropRow)?.isDropTarget = false
        dropRow = row
        cell(at: row)?.isDropTarget = true
    }
}

/// 行视图什么都不画：底色在单元格里按 `NativeRow` 画。走 `updateLayer`，不为它分配一整行的画布。
final class NativeListRowView: NSTableRowView {
    override var wantsUpdateLayer: Bool { true }
    override func updateLayer() {}
    override func drawSelection(in dirtyRect: NSRect) {}
    override func drawBackground(in dirtyRect: NSRect) {}
    override var isEmphasized: Bool { get { false } set {} }
    /// 系统按这个值算吸顶标题背后那块模糊有多高，**必须如实返回**：写死 false 的话，标题脱离吸顶后系统仍当它浮着，
    /// 往回滚时模糊从顶上一直铺到那个标题，盖住整组的行（1.4.3–1.5.0）。系统在标题下加的分隔线由标题的底色盖住。
    override var isFloating: Bool {
        didSet {
            guard oldValue != isFloating else { return }
            // 分隔线画在标题底边之外，底色要越界才盖得住。
            clipsToBounds = !isFloating
            headerCell?.placeFill()
        }
    }

    private var headerCell: NativeListHeaderCell? { subviews.lazy.compactMap { $0 as? NativeListHeaderCell }.first }
}

/// 一行。整行是一个无障碍按钮：按下 = 点一下，其余操作是命名动作。
final class NativeListCell: NSView, NSViewToolTipOwner {
    weak var owner: (any NativeListOwner)?
    private(set) var content: NativeRow?
    private(set) var row = -1
    private var metrics = NativeListMetrics()
    private var placed: [NativeRowPainter.Placed] = []
    private var placedWidth: CGFloat = -1
    private var toolTipTag: NSView.ToolTipTag?
    private weak var accessory: NSView?
    var isHovered = false { didSet { if oldValue != isHovered { needsDisplay = true } } }
    var isDropTarget = false { didSet { if oldValue != isDropTarget { needsDisplay = true } } }
    /// 画过几次（测试用）。
    private(set) var drawCount = 0

    init(_ identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }

    /// 画布用 8 位：行里都是 sRGB 的平色和文字，宽色域屏默认的 16 位浮点画布要多花一倍的填充与混合。
    override func makeBackingLayer() -> CALayer {
        let layer = super.makeBackingLayer()
        layer.contentsFormat = .RGBA8Uint
        return layer
    }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
        isDropTarget = false
        setAccessory(nil, width: 0)
    }

    /// 返回内容是不是变了。
    @discardableResult
    func configure(_ content: NativeRow, row: Int, metrics: NativeListMetrics) -> Bool {
        self.row = row
        self.metrics = metrics
        guard content != self.content else { return false }
        if content.usesLinkCursor != (self.content?.usesLinkCursor ?? false) { window?.invalidateCursorRects(for: self) }
        self.content = content
        placedWidth = -1
        needsDisplay = true
        return true
    }

    private var contentRect: NSRect { bounds.insetBy(dx: metrics.inset, dy: 0) }

    private func layoutItems() -> [NativeRowPainter.Placed] {
        guard let content else { return [] }
        if placedWidth != bounds.width {
            placed = NativeRowPainter.layout(content, in: contentRect)
            placedWidth = bounds.width
        }
        return placed
    }

    var checkboxRect: NSRect? {
        layoutItems().first { if case .checkbox(_, _, isEnabled: true) = $0.item { true } else { false } }?.rect
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let toolTipTag { removeToolTip(toolTipTag) }
        toolTipTag = addToolTip(bounds, owner: self, userData: nil)
        placeAccessory()
        needsDisplay = true
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        guard let content else { return "" }
        if let help = content.checkboxToolTip, checkboxRect?.insetBy(dx: -2, dy: -2).contains(point) == true { return help }
        for entry in layoutItems() where entry.rect.contains(point) {
            switch entry.item {
            case .chip(let chip): if let help = chip.toolTip { return help }
            case .avatars(let avatars): if let help = avatars.toolTip { return help }
            default: break
            }
        }
        return content.toolTip
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        drawCount += 1
        NativeRowPainter.withOpacity(content.opacity) { draw(content) }
    }

    private func draw(_ content: NativeRow) {
        let radius = metrics.cornerRadius
        if content.isSelected {
            AccentNSPalette.resolve().rowSelected.setFill()
            NSBezierPath(roundedRect: contentRect, xRadius: radius, yRadius: radius).fill()
        } else if isHovered, content.highlightsOnHover {
            NativeRowInk.hover.setFill()
            NSBezierPath(roundedRect: contentRect, xRadius: radius, yRadius: radius).fill()
        }
        NativeRowPainter.draw(layoutItems())
        if isDropTarget {
            NSColor(UD.accentLine).setStroke()
            let path = NSBezierPath(roundedRect: contentRect.insetBy(dx: 0.75, dy: 0.75), xRadius: radius, yRadius: radius)
            path.lineWidth = 1.5
            path.stroke()
        }
    }

    override func resetCursorRects() {
        super.resetCursorRects()
        if content?.usesLinkCursor == true, let rect = CursorRects.clipped(contentRect, to: visibleRect) { addCursorRect(rect, cursor: .pointingHand) }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: 行尾控件

    func setAccessory(_ view: NSView?, width: CGFloat) {
        if let accessory, accessory !== view, accessory.superview === self { accessory.removeFromSuperview() }
        accessory = view
        guard let view else { return }
        if view.superview !== self { addSubview(view) }
        placeAccessory()
    }

    private func placeAccessory() {
        guard let accessory, accessory.superview === self else { return }
        accessory.setFrameOrigin(NSPoint(x: contentRect.maxX - (content?.trailing ?? 0) - accessory.frame.width, y: 0))
    }

    // MARK: 无障碍

    override func isAccessibilityElement() -> Bool { content != nil }
    override func accessibilityRole() -> NSAccessibility.Role? { content?.accessibility.isButton == false ? .staticText : .button }
    override func accessibilityLabel() -> String? { content?.accessibility.label }
    override func accessibilityValue() -> Any? {
        // 静态文字的内容在 value 里（VoiceOver 读它）。
        content?.accessibility.isButton == false ? content?.accessibility.label : content?.accessibility.value
    }
    override func accessibilityHelp() -> String? { content?.accessibility.hint }
    override func accessibilityIdentifier() -> String { content?.accessibility.identifier ?? "" }
    override func isAccessibilitySelected() -> Bool { content?.accessibility.isSelected ?? false }

    override func accessibilityPerformPress() -> Bool {
        guard let owner, owner.isElement(row) else { return false }
        owner.click(row, modifiers: [])
        return true
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        owner?.accessibilityActions(for: row).map { action in
            NSAccessibilityCustomAction(name: action.title) {
                action.run()
                return true
            }
        }
    }

    override func accessibilityPerformShowMenu() -> Bool {
        guard let menu = owner?.menu(for: row) else { return false }
        menu.popUp(positioning: nil, at: NSPoint(x: bounds.midX, y: bounds.midY), in: self)
        return true
    }
}

/// 组标题的容器：内容是一个现建的视图（量少，几个分组而已）；吸顶的在内容下面铺一层不透明的底，盖住滚过去的行。
final class NativeListHeaderCell: NSView {
    /// 系统画在吸顶标题下面的那条分隔线的粗细。
    private static let systemSeparator: CGFloat = 1

    private var content: NSView?
    private var rowSpacing: CGFloat = 0
    private let fill = NativeListHeaderFill()

    init(_ identifier: NSUserInterfaceItemIdentifier) {
        super.init(frame: .zero)
        self.identifier = identifier
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override func viewDidMoveToSuperview() {
        super.viewDidMoveToSuperview()
        placeFill()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        placeFill()
    }

    /// 底铺满整行宽（行的底色、模糊不从两边漏出来）；浮着时往下多盖一条分隔线，标题自己有没有线由内容决定。
    func placeFill() {
        var rect = bounds
        if (superview as? NSTableRowView)?.isFloating == true {
            // 分隔线在行间距下面。
            let overhang = rowSpacing + Self.systemSeparator
            rect.origin.y -= overhang
            rect.size.height += overhang
        }
        fill.frame = rect
    }

    func show(_ view: NSView?, metrics: NativeListMetrics, pinnedFill: NSColor?) {
        rowSpacing = metrics.rowSpacing
        placeFill()
        fill.color = pinnedFill
        fill.isHidden = pinnedFill == nil
        if fill.superview == nil { addSubview(fill) }
        content?.removeFromSuperview()
        content = view
        guard let view else { return }
        view.translatesAutoresizingMaskIntoConstraints = false
        addSubview(view)
        NSLayoutConstraint.activate([
            view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: metrics.inset), view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -metrics.inset),
            view.topAnchor.constraint(equalTo: topAnchor), view.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
}

private final class NativeListHeaderFill: NSView {
    var color: NSColor? { didSet { if oldValue != color { needsDisplay = true } } }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() { layer?.backgroundColor = color?.cgColor }

    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}
