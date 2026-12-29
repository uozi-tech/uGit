import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 提交列表：`NSTableView`（视图复用 + 只建可见行），每行一个自绘视图。
///
/// 选择 SwiftUI `List` 之外的方案是为了 4 万条提交时滚动稳定：行视图在复用时一次性
/// 生成好要画的文本（`CommitRowContent`），`draw(_:)` 只画不算；悬停由表格一个
/// 跟踪区按落点算行，不给每行挂跟踪区。滚到距末尾 `prefetchDistance` 行时请求下一页。
///
/// 提交数组装在 `CommitList`（引用类型）里传进来：头像 / CI 到达、悬停浮层这类与行无关的更新只比一个
/// 指针；行变没变按 generation + 数量 + 末尾 sha 判断，选中按 sha → 行号索引同步（U5）。
struct CommitTableView: NSViewRepresentable {
    let list: CommitList
    let selectedSHA: String?
    let onSelect: (String) -> Void
    let onNeedMore: () -> Void
    /// M3：头像与 CI 状态（`HostedCommitTable` 提供）。nil 时按 M1 的样子画。
    var decorations: CommitRowDecorations?
    /// 装饰数据的版本（头像 / CI 到达时变化），变化时只重画可见行。
    var decorationsVersion = 0
    /// M6：历史页的操作（多选、右键菜单、双击、拖拽）。nil 时是 M1 的只读单选表格。
    var actions: CommitTableActions?
    /// 多选时的全部选中（列表顺序）；nil 时只看 `selectedSHA`。
    var selectedSHAs: [String]?
    /// 还没推送的提交：行尾画「未推送」标识（同 GitHub Desktop）。
    var unpushedSHAs: Set<String> = []

    /// 所在页被保活藏起来时隐藏原生视图（跟踪区、光标矩形一起作废，见 `appKitScreenHidden`）。
    @Environment(\.appKitScreenHidden) private var screenHidden

    static let rowHeight: CGFloat = 46
    static let prefetchDistance = 60

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = Self.makeScrollView(coordinator: context.coordinator)
        context.coordinator.apply(self)
        return scrollView
    }

    /// 建表格与滚动视图并接上 `coordinator`（探针测试直接用它，不经 SwiftUI）。
    static func makeScrollView(coordinator: Coordinator) -> NSScrollView {
        let table = CommitTable()
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = Self.rowHeight
        table.intercellSpacing = .zero
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.usesAutomaticRowHeights = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("commit"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = coordinator
        table.delegate = coordinator

        let scrollView = OverlayScrollView()
        scrollView.documentView = table
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // 内边距钉成 0：AppKit 的自动内边距会按窗口铬改写它（换屏 / 改分辨率后首行被下推），内边距那一条里的行
        // 还点不到；末行下的 6pt 留白由表格自己的高度给（`bottomPadding`），见 `pinContentInsets`。
        scrollView.pinContentInsets(NSEdgeInsets())
        coordinator.table = table
        coordinator.scrollView = scrollView
        coordinator.observeScrolling()
        coordinator.geometryProbe = TableGeometryProbe.attachIfEnabled(table: table, scrollView: scrollView, label: "history")
        table.target = coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.setDraggingSourceOperationMask(.move, forLocal: true)
        table.setDraggingSourceOperationMask([], forLocal: false)
        table.registerForDraggedTypes([CommitDragSession.pasteboardType])
        // 落点反馈用插入线，不用 gap：gap 风格下 AppKit 把被拖的行从布局里拿掉、按「去掉它之后」的行位置算落点并
        // 把拖影吸进它认为的空隙；macOS 27.2 上往上拖时行并不跟着让位（朴素 NSTableView 同样如此）——目标在被拖行上一位
        // 时画面不动，再往上两行叠在一起、原空位还留着，拖影落在离光标一行多的地方（2026-11-18 用
        // `_beginGapFeedbackDragIfNeededForRows:startRow:` 在测试宿主里逐步量过）。插入线不挪行、拖影一直跟着光标。
        table.draggingDestinationFeedbackStyle = .regular
        table.onStatusHover = { [weak coordinator] row, rect in coordinator?.statusHover(row: row, rect: rect) }
        table.onStatusClick = { [weak coordinator] row, rect in coordinator?.statusClick(row: row, rect: rect) }
        table.commitAtRow = { [weak coordinator] row in coordinator?.commit(at: row) }
        // 历史页出现时焦点交给表格（↑↓ 直接可用），用户正在文本框里打字时不抢（U13）。
        table.takesFocusOnAttach = true
        return scrollView
    }

    /// 给多大就多大，不用去量表格。
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSScrollView, context: Context) -> CGSize? { proposal.replacingUnspecifiedDimensions() }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        let changes = scrollView.isHidden != screenHidden
        scrollView.applyScreenHidden(screenHidden)
        // 排在藏之后：有焦点的表格要到这一轮更新之后才真的藏起来。
        if changes { context.coordinator.geometryProbe?.logSoon("pageHidden=\(screenHidden)") }
        context.coordinator.apply(self)
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        weak var table: CommitTable?
        weak var scrollView: NSScrollView?
        private var list = CommitList(commits: [], generation: -1)
        private var commits: [GitCommit] { list.commits }
        private var onSelect: (String) -> Void = { _ in }
        private var onNeedMore: () -> Void = {}
        private var applyingSelection = false
        private weak var decorations: CommitRowDecorations?
        private var decorationsVersion = -1
        private var unpushedSHAs: Set<String> = []
        private var visibleWork: DispatchWorkItem?
        private var scrollObserver: NSObjectProtocol?
        /// 上次同步过的选中 sha（nil = 还没同步过）。
        private var syncedSHAs: [String]?
        private var actions: CommitTableActions?
        /// 表格新建后第一次 `apply` 要把选中行滚进可视区（从别的页切回历史页时选中的提交可能在屏外，U6）。
        private var needsInitialScroll = true

        /// 坐标诊断（`GeometryDiagnostics` 开着才有）。
        var geometryProbe: TableGeometryProbe?

        /// 探针用：整表重载 / 追加行的次数（U5：与行无关的更新不该触发它们）。
        private(set) var reloadCount = 0
        private(set) var insertCount = 0
        /// 探针用：AppKit 按拖拽位置最近提议过的落点（行号、上方 / 之上，只留最后 8 个），测试读完自己清。
        var proposedDrops: [(row: Int, operation: NSTableView.DropOperation)] = []

        isolated deinit {
            if let scrollObserver { NotificationCenter.default.removeObserver(scrollObserver) }
        }

        func apply(_ view: CommitTableView) {
            onSelect = view.onSelect
            onNeedMore = view.onNeedMore
            actions = view.actions
            guard let table else { return }
            table.allowsMultipleSelection = view.actions != nil
            table.menuProvider = view.actions.map { actions in
                { [weak self] row in self.flatMap { $0.menu(clickedRow: row, actions: actions) } }
            }
            let decorationsChanged = view.decorations !== decorations
            decorations = view.decorations
            table.decorationsEnabled = view.decorations != nil
            // 先换未推送集合：下面整表重载时新建的行直接按新集合画。
            let unpushedChanged = view.unpushedSHAs != unpushedSHAs
            unpushedSHAs = view.unpushedSHAs
            let old = list
            list = view.list
            var rowsChanged = true
            if list.generation != old.generation || decorationsChanged {
                reload(table)
            } else if list === old {
                rowsChanged = false
            } else if list.count > old.count, old.count == 0 || old.lastSHA == list.commits[old.count - 1].sha {
                // 翻页：只追加新行。
                insertCount += 1
                table.insertRows(at: IndexSet(old.count..<list.count), withAnimation: [])
                geometryProbe?.logSoon("reload kind=append")
            } else if list.count != old.count || list.lastSHA != old.lastSHA {
                reload(table)
            } else {
                // 同一代、数量与末尾都没变：行没变（`HistoryModel` 只在内容真的变了时换代）。
                rowsChanged = false
            }
            if view.decorationsVersion != decorationsVersion {
                decorationsVersion = view.decorationsVersion
                redecorateVisibleRows()
            }
            if unpushedChanged { refreshUnpushedMarks() }
            if rowsChanged { scheduleVisibleRowsReport() }
            let wanted = view.selectedSHAs ?? view.selectedSHA.map { [$0] } ?? []
            if rowsChanged || syncedSHAs != wanted {
                syncSelection(wanted)
            }
            if needsInitialScroll {
                needsInitialScroll = false
                let row = table.selectedRow
                if row >= 0 {
                    // 等这一轮布局给了表格尺寸再滚。
                    DispatchQueue.main.async { [weak table] in table?.scrollRowToVisible(row) }
                }
            }
        }

        private func reload(_ table: NSTableView) {
            reloadCount += 1
            table.reloadData()
            geometryProbe?.logSoon("reload kind=full")
        }

        func commit(at row: Int) -> GitCommit? {
            commits.indices.contains(row) ? commits[row] : nil
        }

        // MARK: 装饰（M3）

        /// 滚动时（去抖）把可见行交给装饰方，只为它们查头像与 CI。
        func observeScrolling() {
            guard let clip = scrollView?.contentView else { return }
            clip.postsBoundsChangedNotifications = true
            scrollObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification, object: clip, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.scheduleVisibleRowsReport() }
            }
        }

        func scheduleVisibleRowsReport() {
            guard decorations != nil else { return }
            visibleWork?.cancel()
            let work = DispatchWorkItem { [weak self] in
                MainActor.assumeIsolated { self?.reportVisibleRows() }
            }
            visibleWork = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15, execute: work)
        }

        private func visibleRange() -> Range<Int>? {
            guard let table, !commits.isEmpty else { return nil }
            let rows = table.rows(in: table.visibleRect)
            let lower = max(0, rows.location), upper = min(commits.count, rows.location + rows.length)
            return lower < upper ? lower..<upper : nil
        }

        private func reportVisibleRows() {
            guard let decorations, let range = visibleRange() else { return }
            decorations.visibleCommitsChanged(Array(commits[range]), nearby: Self.nearbyRows(around: range, count: commits.count).map { commits[$0] })
        }

        /// 预取范围：可见区下方一屏在前（往下翻最常见），再是上方半屏。
        static func nearbyRows(around range: Range<Int>, count: Int) -> [Int] {
            let below = range.upperBound..<min(count, range.upperBound + range.count)
            let above = max(0, range.lowerBound - range.count / 2)..<range.lowerBound
            return Array(below) + Array(above.reversed())
        }

        private func redecorateVisibleRows() {
            guard let table, let range = visibleRange() else { return }
            for row in range {
                guard let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? CommitCellView else { continue }
                decorate(cell, commit: commits[row])
            }
        }

        /// 推送 / 提交后未推送集合变了：已建好的行（含可视区外缓存的）按新集合改标识。
        private func refreshUnpushedMarks() {
            table?.enumerateAvailableRowViews { _, row in
                guard commits.indices.contains(row),
                      let cell = table?.view(atColumn: 0, row: row, makeIfNecessary: false) as? CommitCellView else { return }
                cell.setUnpushed(unpushedSHAs.contains(commits[row].sha))
            }
        }

        private func decorate(_ cell: CommitCellView, commit: GitCommit) {
            guard let decorations else {
                cell.decorate(nil)
                return
            }
            cell.decorate(CommitRowDecoration(avatar: decorations.avatar(for: commit),
                                              coAuthorAvatar: decorations.coAuthorAvatar(for: commit),
                                              state: decorations.checkState(for: commit.sha)))
        }

        func statusHover(row: Int?, rect: NSRect) {
            guard let decorations else { return }
            guard let row, commits.indices.contains(row) else {
                decorations.statusHoverChanged(sha: nil, anchor: .zero)
                return
            }
            decorations.statusHoverChanged(sha: commits[row].sha, anchor: anchorRect(rect))
        }

        func statusClick(row: Int, rect: NSRect) {
            guard let decorations, commits.indices.contains(row) else { return }
            decorations.statusClicked(sha: commits[row].sha, anchor: anchorRect(rect))
        }

        /// 表格坐标 → 滚动视图左上角原点的坐标（SwiftUI 叠加层用）。
        private func anchorRect(_ rect: NSRect) -> CGRect {
            guard let table, let scrollView else { return .zero }
            let converted = scrollView.convert(rect, from: table)
            let y = scrollView.isFlipped ? converted.minY : scrollView.bounds.height - converted.maxY
            return CGRect(x: converted.minX, y: y, width: converted.width, height: converted.height)
        }

        private func syncSelection(_ shas: [String]) {
            guard let table else { return }
            syncedSHAs = shas
            let rows = IndexSet(shas.compactMap { list.row(of: $0) })
            guard rows != table.selectedRowIndexes else { return }
            applyingSelection = true
            if rows.isEmpty {
                table.deselectAll(nil)
            } else {
                table.selectRowIndexes(rows, byExtendingSelection: false)
            }
            applyingSelection = false
        }

        /// 选中行的提交（列表顺序）。
        var selectedCommits: [GitCommit] {
            guard let table else { return [] }
            return table.selectedRowIndexes.compactMap { commits.indices.contains($0) ? commits[$0] : nil }
        }

        // MARK: 右键 / 双击（M6）

        /// 右键：点在没选中的行上先把选择换成那一行（同 Finder），菜单作用于整个选择。
        func menu(clickedRow row: Int, actions: CommitTableActions) -> NSMenu? {
            guard let table, commits.indices.contains(row) else { return nil }
            if !table.selectedRowIndexes.contains(row) {
                table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
            return actions.menu(selectedCommits, commits[row])
        }

        @objc func doubleClicked(_ sender: Any?) {
            guard let table, let actions, commits.indices.contains(table.clickedRow) else { return }
            actions.activate(commits[table.clickedRow])
        }

        // MARK: 拖拽（M6）：拖到分支上拣选；表格内拖动重排

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            guard let actions, actions.canDrag, commits.indices.contains(row) else { return nil }
            let item = NSPasteboardItem()
            item.setString(commits[row].sha, forType: CommitDragSession.pasteboardType)
            return item
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, willBeginAt screenPoint: NSPoint,
                       forRowIndexes rowIndexes: IndexSet) {
            let dragged = rowIndexes.compactMap { commits.indices.contains($0) ? commits[$0] : nil }
            CommitDragSession.shared.begin(dragged, repository: actions?.repositoryRoot)
            (tableView as? CommitTable)?.applyDragPreviews(to: session, rows: rowIndexes)
            geometryProbe?.dragBegan(rows: rowIndexes, screenPoint: screenPoint)
        }

        func tableView(_ tableView: NSTableView, draggingSession session: NSDraggingSession, endedAt screenPoint: NSPoint,
                       operation: NSDragOperation) {
            CommitDragSession.shared.end()
            geometryProbe?.dragEnded(screenPoint: screenPoint, operation: operation)
        }

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo, proposedRow row: Int,
                       proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            proposedDrops.append((row, dropOperation))
            if proposedDrops.count > 8 { proposedDrops.removeFirst(proposedDrops.count - 8) }
            let result = dropResult(tableView, info: info, row: row, dropOperation: dropOperation)
            geometryProbe?.dropProposed(info, row: row, operation: dropOperation, result: result)
            return result
        }

        private func dropResult(_ tableView: NSTableView, info: any NSDraggingInfo, row: Int,
                                dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard dropOperation == .above, let actions,
                  (info.draggingSource as? NSTableView) === tableView,
                  let moving = CommitDragSession.shared.commits, !moving.isEmpty,
                  actions.canReorder(moving.map(\.sha), Self.anchor(above: row, in: commits))
            else { return [] }
            return .move
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo, row: Int,
                       dropOperation: NSTableView.DropOperation) -> Bool {
            guard let actions, let moving = CommitDragSession.shared.commits, !moving.isEmpty else { return false }
            actions.reorder(moving.map(\.sha), Self.anchor(above: row, in: commits))
            return true
        }

        /// 放在第 `row` 行上方：被拖的提交排到第 `row - 1` 行（更新的那个）的更旧一侧；放在最上面 = 变成最新（nil）。
        nonisolated static func anchor(above row: Int, in commits: [GitCommit]) -> String? {
            row > 0 && row - 1 < commits.count ? commits[row - 1].sha : nil
        }

        func numberOfRows(in tableView: NSTableView) -> Int { commits.count }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("CommitCell")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? CommitCellView) ?? {
                let view = CommitCellView()
                view.identifier = identifier
                return view
            }()
            cell.configure(with: commits[row])
            cell.setUnpushed(unpushedSHAs.contains(commits[row].sha))
            decorate(cell, commit: commits[row])
            if row >= commits.count - CommitTableView.prefetchDistance {
                let onNeedMore = onNeedMore
                DispatchQueue.main.async { onNeedMore() }
            }
            return cell
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("CommitRow")
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? CommitRowView {
                return reused
            }
            let rowView = CommitRowView()
            rowView.identifier = identifier
            return rowView
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingSelection, let table else { return }
            if let actions {
                let shas = selectedCommits.map(\.sha)
                syncedSHAs = shas
                actions.selectionChanged(shas)
                return
            }
            guard table.selectedRow >= 0, table.selectedRow < commits.count else { return }
            onSelect(commits[table.selectedRow].sha)
        }
    }
}

// MARK: - 表格与行

/// 带悬停的表格：一个跟踪区，按落点算悬停行；滚动期间不更新悬停。
final class CommitTable: NSTableView {
    private var trackingArea: NSTrackingArea?
    private var hoveredRow = -1
    /// 行里画了头像 / CI 图标（M3）。
    var decorationsEnabled = false
    /// 鼠标进出某行的 CI 图标：行号（nil = 离开）与图标在表格坐标里的矩形。
    var onStatusHover: ((Int?, NSRect) -> Void)?
    var onStatusClick: ((Int, NSRect) -> Void)?
    private var hoveredStatusRow: Int?
    private var accentObserver: AccentChangeObserver?
    /// 滚动期间不更新悬停与 CI 浮层，停下后按指针位置补发（U7）。
    let scrollHover = ScrollHoverSuppression()
    /// 右键菜单要的提交（行号 → 提交）。
    var commitAtRow: ((Int) -> GitCommit?)?
    /// 挂上窗口时成为第一响应者（不抢正在编辑的文本框）。
    var takesFocusOnAttach = false
    /// 右键「复制」写到的剪贴板（测试换成独占的）。
    var pasteboard: NSPasteboard = .general
    /// 当前的跟踪区（探针用：整表恒为 1 个）。
    var hoverTrackingAreas: [NSTrackingArea] { trackingAreas.filter { $0 === trackingArea } }

    /// 末行下面留的空白。不用滚动视图的 `contentInsets`：内边距那一条的命中归滚动视图，压在里面的行点不到。
    static let bottomPadding: CGFloat = 6

    /// 表格按行数算出的高度上再加 `bottomPadding`（行少于可视区时 AppKit 让表格撑满 clip view，那时不用加）。
    override func setFrameSize(_ newSize: NSSize) {
        let rowsHeight = CGFloat(numberOfRows) * (rowHeight + intercellSpacing.height)
        super.setFrameSize(NSSize(width: newSize.width, height: max(newSize.height, rowsHeight + Self.bottomPadding)))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window else { return }
        // 主动装一次跟踪区：macOS 27.2 上 AppKit 迟迟不调 `updateTrackingAreas`（uTable 实测窗口可见且激活
        // 1.5 秒内 0 次），只靠那个回调就没有悬停底色和 CI 浮层（U4 / B3）。
        updateTrackingAreas()
        if accentObserver == nil {
            accentObserver = AccentChangeObserver { [weak self] in self?.accentDidChange() }
        }
        scrollHover.onBegin = { [weak self] in
            self?.setHovered(-1)
            self?.setStatusHover(nil)
        }
        scrollHover.onSettle = { [weak self] in self?.rehoverAtPointer() }
        scrollHover.attach(to: enclosingScrollView)
        if takesFocusOnAttach {
            DispatchQueue.main.async { [weak self, weak window] in
                guard let self, let window, self.window === window, !(window.firstResponder is NSText) else { return }
                window.makeFirstResponder(self)
            }
        }
    }

    /// M6：历史页的完整菜单（`CommitTableActions`）；nil 时只给复制（M1 的只读表格）。
    var menuProvider: ((Int) -> NSMenu?)?

    // MARK: 右键菜单（U9：只读表格只给复制；历史页由 `menuProvider` 给完整菜单）

    override func menu(for event: NSEvent) -> NSMenu? {
        let row = row(at: convert(event.locationInWindow, from: nil))
        guard row >= 0, let commit = commitAtRow?(row) else { return nil }
        if let menuProvider { return menuProvider(row) }
        let menu = NSMenu()
        menu.addItem(MenuAction.item(String(localized: "复制 SHA"), systemImage: "number") { [weak self] in
            self?.copy(commit.sha)
        })
        menu.addItem(MenuAction.item(String(localized: "复制标题"), systemImage: "text.quote") { [weak self] in
            self?.copy(commit.subject)
        })
        return menu
    }

    private func copy(_ text: String) {
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
    }

    /// 强调色变了：可见行的选中底重画、芯片按新颜色重建；复用出来的行在 `configure` 时自己重建。
    private func accentDidChange() {
        enumerateAvailableRowViews { rowView, row in
            rowView.needsDisplay = true
            (self.view(atColumn: 0, row: row, makeIfNecessary: false) as? CommitCellView)?.refreshAccent()
        }
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let trackingArea { removeTrackingArea(trackingArea) }
        let area = NSTrackingArea(rect: .zero, options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect], owner: self, userInfo: nil)
        addTrackingArea(area)
        trackingArea = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        guard !scrollHover.isScrolling else { return }
        hover(at: convert(event.locationInWindow, from: nil))
    }

    private func hover(at point: NSPoint) {
        let row = visibleRect.contains(point) ? row(at: point) : -1
        setHovered(row)
        setStatusHover(statusIconHit(row: row, point: point))
    }

    /// 滚动停下后：指针还在表格可见区里就按它的位置重新算悬停行与 CI 图标。
    func rehoverAtPointer() {
        guard let window, window.isKeyWindow else { return }
        hover(at: convert(window.mouseLocationOutsideOfEventStream, from: nil))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHovered(-1)
        setStatusHover(nil)
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        if let hit = statusIconHit(row: row, point: point) {
            onStatusClick?(hit.row, hit.rect)
        }
        super.mouseDown(with: event)
    }

    /// 落点是否在某行的 CI 图标上；是则返回行号与图标矩形（表格坐标）。
    private func statusIconHit(row: Int, point: NSPoint) -> (row: Int, rect: NSRect)? {
        guard decorationsEnabled, row >= 0,
              let cell = view(atColumn: 0, row: row, makeIfNecessary: false) as? CommitCellView,
              let iconRect = cell.statusIconRect else { return nil }
        let rect = convert(iconRect.insetBy(dx: -3, dy: -3), from: cell)
        return rect.contains(point) ? (row, rect) : nil
    }

    private func setStatusHover(_ hit: (row: Int, rect: NSRect)?) {
        guard hit?.row != hoveredStatusRow else { return }
        hoveredStatusRow = hit?.row
        onStatusHover?(hit?.row, hit?.rect ?? .zero)
    }

    // MARK: 拖动预览

    /// 系统的预览是整行矩形、垫着白底，圆角外面会多出一圈白边；换成只有圆角行底那一块。
    func applyDragPreviews(to session: NSDraggingSession, rows: IndexSet) {
        let rows = Array(rows)
        session.enumerateDraggingItems(options: [], for: self, classes: [NSPasteboardItem.self], searchOptions: [:]) { item, index, _ in
            guard rows.indices.contains(index), let preview = self.dragPreview(row: rows[index]) else { return }
            item.setDraggingFrame(preview.frame, contents: preview.image)
        }
    }

    /// 一行的预览，和它在表格里的位置。
    func dragPreview(row: Int, scale: CGFloat? = nil) -> (image: NSImage, frame: NSRect)? {
        guard row >= 0, row < numberOfRows, let cell = view(atColumn: 0, row: row, makeIfNecessary: true) as? CommitCellView else { return nil }
        let rowRect = rect(ofRow: row), frame = CommitRowView.fillRect(in: rowRect)
        let selected = isRowSelected(row), scale = scale ?? window?.backingScaleFactor ?? 2
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int((frame.width * scale).rounded(.up)), pixelsHigh: Int((frame.height * scale).rounded(.up)),
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        // 先定大小再建画布：画布的缩放是按这一刻的大小算的。
        rep.size = frame.size
        guard let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        let cellOrigin = cell.convert(NSPoint.zero, to: self)
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        // 单元格按翻转坐标画。
        NSGraphicsContext.current = NSGraphicsContext(cgContext: context.cgContext, flipped: true)
        context.cgContext.translateBy(x: 0, y: frame.height)
        context.cgContext.scaleBy(x: 1, y: -1)
        effectiveAppearance.performAsCurrentDrawingAppearance {
            NSBezierPath(roundedRect: NSRect(origin: .zero, size: frame.size), xRadius: CommitRowView.fillRadius, yRadius: CommitRowView.fillRadius).addClip()
            // 先铺不透明的卡面色，不透出下面那行的字。
            for color in [UDNSColor.panel, selected ? AccentNSPalette.resolve().rowSelected : CommitRowView.hoverFill] {
                color.setFill()
                NSRect(origin: .zero, size: frame.size).fill(using: .sourceOver)
            }
            context.cgContext.translateBy(x: cellOrigin.x - frame.minX, y: cellOrigin.y - frame.minY)
            cell.draw(cell.bounds)
        }
        let image = NSImage(size: frame.size)
        image.addRepresentation(rep)
        return (image, frame)
    }

    private func setHovered(_ row: Int) {
        guard row != hoveredRow else { return }
        if hoveredRow >= 0, hoveredRow < numberOfRows, let old = rowView(atRow: hoveredRow, makeIfNecessary: false) as? CommitRowView {
            old.isHovered = false
        }
        hoveredRow = row
        if row >= 0, let new = rowView(atRow: row, makeIfNecessary: false) as? CommitRowView {
            new.isHovered = true
        }
    }
}

/// 行底：选中 = 当前强调色 14% 圆角底（跟随 AccentState），悬停 = rowHover。不画系统的蓝色选中条。
final class CommitRowView: NSTableRowView {
    var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

    static let hoverFill = UD.dynNS(.white(0.035), .black(0.04))
    static let fillRadius: CGFloat = 6
    /// 行底离这一行的边缘有一圈空。
    static func fillRect(in row: NSRect) -> NSRect { row.insetBy(dx: 6, dy: 1) }

    override func prepareForReuse() {
        super.prepareForReuse()
        isHovered = false
    }

    override var isEmphasized: Bool {
        get { false }
        set {}
    }

    override func drawSelection(in dirtyRect: NSRect) {
        AccentNSPalette.resolve().rowSelected.setFill()
        NSBezierPath(roundedRect: Self.fillRect(in: bounds), xRadius: Self.fillRadius, yRadius: Self.fillRadius).fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isHovered, !isSelected else { return }
        Self.hoverFill.setFill()
        NSBezierPath(roundedRect: Self.fillRect(in: bounds), xRadius: Self.fillRadius, yRadius: Self.fillRadius).fill()
    }
}

/// 一行提交：第一行引用芯片 + 标题（还没推送时行尾一个灰色 ↑），第二行作者 · 相对时间，右侧短 sha。
final class CommitCellView: NSView, NSViewToolTipOwner {
    private var content: CommitRowContent?
    /// M3：头像与 CI 状态；nil 时不画头像列（M1 版式）。
    private var decoration: CommitRowDecoration?
    /// 上次绘制时 CI 图标的位置（单元格坐标），悬停 / 点击命中用。
    private(set) var statusIconRect: NSRect?
    /// 这个提交还没推送到上游（没有上游时：不在任何远端分支上）。
    private(set) var isUnpushed = false

    override var isFlipped: Bool { true }

    static let unpushedMarkSize: CGFloat = 12

    /// 「未推送」箭头的位置：第一行最右（与标题垂直居中），与第二行的短 sha 右对齐。
    static func unpushedMarkRect(in bounds: NSRect) -> NSRect {
        NSRect(x: bounds.width - 16 - unpushedMarkSize + 2, y: 8, width: unpushedMarkSize, height: unpushedMarkSize)
    }

    private var commit: GitCommit?

    func configure(with commit: GitCommit) {
        let accent = AccentNSPalette.resolve()
        guard content?.sha != commit.sha || content?.accent !== accent else { return }
        self.commit = commit
        content = CommitRowContent(commit: commit, accent: accent)
        needsDisplay = true
    }

    /// 强调色变化后按新颜色重建芯片。
    func refreshAccent() {
        if let commit { configure(with: commit) }
    }

    func setUnpushed(_ unpushed: Bool) {
        guard unpushed != isUnpushed else { return }
        isUnpushed = unpushed
        needsDisplay = true
        updateToolTip()
        NSAccessibility.post(element: self, notification: .valueChanged)
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        updateToolTip()
    }

    /// 只给标识那一小块挂提示（整行挂会在划过列表时到处弹）。
    private func updateToolTip() {
        removeAllToolTips()
        guard isUnpushed else { return }
        addToolTip(Self.unpushedMarkRect(in: bounds).insetBy(dx: -3, dy: -3), owner: self, userData: nil)
    }

    func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint, userData data: UnsafeMutableRawPointer?) -> String {
        String(localized: "这个提交还没有推送到远端")
    }

    // 自绘的行没有子视图可读：整格当一段文字交给 VoiceOver（标题、署名、短 sha，没推送时再加一句），同图谱页的行。
    override func isAccessibilityElement() -> Bool { commit != nil }

    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }

    override func accessibilityValue() -> Any? {
        guard let commit else { return super.accessibilityValue() }
        let description = Self.accessibilityDescription(commit)
        return isUnpushed ? String(localized: "\(description)，未推送") : description
    }

    /// VoiceOver 读一行提交：标题、署名、短 sha（图谱页的行同此）。
    static func accessibilityDescription(_ commit: GitCommit) -> String {
        String(localized: "\(commit.subject)，\(CommitAuthors.attribution(commit))，\(commit.shortSHA)")
    }

    func decorate(_ decoration: CommitRowDecoration?) {
        guard decoration != self.decoration else { return }
        self.decoration = decoration
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content else { return }
        var insetX: CGFloat = 16
        let right = bounds.width - 16
        if let decoration {
            CommitRowDecoration.drawAvatars(author: decoration.avatar, authorFallback: content.initial,
                                            coAuthor: decoration.coAuthorAvatar, coAuthorFallback: content.coAuthorInitial,
                                            in: NSRect(x: 12, y: (bounds.height - 26) / 2, width: 26, height: 26))
            insetX = 12 + 26 + 10
        }
        // 第二行右侧：短 sha（有 CI 结果时左边再画状态图标）。
        let shaSize = content.sha7.size()
        content.sha7.draw(at: NSPoint(x: right - shaSize.width, y: 25))
        var metaRight = right - shaSize.width - 8
        statusIconRect = nil
        if let state = decoration?.state, let icon = CommitRowDecoration.icon(for: state) {
            let rect = NSRect(x: right - shaSize.width - 6 - 12, y: 27, width: 12, height: 12)
            icon.draw(in: rect)
            statusIconRect = rect
            metaRight = rect.minX - 6
        }

        // 第一行：芯片 + 标题；没推送时最右画一个灰色 ↑，标题让出它的位置。
        var subjectRight = right
        if isUnpushed {
            let mark = Self.unpushedMarkRect(in: bounds)
            Self.drawUnpushedArrow(in: mark)
            subjectRight = mark.minX - 4
        }
        var x = insetX
        for chip in content.chips {
            let size = chip.text.size()
            let width = size.width + 10
            guard x + width < subjectRight - 40 else { break }
            let rect = NSRect(x: x, y: 6, width: width, height: 16)
            chip.fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            chip.text.draw(at: NSPoint(x: x + 5, y: 6 + (16 - size.height) / 2))
            x += width + 4
        }
        let subjectRect = NSRect(x: x, y: 5, width: max(0, subjectRight - x), height: 18)
        content.subject.draw(with: subjectRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])

        let metaRect = NSRect(x: insetX, y: 25, width: max(0, metaRight - insetX), height: 16)
        content.meta.draw(with: metaRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    /// 一个灰色细箭头（与作者 · 时间同色，不加底色：上百行连着都标时也不吵）。用路径画，不用符号图：
    /// 符号图的颜色第一次渲染就定死，切深浅外观不会重新解析（见 `CommitRowDecoration.CheckIcons`）。
    static func drawUnpushedArrow(in rect: NSRect) {
        let arrow = NSBezierPath()
        let top = rect.midY - 3.5, bottom = rect.midY + 3.5, head: CGFloat = 3
        arrow.move(to: NSPoint(x: rect.midX, y: bottom))
        arrow.line(to: NSPoint(x: rect.midX, y: top))
        arrow.move(to: NSPoint(x: rect.midX - head, y: top + head))
        arrow.line(to: NSPoint(x: rect.midX, y: top))
        arrow.line(to: NSPoint(x: rect.midX + head, y: top + head))
        arrow.lineWidth = 1.3
        arrow.lineCapStyle = .round
        arrow.lineJoinStyle = .round
        CommitRowContent.secondaryColor.setStroke()
        arrow.stroke()
    }
}

/// 行要画的文本，复用时一次性生成。
struct CommitRowContent {
    struct Chip {
        var text: NSAttributedString
        var fill: NSColor
    }

    let sha: String
    /// 作者首字母（头像占位）。
    let initial: String
    /// 第一位共同作者的首字母；没有共同作者时为 nil（只画作者头像）。
    let coAuthorInitial: String?
    let subject: NSAttributedString
    let meta: NSAttributedString
    let sha7: NSAttributedString
    let chips: [Chip]
    /// 建芯片时用的强调色（变了要重建）。
    let accent: AccentNSPalette

    // UD.text / text3 / text4 与语义色（动态 NSColor 只建一次）。
    static let textColor = UD.dynNS(.hex(0xD9D9D9), .hex(0x1F1F1F))
    static let secondaryColor = UD.dynNS(.white(0.55), .hex(0x8C8C8C))
    static let tertiaryColor = UD.dynNS(.white(0.45), .hex(0xA6A6A6))
    /// remote / stash 芯片文字：text2 档（text3 叠在 7% 底上只有 ≈3.6:1）。
    static let neutralChipText = UD.dynNS(.white(0.65), .hex(0x595959))
    // 分支 / HEAD 芯片的强调色来自 `AccentNSPalette`（跟随 AccentState）。
    static let neutralFill = UD.dynNS(.white(0.07), .black(0.06))
    static let tagColor = UD.dynNS(.hex(0xD89614), .hex(0xD48806))
    static let tagFill = UD.dynNS(.hex(0xD89614, 0.16), .hex(0xFAAD14, 0.16))

    static let subjectFont = DrawFont.system(13)
    static let metaFont = DrawFont.system(11)
    static let chipFont = DrawFont.system(10.5, .medium)
    static let shaFont = DrawFont.mono(11)

    static let truncatingParagraph: NSParagraphStyle = {
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = .byTruncatingTail
        style.allowsDefaultTighteningForTruncation = false // 见 NativeRowParagraph
        return style
    }()

    init(commit: GitCommit, accent: AccentNSPalette) {
        sha = commit.sha
        self.accent = accent
        initial = CommitAuthors.initial(commit.author.name)
        coAuthorInitial = commit.coAuthors.first.map { CommitAuthors.initial($0.name) }
        subject = NSAttributedString(string: commit.subject.isEmpty ? " " : commit.subject, attributes: [
            .font: Self.subjectFont, .foregroundColor: Self.textColor, .paragraphStyle: Self.truncatingParagraph,
        ])
        let date = UFormat.relative(commit.author.date)
        meta = NSAttributedString(string: "\(CommitAuthors.attribution(commit)) · \(date)", attributes: [
            .font: Self.metaFont, .foregroundColor: Self.secondaryColor, .paragraphStyle: Self.truncatingParagraph,
        ])
        sha7 = NSAttributedString(string: commit.shortSHA, attributes: [.font: Self.shaFont, .foregroundColor: Self.tertiaryColor])
        chips = commit.refs.compactMap { Self.chip(for: $0, accent: accent) }
    }

    static func chip(for ref: GitRef, accent: AccentNSPalette) -> Chip? {
        let (text, color, fill): (String, NSColor, NSColor)
        switch ref {
        case .detachedHead:
            (text, color, fill) = ("HEAD", accent.chipInk, accent.headFill)
        case .localBranch(let name, let isHead):
            (text, color, fill) = (name, accent.chipInk, isHead ? accent.headFill : accent.chipFill)
        case .remoteBranch(_, let branch):
            // `origin/HEAD` 只是指向默认分支的符号引用，不单独显示。
            guard branch != "HEAD" else { return nil }
            (text, color, fill) = (ref.displayName, neutralChipText, neutralFill)
        case .tag(let name):
            (text, color, fill) = (name, tagColor, tagFill)
        case .other(let name):
            guard name == "refs/stash" else { return nil }
            (text, color, fill) = ("stash", neutralChipText, neutralFill)
        }
        let display = text.count > 28 ? String(text.prefix(27)) + "…" : text
        return Chip(text: NSAttributedString(string: display, attributes: [.font: chipFont, .foregroundColor: color]), fill: fill)
    }
}
