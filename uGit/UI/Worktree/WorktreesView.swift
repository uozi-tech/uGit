import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 工作树页：工作树列表（主 / linked / 分离 / 锁定 / 可清理）| 选中工作树的详情与操作。
///
/// 打开一个工作树 = 把它加进仓库列表并在本窗口打开（`WindowModel.openDirectory`）。列表行单击选中、
/// 双击打开（U32：双击走旁观的 `clickCount`，不拖慢单击）；行上的其余操作在右键菜单和无障碍动作里。
struct WorktreesView: View {
    let window: WindowModel
    let repository: RepositoryModel
    @Environment(\.openCleanup) private var openCleanup

    var body: some View {
        HStack(spacing: 0) {
            AppKitPane { WorktreeListColumn(window: window, repository: repository, openCleanup: openCleanup) }
                .id(ObjectIdentifier(repository))
                .resizablePane(.worktreesList)
            LayoutBarrier { WorktreeDetailColumn(window: window, repository: repository) }
        }
        .onAppear {
            repository.ensureWorktreeSummaries()
            repository.ensureCleanupHints()
        }
    }
}

/// 打开工作树：加入仓库列表并在本窗口打开。
@MainActor
func openWorktree(_ worktree: GitWorktree, window: WindowModel) {
    Task { await window.openDirectory(worktree.url) }
}

private final class WorktreeListColumn: NSView {
    private var observation: UDObservation?

    init(window: WindowModel, repository: RepositoryModel, openCleanup: OpenCleanupAction) {
        super.init(frame: .zero)
        let page = repository.worktreesPage
        let count = UDBadgeView(count: 0)
        let options = WorktreeListOptionsButton(page: page, library: window.library)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        let prune = UDButtonView(String(localized: "清理"), style: .ghost, height: 24) { repository.pruneWorktrees() }
        prune.toolTip = String(localized: "清理目录已不存在的工作树记录（git worktree prune）")
        // 次要动作：图标钮，不和详情里的主按钮抢。
        let create = UDIconButtonView(systemImage: "plus", side: 24, accessibilityName: String(localized: "新建工作树…")) { repository.presentAddWorktree() }
        create.toolTip = String(localized: "新建工作树…")
        let column = ListColumnView(header: [UDLabel(String(localized: "工作树"), style: .emphasis, lines: 1), count, options, UDDialogStack.spacer(), spinner, prune,
                                             CleanupEntryButtonView(repository: repository, openCleanup: openCleanup), create], blocks: [])
        pin(column)
        observation = UDObservation {
            count.isHidden = !page.hasLoaded
            count.text = "\(page.worktrees.count)"
            spinner.isHidden = !page.isLoading
            if page.isLoading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            prune.isHidden = !page.hasPrunable
            prune.isEnabled = !repository.isBusy
            create.isEnabled = !repository.isBusy
            if let message = page.errorMessage, page.worktrees.isEmpty {
                column.show(["failed", message]) {
                    PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: message, titleColor: UDNSColor.danger,
                                    button: UDButtonView(String(localized: "重试"), style: .secondary, height: 28) { repository.reloadWorktreeList() })
                }
            } else if !page.hasLoaded {
                column.show("loading") { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
            } else {
                column.showList(WorktreeRows(window: window, repository: repository))
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct WorktreeRows: View {
    let window: WindowModel
    let repository: RepositoryModel

    private var page: WorktreesModel { repository.worktreesPage }

    /// 每个工作树要读文件系统才知道的事（解析符号链接），列表或仓库换了才重算：画一行要用好几次，不能每次都去读。
    @State private var resolved = BodyMemo<ResolvedKey, [String: Resolved]>()

    private struct ResolvedKey: Equatable {
        let worktrees: [GitWorktree]
        let root: URL
    }

    private struct Resolved {
        /// 就是本窗口打开着的这个。
        let isCurrent: Bool
        let canonicalPath: String
    }

    /// 一轮 body 里行内容共用的东西。
    private struct RowContext {
        let resolved: [String: Resolved]
        let baseRef: String?
        let baseName: String?

        func isCurrent(_ worktree: GitWorktree) -> Bool { resolved[worktree.path]?.isCurrent ?? false }
    }

    private var rowContext: RowContext {
        let key = ResolvedKey(worktrees: page.worktrees, root: repository.root)
        let resolved = resolved(key) {
            Dictionary(key.worktrees.map {
                ($0.path, Resolved(isCurrent: WorktreesModel.isSame($0, as: key.root), canonicalPath: GitClient.canonicalPath($0.path)))
            }, uniquingKeysWith: { first, _ in first })
        }
        return RowContext(resolved: resolved, baseRef: repository.worktreeBaseRef, baseName: repository.worktreeBaseName)
    }

    var body: some View {
        let context = rowContext
        let worktrees = visibleWorktrees(context)
        // 行尾哪几列占位要看整张列表；每行自己的状态在 `row` 里读。
        let columns = WorktreeIndicatorColumns.of(worktrees.map { indicator(for: $0, context) })
        return NativeList(
            sections: [NativeListSection(rows: worktrees)] + (note(isEmpty: worktrees.isEmpty).map { [$0] } ?? []),
            metrics: Self.metrics,
            row: { worktree, _ in row(worktree, columns: columns, context) },
            onClick: { worktree, _ in page.selectedPath = worktree.path },
            onDoubleClick: { worktree in
                if canOpen(worktree) { openWorktree(worktree, window: window) }
            },
            menu: menu,
            accessibilityActions: actions,
            accessibilityLabel: String(localized: "工作树")
        )
    }

    private static let metrics = NativeListMetrics(rowHeight: 42, inset: UD.Space.xxs + 2)

    /// 列表下面的一句说明：筛完什么都不剩、或者只有主工作树时。
    private func note(isEmpty: Bool) -> NativeListSection<GitWorktree>? {
        let text = if page.onlyWithChanges, isEmpty {
            String(localized: "没有带未提交改动的工作树")
        } else if page.worktrees.count <= 1 {
            String(localized: "只有主工作树。点上方的「+」新建工作树，可在另一个目录检出其他分支，两处各自修改、互不影响。")
        } else {
            ""
        }
        guard !text.isEmpty else { return nil }
        return NativeListSection(header: .init(view: { ListNoteView(text) }, token: text), rows: [])
    }

    /// 目录已不在（可清理）或就是本窗口打开着的这个，不给「打开」。
    private func canOpen(_ worktree: GitWorktree) -> Bool {
        !worktree.isPrunable && !WorktreesModel.isSame(worktree, as: repository.root)
    }

    private func row(_ worktree: GitWorktree, columns: WorktreeIndicatorColumns, _ context: RowContext) -> NativeRow {
        WorktreeRow.row(worktree, text: rowText(for: worktree), isCurrent: context.isCurrent(worktree), indicator: indicator(for: worktree, context),
                        columns: columns, cleanupHint: context.resolved[worktree.path].flatMap { repository.cleanupHints.worktree(canonicalPath: $0.canonicalPath) },
                        cleanupBase: repository.cleanupHints.base, selected: worktree.path == page.selectedPath)
    }

    private func actions(_ worktree: GitWorktree) -> [NativeListAction] {
        var actions: [NativeListAction] = []
        if canOpen(worktree) { actions.append(NativeListAction(title: String(localized: "打开")) { openWorktree(worktree, window: window) }) }
        if !worktree.isMain { actions.append(NativeListAction(title: String(localized: "删除工作树")) { repository.dialog = .removeWorktree(worktree) }) }
        return actions
    }

    private func visibleWorktrees(_ context: RowContext) -> [GitWorktree] {
        WorktreesModel.visible(page.worktrees, order: page.listOrder, onlyWithChanges: page.onlyWithChanges,
                               lastCommit: { page.summaries.summary(for: $0.path)?.lastCommitDate },
                               hasChanges: { changeCount($0, context).map { $0 > 0 } })
    }

    private func rowText(for worktree: GitWorktree) -> WorktreeRowText {
        let summary = page.summaries.summary(for: worktree.path)
        // 汇总是旧 HEAD 读的（刚提交、列表先变了）时不拿旧标题当名字。
        let fresh = summary?.head == worktree.head ? summary : nil
        return WorktreeRowText.make(worktree, mainWorktree: page.mainWorktree?.path,
                                    lastCommitSubject: fresh?.lastCommitSubject, lastCommitDate: fresh?.lastCommitDate)
    }

    /// 行尾的状态：未提交文件数 + 相对基准分支的领先落后。读不到的部分不显示。
    private func indicator(for worktree: GitWorktree, _ context: RowContext) -> WorktreeRowIndicator {
        let summary = page.summaries.summary(for: worktree.path)
        let isOnBase = worktree.branchRef != nil && worktree.branchRef == context.baseRef
        let counts = summary?.head == worktree.head && summary?.base == context.baseRef && !isOnBase ? summary?.baseAheadBehind : nil
        return WorktreeRowIndicator(counts: counts, baseName: context.baseName, changeCount: changeCount(worktree, context))
    }

    /// 同 `RepositoryModel.worktreeChangeCount`，「是不是本窗口的仓库」用解析好的。
    private func changeCount(_ worktree: GitWorktree, _ context: RowContext) -> Int? {
        if context.isCurrent(worktree), let status = repository.status { return status.entries.count }
        return page.summaries.summary(for: worktree.path)?.changeCount
    }

    private func menu(_ worktree: GitWorktree) -> NSMenu {
        let isCurrent = WorktreesModel.isSame(worktree, as: repository.root)
        let menu = NSMenu()
        menu.autoenablesItems = false
        func add(_ title: String, enabled: Bool, _ run: @escaping () -> Void) {
            let item = MenuAction.item(title, handler: run)
            item.isEnabled = enabled
            menu.addItem(item)
        }
        add(String(localized: "打开"), enabled: canOpen(worktree)) { openWorktree(worktree, window: window) }
        for action in WorktreeActions.external(worktree, window: window, repository: repository) { add(action.title, enabled: action.enabled, action.run) }
        let managed = WorktreeActions.manage(worktree, isCurrent: isCurrent, window: window, repository: repository)
        if !managed.isEmpty {
            menu.addItem(.separator())
            for action in managed { add(action.title, enabled: action.enabled, action.run) }
        }
        return menu
    }
}

/// 列表头的显示选项：排序、「只看有改动的」，以及仓库下拉菜单里工作树的显示方式（全 App 的偏好，原来常驻在列表底栏）。
/// 图标在排序 / 筛选不是默认值时用强调色。
private final class WorktreeListOptionsButton: NSView {
    private var observation: UDObservation?

    init(page: WorktreesModel, library: RepositoryLibrary) {
        super.init(frame: .zero)
        let title = String(localized: "排序、筛选与显示")
        let button = UDIconButtonView(systemImage: "line.3.horizontal.decrease", side: 24, accessibilityName: title)
        button.toolTip = title
        button.setAccessibilityIdentifier("worktree-list-options")
        let panel = UDDropdownPanel(width: 260, becomesKey: false) { panel in
            WorktreeListOptionsPanel(page: page, library: library) { [weak panel] in panel?.close() }
        }
        button.onPress = { [weak button] in button.map(panel.toggle(from:)) }
        pin(button)
        observation = UDObservation { button.style = page.listOrder != .git || page.onlyWithChanges ? .filled : .plain }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 显示选项浮层：排序、筛选、仓库下拉里工作树的显示方式三组，外加一段说明。
private final class WorktreeListOptionsPanel: NSView {
    init(page: WorktreesModel, library: RepositoryLibrary, onClose: @escaping () -> Void) {
        super.init(frame: .zero)
        func head(_ title: String) -> NSView {
            let label = UDLabel(title, style: .label, color: UDNSColor.text3, lines: 1)
            label.markAsHeading()
            let box = NSView()
            box.pin(label, vertical: 5, horizontal: 8)
            return box
        }
        func option(_ title: String, _ active: Bool, _ change: @escaping () -> Void) -> NSView {
            let label = UDLabel(title, style: UDTextStyle(size: 12.5, line: 17), lines: 1, yieldsWidth: true)
            label.setContentHuggingPriority(.init(1), for: .horizontal)
            let check = UDSymbolView("checkmark", size: 10.5, weight: .semibold, color: UDNSColor.accentInk)
            check.isHidden = !active
            let content = UDDialogStack.row([label, check], spacing: UD.Space.sm)
            content.heightAnchor.constraint(equalToConstant: 28).isActive = true
            let press = PressableView(content, hoverOutset: 8)
            press.setAccessibilityLabel(title)
            press.setAccessibilitySelected(active)
            press.onPress = {
                change()
                onClose()
            }
            let box = NSView()
            box.pin(press, vertical: 0, horizontal: 8)
            return box
        }
        func divider() -> NSView {
            let box = NSView()
            box.pin(HairlineView(), vertical: 4, horizontal: 2)
            return box
        }
        let note = UDLabel(String(localized: "某个仓库的工作树（git worktree）也加入了仓库列表时，标题栏的仓库下拉菜单和欢迎页如何显示它：隐藏（只列出主仓库），或显示在主仓库下、点击直接打开。主仓库不在列表中时，工作树始终单独显示。"),
                           style: .label, color: UDNSColor.text3)
        let noteBox = NSView()
        noteBox.pin(note, vertical: 5, horizontal: 8)
        var rows = [head(String(localized: "排序"))]
        rows += WorktreeListOrder.allCases.map { order in option(order.title, page.listOrder == order) { page.listOrder = order } }
        rows += [divider(), option(String(localized: "只看有改动的"), page.onlyWithChanges) { page.onlyWithChanges.toggle() }, divider()]
        // 只影响标题栏仓库下拉与欢迎页的列表：主仓库也在列表里时，工作树要么不占行（默认，同旧版），要么缩进挂在它下面。
        rows += [head(String(localized: "仓库下拉菜单中的工作树")),
                 option(String(localized: "隐藏"), library.worktreeDisplay == .hidden) { library.worktreeDisplay = .hidden },
                 option(String(localized: "显示在主仓库下"), library.worktreeDisplay == .nested) { library.worktreeDisplay = .nested }, noteBox]
        pin(UDDialogStack.group(rows, spacing: 0), inset: 4)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("worktree-display-mode")
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 一行工作树：图标 + 标题（工作树名，生成的名字换成最后一次提交的标题）+ 状态标签 + 副标题 | 行尾三列
/// （未提交文件数 / ↑ / ↓，宽度固定、右对齐，没有的留空）。
private enum WorktreeRow {
    private static let titleFont = DrawFont.system(12.5, .medium)
    private static let badgeFont = DrawFont.system(9.5, .medium)
    private static let codeFont = DrawFont.mono(10.5)
    private static let metaFont = DrawFont.system(10.5)
    private static let countFont = DrawFont.digits(10.5, .medium)
    private static let columnWidth: CGFloat = 24

    static func row(_ worktree: GitWorktree, text: WorktreeRowText, isCurrent: Bool, indicator: WorktreeRowIndicator, columns: WorktreeIndicatorColumns,
                    cleanupHint: CleanupHints.Hint?, cleanupBase: String?, selected: Bool) -> NativeRow {
        var spoken = [text.title]
        var title: [NativeRow.Item] = [.text(.init(string: text.title, font: titleFont, color: NativeRowInk.title(selected: selected)))]
        for badge in WorktreeBadge.badges(for: worktree, isCurrent: isCurrent) {
            title += [.gap(UD.Space.xs), chip(badge.title, color: NSColor(badge.tint))]
            spoken.append(badge.title)
        }
        if let cleanupHint, cleanupHint.showsMergedBadge {
            let help = CleanupMergedBadge.help(cleanupHint, base: cleanupBase)
            title += [.gap(UD.Space.xs), chip(String(localized: "已合并"), color: cleanupHint.verdict == .safe ? NativeRowInk.success : NativeRowInk.caution, toolTip: help)]
            spoken.append(help)
        }
        let subtitle = text.parts.map(segment)
        spoken += subtitle.map(\.string)

        var items: [NativeRow.Item] = [
            .symbol(.init(name: worktree.isMain ? "house" : "macwindow.on.rectangle", size: 11.5, color: selected ? NativeRowInk.accent : NativeRowInk.text3, width: 16)),
            .lines([title, Array(subtitle.map { [NativeRow.Item.text($0)] }.joined(separator: [.text(.init(string: " · ", font: metaFont, color: NativeRowInk.text3, priority: 3))]))]),
        ]
        if columns.changes { items.append(count(indicator.changesText, color: NativeRowInk.caution, dot: true)) }
        if columns.ahead { items.append(count(indicator.aheadText, color: NativeRowInk.text3)) }
        if columns.behind { items.append(count(indicator.behindText, color: NativeRowInk.text3)) }
        if let summary = indicator.summary { spoken.append(summary) }

        // 悬停提示：标题换成了提交标题时补上工作树名；不在默认位置时补上完整路径；再加状态说明。
        let path = text.parts.contains { if case .path = $0 { true } else { false } } ? RepositoryListItem.abbreviatingHome(worktree.path) : nil
        return NativeRow(
            items: items, spacing: UD.Space.sm, lineSpacing: 0, isSelected: selected,
            toolTip: [text.titleIsCommitSubject ? worktree.displayName : nil, path, indicator.summary].compactMap(\.self).joined(separator: "\n"),
            accessibility: .init(label: spoken.joined(separator: "，"), identifier: "worktree-row:\(worktree.path)", isSelected: selected))
    }

    private static func chip(_ title: String, color: NSColor, toolTip: String? = nil) -> NativeRow.Item {
        .chip(.init(string: title, font: badgeFont, color: color, fill: NativeRowInk.badge, height: 15, radius: 3, toolTip: toolTip))
    }

    private static func count(_ text: String?, color: NSColor, dot: Bool = false) -> NativeRow.Item {
        .text(.init(string: text ?? "", font: countFont, color: color, width: columnWidth, alignment: .right, leadingDot: dot ? color : nil))
    }

    /// 副标题的一段：名字、分支、SHA、路径等宽，时间用比例字体。分支从中间截，路径从头截。
    private static func segment(_ part: WorktreeRowText.Part) -> NativeRowText {
        switch part {
        case .name(let value), .sha(let value): .init(string: value, font: codeFont, color: NativeRowInk.text3, priority: 3)
        case .branch(let value): .init(string: value, font: codeFont, color: NativeRowInk.text3, truncation: .byTruncatingMiddle, priority: 2)
        case .time(let date): .init(string: UFormat.relative(date), font: metaFont, color: NativeRowInk.text3, priority: 3)
        // 最后一段就是标题里的名字，只显示所在目录；放不下时从头截，留下最近的几层。
        case .path(let path):
            .init(string: RepositoryListItem.abbreviatingHome((path as NSString).deletingLastPathComponent), font: codeFont, color: NativeRowInk.text3,
                  truncation: .byTruncatingHead)
        }
    }
}

/// 工作树的状态标签。
enum WorktreeBadge: Hashable {
    case main, current, detached, locked, prunable, bare

    static func badges(for worktree: GitWorktree, isCurrent: Bool) -> [WorktreeBadge] {
        var badges: [WorktreeBadge] = []
        if worktree.isMain { badges.append(.main) }
        if isCurrent { badges.append(.current) }
        if worktree.isBare { badges.append(.bare) }
        if worktree.isDetached { badges.append(.detached) }
        if worktree.isLocked { badges.append(.locked) }
        if worktree.isPrunable { badges.append(.prunable) }
        return badges
    }

    var title: String {
        switch self {
        case .main: String(localized: "主")
        case .current: String(localized: "当前窗口")
        case .detached: String(localized: "分离")
        case .locked: String(localized: "锁定")
        case .prunable: String(localized: "目录已不存在")
        case .bare: String(localized: "裸仓库")
        }
    }

    /// 主 / 当前窗口 / 分离 / 裸仓库同一种中性样式；只有要留意的（锁定、目录已不存在）用提醒色。
    var tint: Color {
        switch self {
        case .prunable, .locked: UD.caution
        default: UD.text3
        }
    }

    static func view(_ badge: WorktreeBadge) -> NSView {
        let label = UDLabel(badge.title, style: UDTextStyle(size: 11, line: 15, weight: .medium), color: NSColor(badge.tint), lines: 1)
        return ChipView(label, height: 17, padding: 5, radius: 3) { UDNSColor.uw04 }
    }
}

/// 工作树的操作（右键菜单与概览的「更多」共用）。
struct WorktreeAction: Identifiable {
    var title: String
    var systemImage: String
    var danger = false
    var enabled = true
    var run: () -> Void
    var id: String { title }
}

@MainActor
enum WorktreeActions {
    /// 在外部打开，最后一项是复制路径。目录不在时只能复制路径；根目录有 uService 配置的多出「在 uService 中打开」。
    static func external(_ worktree: GitWorktree, window: WindowModel, repository: RepositoryModel) -> [WorktreeAction] {
        let exists = !worktree.isPrunable
        let configs = repository.worktreesPage.serviceConfigs[worktree.path] ?? []
        let services = configs.map { config in
            WorktreeAction(title: configs.count == 1 ? String(localized: "在 uService 中打开")
                               : String(localized: "在 uService 中打开 \(config.lastPathComponent)"),
                           systemImage: "server.rack", enabled: exists) {
                window.openInUService(config)
            }
        }
        return [
            WorktreeAction(title: String(localized: "在 Finder 中显示"), systemImage: "folder", enabled: exists) {
                window.revealInFinder([worktree.url])
            },
            WorktreeAction(title: String(localized: "在编辑器中打开"), systemImage: "chevron.left.forwardslash.chevron.right", enabled: exists) {
                window.openExternally(.editor, url: worktree.url)
            },
            WorktreeAction(title: String(localized: "在终端中打开"), systemImage: "apple.terminal", enabled: exists) {
                window.openExternally(.terminal, url: worktree.url)
            },
        ] + services + [
            WorktreeAction(title: String(localized: "复制路径"), systemImage: "doc.on.doc") {
                repository.copyToPasteboard(worktree.path, notice: String(localized: "已复制路径"))
            },
        ]
    }

    /// 锁定 / 解锁、移动、重新关联（目录被手动挪走时）、删除。主工作树一个也没有（git 都不允许）。
    static func manage(_ worktree: GitWorktree, isCurrent: Bool, window: WindowModel, repository: RepositoryModel) -> [WorktreeAction] {
        guard !worktree.isMain else { return [] }
        let idle = !repository.isBusy
        var actions: [WorktreeAction] = []
        if worktree.isLocked {
            actions.append(WorktreeAction(title: String(localized: "解锁"), systemImage: "lock.open", enabled: idle) {
                repository.unlockWorktree(worktree)
            })
        } else {
            actions.append(WorktreeAction(title: String(localized: "锁定…"), systemImage: "lock", enabled: idle && !worktree.isPrunable) {
                repository.dialog = .lockWorktree(worktree)
            })
        }
        if worktree.isPrunable {
            actions.append(WorktreeAction(title: String(localized: "目录已挪走？重新关联…"), systemImage: "link", enabled: idle) {
                relink(worktree, window: window, repository: repository)
            })
        } else {
            // 本窗口正打开着它时不能挪（挪走后本窗口的仓库就没了）；锁住的 git 会拒绝。
            actions.append(WorktreeAction(title: String(localized: "移动到…"), systemImage: "folder.badge.gearshape",
                                          enabled: idle && !isCurrent && !worktree.isLocked) {
                repository.dialog = .moveWorktree(worktree)
            })
        }
        actions.append(WorktreeAction(title: String(localized: "删除工作树…"), systemImage: "trash", danger: true, enabled: idle && !isCurrent) {
            repository.dialog = .removeWorktree(worktree)
        })
        return actions
    }

    /// 选出挪走后的新目录，交给 `git worktree repair` 接回来。
    private static func relink(_ worktree: GitWorktree, window: WindowModel, repository: RepositoryModel) {
        let urls = window.pickDirectories(WindowModel.DirectoryPanelRequest(
            allowsMultipleSelection: false,
            prompt: String(localized: "关联"),
            message: String(localized: "选择「\(worktree.displayName)」现在所在的目录")
        ))
        guard let url = urls.first else { return }
        repository.repairWorktree(at: url)
    }
}
