import AppKit
import SwiftUI
import UDesignKit

/// 行数会变多的列表：`NSTableView` 只建可见行、行视图复用，每行按 `NativeRow` 自绘。更改页文件树、提交文件列表、分支列表等共用。
///
/// 为什么不用 `LazyVStack`：每滚进来一行都要新建一棵 SwiftUI 子树（按钮、悬停、菜单、无障碍动作），主线程每行 2–4 ms；
/// 选中变一下，所有可见行的 body 连同几千个行 id 都要重新比对（数字见 `UICostSurveyTests`）。
///
/// 分工：
/// - 谁在列表里由 `sections` 给（在 SwiftUI 的 body 里读模型）。同一份数组（同一块存储）比较是 O(1)，没变就不动表格。
/// - 每行长什么样由 `row` 现算，只为可见行算。它读到的 `@Observable` 属性由列表自己观察，变了只重算可见行、只重画变了的行：
///   选中、勾选、清理标记变化时 SwiftUI 那边的 body 不用重跑，所以**不要在 body 里读选中状态**。
/// - 选中归模型管（表格自己的选中不用），点击、按键经回调送出去。点击在鼠标抬起时生效，同 SwiftUI 按钮。
struct NativeList<Element: Identifiable & Equatable>: NSViewRepresentable where Element.ID: Hashable & Sendable {
    var sections: [NativeListSection<Element>]
    var metrics = NativeListMetrics()
    /// 行高随内容变时给（参数：行、列表宽度）；不给就用 `metrics.rowHeight`。
    var elementHeight: ((Element, CGFloat) -> CGFloat)?
    /// 一行的内容。第二个参数：指针是不是在这一行上。
    var row: (Element, Bool) -> NativeRow
    var onClick: (Element, NSEvent.ModifierFlags) -> Void
    var onDoubleClick: ((Element) -> Void)?
    var onCheckbox: ((Element) -> Void)?
    /// 右键菜单，打开时才建。
    var menu: ((Element) -> NSMenu?)?
    /// VoiceOver 的命名动作，读到这一行时才建。
    var accessibilityActions: ((Element) -> [NativeListAction])?
    /// 悬停的那一行行尾叠几个控件（图标钮、「…」下拉）。闭包参数：下拉展开时报 true，
    /// 展开期间指针移走也不拆。行内容要自己给它留出 `width`。
    var accessory: ((Element, @escaping (Bool) -> Void) -> NativeListAccessory?)?
    /// 指针移到一行上（⌘K 这类「指到就高亮」的列表用），移出去是 nil；内容在不动的指针底下滚过不算。
    var onHover: ((Element?) -> Void)?
    /// 键盘。返回 false 交还给表格 / 响应链。给了它列表才接受焦点。
    var onKey: ((NativeListKey) -> Bool)?
    /// 出现时把焦点交给列表（用户正在文本框里打字时不抢）。
    var focusesOnAppear = false
    /// 变化时滚到这一行（刚好露出来，不带动画）。只有键盘移动选中才给。
    var scrollTarget: NativeListScrollTarget<Element.ID>?
    /// 从别处拖到行上的东西。
    var drop: NativeListDrop<Element>?
    var accessibilityLabel: String?
    var accessibilityIdentifier: String?

    @Environment(\.appKitScreenHidden) private var screenHidden

    func makeCoordinator() -> NativeListCoordinator<Element> { NativeListCoordinator(self) }

    func makeNSView(context: Context) -> NSScrollView { makeScrollView(context.coordinator) }

    fileprivate func makeScrollView(_ coordinator: NativeListCoordinator<Element>) -> NSScrollView {
        let table = NativeListTable()
        table.headerView = nil
        table.backgroundColor = .clear
        table.intercellSpacing = NSSize(width: 0, height: metrics.rowSpacing)
        table.style = .plain
        table.selectionHighlightStyle = .none
        table.focusRingType = .none
        table.usesAutomaticRowHeights = false
        table.allowsTypeSelect = false
        table.rowHeight = metrics.rowHeight
        table.floatsGroupRows = metrics.pinsHeaders
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = coordinator
        table.delegate = coordinator
        table.owner = coordinator
        table.takesFocus = onKey != nil
        if let drop { table.registerForDraggedTypes(drop.types) }
        table.setAccessibilityLabel(accessibilityLabel)
        table.setAccessibilityIdentifier(accessibilityIdentifier)

        let scrollView = OverlayScrollView()
        scrollView.documentView = table
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = metrics.showsScroller
        scrollView.autohidesScrollers = true
        scrollView.pinContentInsets(NSEdgeInsets())
        coordinator.table = table
        coordinator.apply(self)
        if focusesOnAppear { table.requestsInitialFocus = true }
        return scrollView
    }

    /// 给多大就多大，不用去量表格。
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        scrollView.applyScreenHidden(screenHidden)
        context.coordinator.apply(self)
    }
}

/// `NativeList` 放在 AppKit 界面里：同一套参数，内容变了再 `show` 一次。
final class NativeListView<Element: Identifiable & Equatable>: NSView where Element.ID: Hashable & Sendable {
    private var coordinator: NativeListCoordinator<Element>?

    func show(_ list: NativeList<Element>) {
        if let coordinator { return coordinator.apply(list) }
        let coordinator = NativeListCoordinator(list)
        self.coordinator = coordinator
        pin(list.makeScrollView(coordinator))
    }
}

struct NativeListSection<Element: Identifiable & Equatable> {
    /// 组标题：量少，要显示时现建一个视图，`token` 变了才换新的（内容要跟着别的状态变，就在视图里自己观察模型）。
    /// `view` 为 nil 时只是一段留白。
    struct Header {
        /// nil：按内容量（折行的说明文字这类，量少才用），`view` 要给 `BlockView`。
        var height: CGFloat?
        var view: (() -> NSView)?
        /// 内容变了时跟着变：可见的组标题换成新的（没给 `height` 的还要重新量高）。标题里自己观察模型的不用给。
        var token: AnyHashable?
        /// 给了就在滚过去时吸顶（列表要开 `NativeListMetrics.pinsHeaders`）：标题底下铺的不透明色，同列表所在的面。
        var pinnedFill: NSColor?
    }

    var header: Header?
    var rows: ArraySlice<Element>
    /// 这一组的行高和别组不同时给（`NativeListMetrics.rowHeight` 是默认）。
    var rowHeight: CGFloat?

    init(header: Header? = nil, rows: ArraySlice<Element>, rowHeight: CGFloat? = nil) {
        self.header = header
        self.rows = rows
        self.rowHeight = rowHeight
    }

    init(header: Header? = nil, rows: [Element], rowHeight: CGFloat? = nil) {
        self.init(header: header, rows: rows[...], rowHeight: rowHeight)
    }
}

struct NativeListMetrics: Equatable {
    var rowHeight: CGFloat = 26
    var rowSpacing: CGFloat = 1
    /// 行底离列表左右两边的距离。
    var inset: CGFloat = UD.Space.xs
    var bottomPadding: CGFloat = UD.Space.sm
    var cornerRadius: CGFloat = UD.Radius.sm
    /// 组标题吸顶（给了 `pinnedFill` 的）。
    var pinsHeaders = false
    /// 列表默认不显示滚动条（全应用的约定，同 `LazyScrollView`）；限高内滚的小列表才要。
    var showsScroller = false

    /// 全部内容的高度（弹层按它定高）。
    func height<Element>(of sections: [NativeListSection<Element>]) -> CGFloat {
        sections.reduce(bottomPadding) { total, section in
            total + (section.header.map { ($0.height ?? rowHeight) + rowSpacing } ?? 0) + CGFloat(section.rows.count) * ((section.rowHeight ?? rowHeight) + rowSpacing)
        }
    }
}

struct NativeListScrollTarget<ID: Hashable>: Equatable {
    var id: ID
    /// 同一行再请求一次也算新的。
    var serial: Int
}

struct NativeListAccessory {
    var width: CGFloat
    var view: NSView
}

struct NativeListAction {
    var title: String
    var run: () -> Void
}

struct NativeListDrop<Element> {
    var types: [NSPasteboard.PasteboardType]
    var accepts: (Element) -> Bool
    var perform: (Element) -> Bool
}

enum NativeListKey: Equatable {
    case up(extend: Bool), down(extend: Bool)
    case left, right, enter, space, escape, selectAll
}

// MARK: - 数据源与刷新

/// 表格回调协调器的那一半（`NSTableView` 子类不能是泛型，经这个协议说话）。
protocol NativeListOwner: AnyObject {
    var contentHeight: CGFloat { get }
    var bottomPadding: CGFloat { get }
    func widthChanged(to width: CGFloat)
    func isElement(_ row: Int) -> Bool
    func click(_ row: Int, modifiers: NSEvent.ModifierFlags)
    func doubleClick(_ row: Int)
    func toggleCheckbox(_ row: Int)
    func menu(for row: Int) -> NSMenu?
    func accessibilityActions(for row: Int) -> [NativeListAction]
    func hoverChanged(from old: Int, to new: Int)
    /// 用户真的把指针移到了这一行（-1：移出去了）。
    func pointerMoved(to row: Int)
    func handle(_ key: NativeListKey) -> Bool
    func acceptsDrop(_ row: Int) -> Bool
    func performDrop(_ row: Int) -> Bool
    func accentChanged()
}

final class NativeListCoordinator<Element: Identifiable & Equatable>: NSObject, NSTableViewDataSource, NSTableViewDelegate, NativeListOwner
    where Element.ID: Hashable & Sendable {
    private enum Slot {
        case header(Int)
        case element(section: Int, index: Int)
    }

    weak var table: NativeListTable?
    private var view: NativeList<Element>
    private var sections: [NativeListSection<Element>] = []
    /// 每组第一行（含组标题）的行号。
    private var starts: [Int] = []
    private var rowCount = 0
    private(set) var contentHeight: CGFloat = 0
    private var lastScrollTarget: NativeListScrollTarget<Element.ID>?
    private var pointedID: Element.ID?
    private var refreshScheduled = false
    /// 高度不固定时：每行多高（按 `heightWidth` 这个宽度量的），行没变就沿用。
    private var elementHeights: [Element.ID: (element: Element, height: CGFloat)] = [:]
    private var headerHeights: [Int: CGFloat] = [:]
    private var heightWidth: CGFloat = 0
    /// 行尾控件挂在哪一行上（悬停的行；下拉展开时钉住）。
    private var accessoryHost: NSView?
    private var accessoryID: Element.ID?
    private var accessoryPinned = false

    /// 测试用：整表重载、行内容重算、行重画（内容变了）的次数。
    private(set) var reloadCount = 0
    private(set) var rowBuildCount = 0
    private(set) var rowChangeCount = 0

    init(_ view: NativeList<Element>) { self.view = view }

    var bottomPadding: CGFloat { view.metrics.bottomPadding }

    func apply(_ view: NativeList<Element>) {
        self.view = view
        guard let table else { return }
        if structureChanged(to: view.sections) {
            let old = sections
            let keepsSlots = keepsSlots(of: view.sections)
            sections = view.sections
            starts = []
            rowCount = 0
            for section in sections {
                starts.append(rowCount)
                rowCount += section.rows.count + (section.header == nil ? 0 : 1)
            }
            headerHeights = [:]
            if hasVariableHeights { heightWidth = table.frame.width }
            updateContentHeight()
            table.clearHover()
            if keepsSlots {
                // 行的位置和高度都没变，只是内容换了、条数变了（过滤、追加一页）：可见行就地换内容，没变的行不用重画。
                table.noteNumberOfRowsChanged()
                table.tile()
                refreshVisibleRows()
                refreshHeaders(changedFrom: old)
            } else {
                table.reloadData()
                reloadCount += 1
            }
            table.rehoverAtPointer()
        } else {
            let old = sections
            sections = view.sections
            refreshVisibleRows()
            refreshHeaders(changedFrom: old)
        }
        if let target = view.scrollTarget, target != lastScrollTarget {
            lastScrollTarget = target
            if let row = rowIndex(of: target.id) { table.scrollRowToVisible(row) }
        }
    }

    /// 换成 `new` 以后，前面每个行号还是同一种行（组标题 / 内容）、同样高：组数一样、只有最后一组的条数变了。
    private func keepsSlots(of new: [NativeListSection<Element>]) -> Bool {
        guard view.elementHeight == nil, !sections.isEmpty, new.count == sections.count else { return false }
        return zip(sections, new).allSatisfy { $0.header?.height == $1.header?.height && ($0.header == nil || $0.header?.height != nil) && $0.rowHeight == $1.rowHeight }
            && zip(sections, new).dropLast().allSatisfy { $0.rows.count == $1.rows.count }
    }

    private func structureChanged(to new: [NativeListSection<Element>]) -> Bool {
        guard new.count == sections.count else { return true }
        return zip(sections, new).contains { $0.header?.height != $1.header?.height || ($1.header?.height == nil && $0.header?.token != $1.header?.token) || $0.rowHeight != $1.rowHeight || $0.rows != $1.rows }
    }

    // MARK: 行高

    private var hasVariableHeights: Bool { view.elementHeight != nil || sections.contains { $0.header.map { $0.height == nil } ?? false } }
    /// 比这还窄是还没排版好，先按默认行高。
    private static var minimumMeasuredWidth: CGFloat { 40 }

    private func updateContentHeight() {
        guard hasVariableHeights else { return contentHeight = view.metrics.height(of: sections) }
        contentHeight = (0..<rowCount).reduce(view.metrics.bottomPadding) { $0 + height(ofRow: $1) + view.metrics.rowSpacing }
    }

    func widthChanged(to width: CGFloat) {
        guard hasVariableHeights, width != heightWidth, let table else { return }
        heightWidth = width
        elementHeights = [:]
        headerHeights = [:]
        updateContentHeight()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<rowCount))
        }
    }

    private func height(ofRow row: Int) -> CGFloat {
        switch slot(row) {
        case .header(let section)?:
            guard let header = sections[section].header else { return view.metrics.rowHeight }
            if let height = header.height { return height }
            if let height = headerHeights[section] { return height }
            guard heightWidth > Self.minimumMeasuredWidth, let content = header.view else { return view.metrics.rowHeight }
            let width = heightWidth - view.metrics.inset * 2
            let height = ceil((content() as? BlockView)?.height(for: width) ?? view.metrics.rowHeight)
            headerHeights[section] = height
            return height
        case .element(let section, let index)?:
            let rows = sections[section].rows
            guard let measure = view.elementHeight, heightWidth > Self.minimumMeasuredWidth else { return sections[section].rowHeight ?? view.metrics.rowHeight }
            let element = rows[rows.startIndex + index]
            if let known = elementHeights[element.id], known.element == element { return known.height }
            let height = measure(element, heightWidth)
            elementHeights[element.id] = (element, height)
            return height
        case nil: return view.metrics.rowHeight
        }
    }

    private func slot(_ row: Int) -> Slot? {
        guard row >= 0, row < rowCount else { return nil }
        // 二分找最后一个起点不大于 row 的组（空组与下一组起点相同，取后面的）。
        var low = 0, high = starts.count
        while low < high {
            let middle = (low + high) / 2
            if starts[middle] <= row { low = middle + 1 } else { high = middle }
        }
        let section = low - 1
        let hasHeader = sections[section].header != nil
        let offset = row - starts[section] - (hasHeader ? 1 : 0)
        return offset < 0 ? .header(section) : .element(section: section, index: offset)
    }

    func element(_ row: Int) -> Element? {
        guard case .element(let section, let index)? = slot(row) else { return nil }
        let rows = sections[section].rows
        return rows[rows.startIndex + index]
    }

    func rowIndex(of id: Element.ID) -> Int? {
        for (index, section) in sections.enumerated() {
            if let position = section.rows.firstIndex(where: { $0.id == id }) {
                return starts[index] + (section.header == nil ? 0 : 1) + position - section.rows.startIndex
            }
        }
        return nil
    }

    // MARK: 行内容

    /// 算一行的内容，并观察它读到的属性：变了就安排刷新可见行。
    private func build(_ element: Element, hovered: Bool) -> NativeRow {
        rowBuildCount += 1
        return withObservationTracking {
            view.row(element, hovered)
        } onChange: { [weak self] in
            // onChange 在写入之前触发：下一轮再读。
            DispatchQueue.main.async { self?.scheduledRefresh() }
        }
    }

    private func scheduledRefresh() {
        guard !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async { [weak self] in
            self?.refreshScheduled = false
            self?.refreshVisibleRows()
        }
    }

    func refreshVisibleRows() {
        guard let table else { return }
        table.enumerateAvailableRowViews { _, row in
            guard row < self.rowCount else { return }
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? NativeListCell { self.configure(cell, row: row) }
        }
    }

    private func configure(_ cell: NativeListCell, row: Int) {
        guard let element = element(row) else { return }
        let content = build(element, hovered: table?.hoveredRow == row || (accessoryPinned && accessoryID == element.id))
        if cell.configure(content, row: row, metrics: view.metrics) { rowChangeCount += 1 }
        syncAccessory(cell, element: element)
    }

    private func refreshHeaders(changedFrom old: [NativeListSection<Element>]) {
        guard let table else { return }
        for section in sections.indices where section < old.count && sections[section].header?.token != old[section].header?.token {
            if let cell = table.view(atColumn: 0, row: starts[section], makeIfNecessary: false) as? NativeListHeaderCell {
                configure(cell, row: starts[section])
            }
        }
    }

    private func configure(_ header: NativeListHeaderCell, row: Int) {
        guard case .header(let section)? = slot(row) else { return }
        let content = sections[section].header
        header.show(content?.view?(), metrics: view.metrics, pinnedFill: content?.pinnedFill)
    }

    func numberOfRows(in tableView: NSTableView) -> Int { rowCount }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat { height(ofRow: row) }

    func tableView(_ tableView: NSTableView, isGroupRow row: Int) -> Bool {
        guard view.metrics.pinsHeaders, case .header(let section)? = slot(row) else { return false }
        return sections[section].header?.pinnedFill != nil
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if case .header? = slot(row) {
            let identifier = NSUserInterfaceItemIdentifier("NativeListHeader")
            let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NativeListHeaderCell ?? NativeListHeaderCell(identifier)
            configure(cell, row: row)
            return cell
        }
        let identifier = NSUserInterfaceItemIdentifier("NativeListCell")
        let cell = tableView.makeView(withIdentifier: identifier, owner: nil) as? NativeListCell ?? NativeListCell(identifier)
        cell.owner = self
        configure(cell, row: row)
        return cell
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let identifier = NSUserInterfaceItemIdentifier("NativeListRow")
        if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? NativeListRowView { return reused }
        let view = NativeListRowView()
        view.identifier = identifier
        return view
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    // MARK: 行尾控件

    private func syncAccessory(_ cell: NativeListCell, element: Element) {
        guard accessoryID == element.id, let accessoryHost else {
            cell.setAccessory(nil, width: 0)
            return
        }
        cell.setAccessory(accessoryHost, width: accessoryHost.frame.width)
    }

    private func showAccessory(for element: Element?) {
        guard !accessoryPinned else { return }
        let id = element?.id
        guard id != accessoryID else { return }
        accessoryHost?.removeFromSuperview()
        accessoryHost = nil
        accessoryID = nil
        guard let element, let provider = view.accessory else { return }
        let accessory = provider(element) { [weak self] open in self?.accessoryOpenChanged(open, id: element.id) }
        guard let accessory else { return }
        accessory.view.frame = NSRect(x: 0, y: 0, width: accessory.width, height: view.metrics.rowHeight)
        accessoryHost = accessory.view
        accessoryID = id
    }

    private func accessoryOpenChanged(_ open: Bool, id: Element.ID) {
        guard accessoryID == id, accessoryPinned != open else { return }
        accessoryPinned = open
        guard !open else { return }
        // 收起后：指针已经在别的行上就换过去。
        showAccessory(for: table.flatMap { element($0.hoveredRow) })
        refreshVisibleRows()
    }

    // MARK: 表格回调

    func isElement(_ row: Int) -> Bool { element(row) != nil }

    func click(_ row: Int, modifiers: NSEvent.ModifierFlags) {
        if let element = element(row) { view.onClick(element, modifiers) }
    }

    func doubleClick(_ row: Int) {
        if let element = element(row) { view.onDoubleClick?(element) }
    }

    func toggleCheckbox(_ row: Int) {
        if let element = element(row) { view.onCheckbox?(element) }
    }

    func menu(for row: Int) -> NSMenu? { element(row).flatMap { view.menu?($0) } }

    func accessibilityActions(for row: Int) -> [NativeListAction] { element(row).flatMap { view.accessibilityActions?($0) } ?? [] }

    func hoverChanged(from old: Int, to new: Int) {
        showAccessory(for: element(new))
        for row in [old, new] where row >= 0 && row < rowCount {
            if let cell = table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? NativeListCell { configure(cell, row: row) }
        }
    }

    func pointerMoved(to row: Int) {
        let id = element(row)?.id
        guard id != pointedID else { return }
        pointedID = id
        view.onHover?(element(row))
    }

    func handle(_ key: NativeListKey) -> Bool { view.onKey?(key) ?? false }

    func acceptsDrop(_ row: Int) -> Bool { element(row).map { view.drop?.accepts($0) ?? false } ?? false }

    func performDrop(_ row: Int) -> Bool { element(row).map { view.drop?.perform($0) ?? false } ?? false }

    func accentChanged() {
        table?.enumerateAvailableRowViews { _, row in
            self.table?.view(atColumn: 0, row: row, makeIfNecessary: false)?.needsDisplay = true
        }
        refreshVisibleRows()
    }
}
