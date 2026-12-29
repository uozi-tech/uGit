import AppKit
import GitGraphKit
import GitKit
import SwiftUI
import UDesignKit

/// 右键 / 双击落在哪里：某一行的提交，或那一行上的某个引用芯片。
enum GraphHitTarget {
    case commit(GitCommit)
    case ref(GitRef, GitCommit)
    /// 别的工作树停在这个提交上（工作树芯片）。
    case worktree(GraphWorktreeTip, GitCommit)
}

/// Git Graph 表格：`NSTableView`（只建可见行、行视图复用），每行一个自绘视图，Core Graphics 逐行画线和节点。
///
/// 照大列表约定（CLAUDE.md「交互与性能」）：
/// - 提交和布局装在 `GraphSnapshot`（`final class`）里交进来，`updateNSView` 只比较引用和 `generation`；
/// - 追加一批只 `insertRows` 新行，并重画布局可能变化的尾部（`firstAffectedRow` 起），不整表 `reloadData`；
/// - 整表一个跟踪区，挂上窗口时主动装（macOS 27.2 上 AppKit 迟迟不调 `updateTrackingAreas`）；
/// - 字体走 `DrawFont` 兜底；悬停只高亮，不滚动；键盘 ↑↓ 由 NSTableView 自己滚动跟随。
/// - 单击即选中（`selectionDidChange`），双击走 `doubleAction`（U32：不在一条手势链上写单击加双击）。
struct GraphTableView: NSViewRepresentable {
    let snapshot: GraphSnapshot
    let selectedSHA: String?
    let onSelect: (String) -> Void
    let onNeedMore: () -> Void
    /// 右键菜单（行或芯片）。
    let menu: (GraphHitTarget) -> NSMenu?
    /// 双击：芯片上是检出该引用，空白处是检出提交（由调用方决定）。
    let onActivate: (GraphHitTarget) -> Void
    /// 作者列的头像（作者 + 第一位共同作者）；nil 时只画署名。
    var avatars: CommitAvatarProvider? = nil
    /// 头像到达时递增（`AvatarImageStore.version`），可见行据此重取头像。
    var avatarsVersion = 0
    /// 别的工作树的 HEAD（挂工作树芯片）；换了实例才重配可见行。
    var worktreeTips: GraphWorktreeTips = .empty

    @Environment(\.appKitScreenHidden) private var screenHidden

    static let prefetchDistance = 40

    func makeNSView(context: Context) -> NSScrollView {
        let table = GraphTable()
        table.headerView = nil
        table.backgroundColor = .clear
        table.rowHeight = GraphStyle.rowHeight
        table.intercellSpacing = .zero
        table.style = .plain
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.allowsMultipleSelection = false
        table.usesAutomaticRowHeights = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("graph"))
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.target = context.coordinator
        table.doubleAction = #selector(Coordinator.doubleClicked(_:))
        table.setAccessibilityLabel(String(localized: "提交图谱"))
        table.setAccessibilityIdentifier("graph-table")

        // 滚动条钉死 overlay（U18）：系统偏好变化时 AppKit 回写的 legacy 样式也被拦住。
        let scrollView = OverlayScrollView()
        scrollView.documentView = table
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        // 内边距钉成 0：AppKit 的自动内边距会按窗口铬改写它（换屏 / 改分辨率后首行被下推），内边距那一条里的行
        // 还点不到；末行下的 6pt 留白由表格自己的高度给（`bottomPadding`），见 `pinContentInsets`。
        scrollView.pinContentInsets(NSEdgeInsets())
        context.coordinator.table = table
        table.coordinator = context.coordinator
        context.coordinator.geometryProbe = TableGeometryProbe.attachIfEnabled(table: table, scrollView: scrollView, label: "graph")
        context.coordinator.apply(self)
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
        weak var table: GraphTable?
        /// 坐标诊断（`GeometryDiagnostics` 开着才有）。
        var geometryProbe: TableGeometryProbe?
        private(set) var snapshot = GraphSnapshot.empty
        private var onSelect: (String) -> Void = { _ in }
        private var onNeedMore: () -> Void = {}
        var menuProvider: (GraphHitTarget) -> NSMenu? = { _ in nil }
        private var onActivate: (GraphHitTarget) -> Void = { _ in }
        private var avatars: CommitAvatarProvider?
        private var avatarsVersion = -1
        private(set) var worktreeTips = GraphWorktreeTips.empty
        /// 本轮 runloop 里配置过的行，合成一批请求头像（替换掉尚未开始的旧队列，滚走的行不再排队）。
        private var pendingAvatarCommits: [GitCommit] = []
        private var applyingSelection = false
        private var needMoreScheduled = false
        /// 整表重载次数 / 追加次数（结构测试用：追加批次不应触发整表重载）。
        private(set) var reloadCount = 0
        private(set) var appendCount = 0

        func apply(_ view: GraphTableView) {
            onSelect = view.onSelect
            onNeedMore = view.onNeedMore
            menuProvider = view.menu
            onActivate = view.onActivate
            avatars = view.avatars
            guard let table else { return }
            if view.worktreeTips !== worktreeTips {
                worktreeTips = view.worktreeTips
                table.enumerateAvailableRowViews { _, row in
                    guard row < self.snapshot.rowCount,
                          let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? GraphCellView else { return }
                    self.configure(cell, row: row)
                }
            }
            if view.avatarsVersion != avatarsVersion {
                avatarsVersion = view.avatarsVersion
                table.enumerateAvailableRowViews { _, row in
                    guard row < self.snapshot.rowCount,
                          let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? GraphCellView else { return }
                    self.applyAvatars(cell, commit: self.snapshot.commits[row])
                }
            }
            let old = snapshot
            let new = view.snapshot
            if new !== old {
                snapshot = new
                if new.generation == old.generation, new.rowCount >= old.rowCount, old.rowCount > 0 {
                    // 追加一批：新行插到末尾，布局可能变化的尾部重画。
                    if new.rowCount > old.rowCount {
                        table.insertRows(at: IndexSet(old.rowCount..<new.rowCount), withAnimation: [])
                    }
                    let affected = min(new.firstAffectedRow, old.rowCount)
                    if affected < old.rowCount {
                        table.reloadData(forRowIndexes: IndexSet(affected..<old.rowCount), columnIndexes: IndexSet(integer: 0))
                    }
                    appendCount += 1
                } else {
                    table.reloadData()
                    reloadCount += 1
                }
                table.columnCountChanged()
            }
            syncSelection(view.selectedSHA)
        }

        private func syncSelection(_ sha: String?) {
            guard let table else { return }
            let index = sha.flatMap { snapshot.row(of: $0) }
            let current = table.selectedRow
            if let index {
                guard current != index else { return }
                applyingSelection = true
                table.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
                applyingSelection = false
            } else if current >= 0 {
                applyingSelection = true
                table.deselectAll(nil)
                applyingSelection = false
            }
        }

        func numberOfRows(in tableView: NSTableView) -> Int { snapshot.rowCount }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            let identifier = NSUserInterfaceItemIdentifier("GraphCell")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? GraphCellView) ?? {
                let view = GraphCellView()
                view.identifier = identifier
                return view
            }()
            let commit = snapshot.commits[row]
            configure(cell, row: row)
            applyAvatars(cell, commit: commit)
            if avatars != nil {
                if pendingAvatarCommits.isEmpty {
                    DispatchQueue.main.async { [weak self] in
                        guard let self else { return }
                        self.avatars?.request(self.pendingAvatarCommits)
                        self.pendingAvatarCommits = []
                    }
                }
                pendingAvatarCommits.append(commit)
            }
            if row >= snapshot.rowCount - GraphTableView.prefetchDistance, !needMoreScheduled {
                needMoreScheduled = true
                DispatchQueue.main.async { [weak self] in
                    self?.needMoreScheduled = false
                    self?.onNeedMore()
                }
            }
            return cell
        }

        private func configure(_ cell: GraphCellView, row: Int) {
            let commit = snapshot.commits[row]
            cell.configure(commit: commit, row: snapshot.layout.row(row), columnCount: snapshot.layout.columnCount,
                           worktrees: worktreeTips[commit.sha])
        }

        private func applyAvatars(_ cell: GraphCellView, commit: GitCommit) {
            guard let avatars else {
                cell.setAvatars(nil)
                return
            }
            cell.setAvatars(.init(author: avatars.author(of: commit), coAuthor: avatars.coAuthor(of: commit)))
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let identifier = NSUserInterfaceItemIdentifier("GraphRow")
            if let reused = tableView.makeView(withIdentifier: identifier, owner: nil) as? GraphRowView {
                return reused
            }
            let rowView = GraphRowView()
            rowView.identifier = identifier
            return rowView
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !applyingSelection, let table, table.selectedRow >= 0, table.selectedRow < snapshot.rowCount else { return }
            onSelect(snapshot.commits[table.selectedRow].sha)
        }

        /// 表格坐标处点中了什么。
        func hitTarget(at point: NSPoint) -> GraphHitTarget? {
            guard let table else { return nil }
            let row = table.row(at: point)
            guard row >= 0, row < snapshot.rowCount else { return nil }
            let commit = snapshot.commits[row]
            if let cell = table.view(atColumn: 0, row: row, makeIfNecessary: false) as? GraphCellView,
               let chip = cell.chip(at: cell.convert(point, from: table)) {
                switch chip {
                case .ref(let ref): return .ref(ref, commit)
                case .worktree(let tip): return .worktree(tip, commit)
                }
            }
            return .commit(commit)
        }

        @objc func doubleClicked(_ sender: Any?) {
            guard let table, table.clickedRow >= 0, let event = NSApp.currentEvent else { return }
            let point = table.convert(event.locationInWindow, from: nil)
            if let target = hitTarget(at: point) { onActivate(target) }
        }
    }
}

// MARK: - 表格与行

/// 带悬停的表格：一个跟踪区，按落点算悬停行；滚动期间不更新悬停。右键菜单按落点给行菜单或芯片菜单。
final class GraphTable: NSTableView {
    weak var coordinator: GraphTableView.Coordinator?
    private var trackingArea: NSTrackingArea?
    private(set) var hoveredRow = -1
    private var accentObserver: AccentChangeObserver?
    /// 滚动期间不更新悬停，停下后按指针位置补发（U7）。
    let scrollHover = ScrollHoverSuppression()
    /// 跟踪区数量（结构测试用：整表只有一个）。
    var installedTrackingAreaCount: Int { trackingAreas.filter { $0.owner === self }.count }

    /// 末行下面留的空白。不用滚动视图的 `contentInsets`：内边距那一条的命中归滚动视图，压在里面的行点不到。
    static let bottomPadding: CGFloat = 6

    /// 表格按行数算出的高度上再加 `bottomPadding`（行少于可视区时 AppKit 让表格撑满 clip view，那时不用加）。
    override func setFrameSize(_ newSize: NSSize) {
        let rowsHeight = CGFloat(numberOfRows) * (rowHeight + intercellSpacing.height)
        super.setFrameSize(NSSize(width: newSize.width, height: max(newSize.height, rowsHeight + Self.bottomPadding)))
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        // macOS 27.2 上 AppKit 迟迟不调 updateTrackingAreas（uTable d42ae68），挂上窗口时主动装一次。
        updateTrackingAreas()
        if accentObserver == nil {
            accentObserver = AccentChangeObserver { [weak self] in self?.accentDidChange() }
        }
        scrollHover.onBegin = { [weak self] in self?.setHovered(-1) }
        scrollHover.onSettle = { [weak self] in self?.rehoverAtPointer() }
        scrollHover.attach(to: enclosingScrollView)
    }

    /// 滚动停下后：指针还在表格可见区里就按它的位置重新算悬停行。
    func rehoverAtPointer() {
        guard let window, window.isKeyWindow else { return }
        let point = convert(window.mouseLocationOutsideOfEventStream, from: nil)
        setHovered(visibleRect.contains(point) ? row(at: point) : -1)
    }

    /// 图谱区宽度可能随追加变化（泳道变多）：可见行重画。
    func columnCountChanged() {
        enumerateAvailableRowViews { rowView, _ in rowView.needsDisplay = true }
    }

    private func accentDidChange() {
        enumerateAvailableRowViews { rowView, row in
            rowView.needsDisplay = true
            (self.view(atColumn: 0, row: row, makeIfNecessary: false) as? GraphCellView)?.refreshAccent()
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
        setHovered(row(at: convert(event.locationInWindow, from: nil)))
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        setHovered(-1)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let point = convert(event.locationInWindow, from: nil)
        let row = row(at: point)
        guard row >= 0, let target = coordinator?.hitTarget(at: point) else { return nil }
        // 右键也选中这一行（Finder / Desktop 的习惯），菜单针对的就是看到的那一行。
        if selectedRow != row {
            selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        return coordinator?.menuProvider(target)
    }

    func setHovered(_ row: Int) {
        guard row != hoveredRow else { return }
        if hoveredRow >= 0, hoveredRow < numberOfRows, let old = rowView(atRow: hoveredRow, makeIfNecessary: false) as? GraphRowView {
            old.isHovered = false
        }
        hoveredRow = row
        if row >= 0, let new = rowView(atRow: row, makeIfNecessary: false) as? GraphRowView {
            new.isHovered = true
        }
    }
}

/// 行底：选中 = 当前强调色圆角底（跟随 AccentState），悬停 = 中性浅底。
final class GraphRowView: NSTableRowView {
    var isHovered = false {
        didSet { if oldValue != isHovered { needsDisplay = true } }
    }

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
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 6, yRadius: 6).fill()
    }

    override func drawBackground(in dirtyRect: NSRect) {
        guard isHovered, !isSelected else { return }
        GraphStyle.hoverFill.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 4, dy: 1), xRadius: 6, yRadius: 6).fill()
    }
}

/// 一行：图谱区 | 引用芯片 + 标题 | 作者 | 相对时间 | 短 sha。
final class GraphCellView: NSView {
    private(set) var content: GraphRowContent?
    private var commit: GitCommit?
    /// 上次绘制时每个芯片的位置（单元格坐标），右键 / 双击命中用。
    private(set) var chipRects: [(rect: NSRect, target: GraphChipTarget)] = []
    /// 上次绘制的统计（结构测试用）。
    private(set) var lastStats = GraphRowPainter.Stats()

    struct Avatars: Equatable {
        var author: NSImage?
        var coAuthor: NSImage?

        static func == (lhs: Avatars, rhs: Avatars) -> Bool { lhs.author === rhs.author && lhs.coAuthor === rhs.coAuthor }
    }

    /// 作者列头像；nil = 不画头像（没有托管服务时，如测试）。
    private(set) var avatars: Avatars?

    func setAvatars(_ avatars: Avatars?) {
        guard avatars != self.avatars else { return }
        self.avatars = avatars
        needsDisplay = true
    }

    override var isFlipped: Bool { true }

    // 自绘的行没有子视图可读，普通 NSView 也不算无障碍元素：整格当一段文字交给 VoiceOver（同历史页的 `CommitCellView`）。
    override func isAccessibilityElement() -> Bool { commit != nil }

    override func accessibilityRole() -> NSAccessibility.Role? { .staticText }

    func configure(commit: GitCommit, row: GraphRowLayout, columnCount: Int, worktrees: [GraphWorktreeTip] = []) {
        let accent = AccentNSPalette.resolve()
        if let content, content.sha == commit.sha, content.row == row, content.columnCount == columnCount, content.accent === accent,
           content.worktrees == worktrees, self.commit == commit {
            return
        }
        self.commit = commit
        content = GraphRowContent(commit: commit, row: row, columnCount: columnCount, accent: accent, worktrees: worktrees)
        let description = CommitCellView.accessibilityDescription(commit)
        setAccessibilityLabel(worktrees.isEmpty
            ? description
            : String(localized: "\(description)，工作树 \(worktrees.map(\.name).formatted(.list(type: .and)))"))
        needsDisplay = true
    }

    func refreshAccent() {
        guard let commit, let content else { return }
        self.content = nil
        configure(commit: commit, row: content.row, columnCount: content.columnCount, worktrees: content.worktrees)
    }

    func chip(at point: NSPoint) -> GraphChipTarget? {
        chipRects.first { $0.rect.insetBy(dx: -2, dy: -3).contains(point) }?.target
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let content, let context = NSGraphicsContext.current?.cgContext else { return }
        var stats = GraphRowPainter.drawGraph(content, in: context, bounds: bounds, accent: content.accent.ink)

        // 右侧列：短 sha、日期、作者（从右往左排）。
        var right = bounds.width - GraphStyle.trailingInset
        let midY = bounds.height / 2
        let shaSize = content.sha7.size()
        content.sha7.draw(at: NSPoint(x: right - shaSize.width, y: midY - shaSize.height / 2))
        right -= GraphStyle.shaWidth
        let dateRect = NSRect(x: right - GraphStyle.dateWidth, y: midY - 8, width: GraphStyle.dateWidth - 10, height: 16)
        content.date.draw(with: dateRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        right -= GraphStyle.dateWidth
        if bounds.width >= GraphStyle.authorHiddenBelow {
            var authorX = right - GraphStyle.authorWidth
            if let avatars {
                let size = GraphStyle.avatarSize
                CommitRowDecoration.drawAvatars(author: avatars.author, authorFallback: content.authorInitial,
                                                coAuthor: avatars.coAuthor, coAuthorFallback: content.coAuthorInitial,
                                                in: NSRect(x: authorX, y: midY - size / 2, width: size, height: size))
                authorX += size + 6
            }
            let authorRect = NSRect(x: authorX, y: midY - 8, width: max(0, right - 10 - authorX), height: 16)
            content.author.draw(with: authorRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
            right -= GraphStyle.authorWidth
        }

        // 芯片 + 标题。
        var x = content.descriptionX
        var rects: [(NSRect, GraphChipTarget)] = []
        // 放不下的芯片跳过、接着试后面的（长分支名不该把后面短的工作树 / tag 芯片一起挤掉）；有紧凑写法的先退用它。
        for chip in content.chips {
            var text = chip.text
            var size = text.size()
            if x + size.width + 10 >= right - 40, let compact = chip.compactText {
                text = compact
                size = compact.size()
            }
            let width = size.width + 10
            guard x + width < right - 40 else { continue }
            let rect = NSRect(x: x, y: midY - 8, width: width, height: 16)
            chip.fill.setFill()
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
            text.draw(at: NSPoint(x: x + 5, y: midY - size.height / 2))
            rects.append((rect, chip.target))
            x += width + 4
            stats.chips += 1
        }
        chipRects = rects
        let subjectRect = NSRect(x: x, y: midY - 9, width: max(0, right - x - 6), height: 18)
        content.subject.draw(with: subjectRect, options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        lastStats = stats
    }
}
