import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 工作树页右栏：选中工作树的标题（名字 + 标签 + 基准分支 + 详情标签）| 当前标签的内容
/// （概览 / 改动 / 提交 / 图谱，docs/worktree-enhancements.md）。
///
/// 各标签懒加载：选中、标签、基准、范围变了才读当前标签要的东西（`RepositoryModel.refreshWorktreeDetail`）。
/// 工作树页只读：提交和图谱的右键只给引用类操作，写操作在历史页 / 图谱页。
struct WorktreeDetailColumn: View {
    let window: WindowModel
    let repository: RepositoryModel

    private var page: WorktreesModel { repository.worktreesPage }

    /// 这些变了就重读当前标签。
    private struct LoadKey: Equatable {
        var worktree: GitWorktree?
        var tab: WorktreeDetailTab
        var base: String?
        var commitScope: WorktreeHistoryModel.Scope
        var graphScope: WorktreeGraphScope
        /// 「所有工作树」的图谱要跟着别的工作树的 HEAD 变。
        var heads: [String]
    }

    private var loadKey: LoadKey {
        LoadKey(worktree: page.selected, tab: page.detailTab, base: repository.worktreeBaseRef,
                commitScope: page.commitScope, graphScope: page.graphScope, heads: page.worktrees.compactMap(\.head))
    }

    var body: some View {
        Group {
            if let worktree = page.selected {
                let isCurrent = WorktreesModel.isSame(worktree, as: repository.root)
                VStack(alignment: .leading, spacing: 0) {
                    AppKitPane(make: { WorktreeTitleBar(repository: repository) }, update: { $0.show(worktree, isCurrent: isCurrent) })
                        .id(ObjectIdentifier(repository))
                        .frame(height: 40)
                    UDPaneDivider(.horizontal)
                    switch page.detailTab {
                    case .overview:
                        AppKitPane(make: { WorktreeOverviewView(window: window, repository: repository, worktree: worktree) }, update: { $0.show(worktree) })
                            .id("\(ObjectIdentifier(repository)) \(worktree.path)")
                    case .changes:
                        WorktreeChangesSection(repository: repository, changes: page.changes, isCurrent: isCurrent)
                    case .commits:
                        WorktreeCommitsSection(repository: repository, worktree: worktree)
                    case .graph:
                        WorktreeGraphSection(repository: repository, worktree: worktree)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            } else {
                AppKitPane { PlaceholderView(symbol: "macwindow.on.rectangle", title: String(localized: "选择左侧的工作树查看详情；双击在本窗口打开")) }
            }
        }
        .onChange(of: loadKey, initial: true) { repository.refreshWorktreeDetail() }
    }
}

/// 各标签共用的头：左边是工作树名与状态标签（「概览」自己有标题行，这里不重复），右边是基准分支与标签。
private final class WorktreeTitleBar: NSView {
    private let name = UDLabel(style: .emphasis, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let badges = UDDialogStack.row([], spacing: UD.Space.xs)
    private var shownBadges: [WorktreeBadge] = []
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        let page = repository.worktreesPage
        let tabs = UDSegmentedView(selection: page.detailTab, options: Self.options(page)) { page.detailTab = $0 }
        tabs.setAccessibilityIdentifier("worktree-detail-tabs")
        pin(UDDialogStack.row([name, badges, UDDialogStack.spacer(), WorktreeBaseTrigger(repository: repository), tabs], spacing: UD.Space.sm), vertical: 0, horizontal: UD.Space.lg)
        var labels = tabs.options.map(\.label)
        observation = UDObservation { [weak self] in
            let options = Self.options(page)
            if options.map(\.label) != labels {
                labels = options.map(\.label)
                tabs.options = options
            }
            tabs.selection = page.detailTab
            self?.name.isHidden = page.detailTab == .overview
            self?.badges.isHidden = page.detailTab == .overview
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ worktree: GitWorktree, isCurrent: Bool) {
        name.text = worktree.displayName
        name.toolTip = worktree.displayName
        let shown = WorktreeBadge.badges(for: worktree, isCurrent: isCurrent)
        guard shown != shownBadges else { return }
        shownBadges = shown
        badges.arrangedSubviews.forEach { $0.removeFromSuperview() }
        shown.map(WorktreeBadge.view).forEach(badges.addArrangedSubview)
    }

    private static func options(_ page: WorktreesModel) -> [(value: WorktreeDetailTab, label: String)] {
        WorktreeDetailTab.allCases.map { tab in
            let count = page.changes.phase == .loaded ? page.changes.itemCount : 0
            let title = switch tab {
            case .overview: String(localized: "概览")
            case .changes: count > 0 ? String(localized: "改动 \(count)") : String(localized: "改动")
            case .commits: String(localized: "提交")
            case .graph: String(localized: "图谱")
            }
            return (tab, title)
        }
    }
}

// MARK: - 基准分支

/// 「相对 main」：选基准分支（默认分支或任意本地 / 远端分支）。领先落后、「仅本分支」的提交、图谱都相对它。
private final class WorktreeBaseTrigger: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        let page = repository.worktreesPage
        // 借下拉按钮的样子（和右边的详情标签同高），展开的是带搜索的分支面板。
        let button = UDPickerView(selection: "", options: [], height: 30)
        button.toolTip = String(localized: "基准分支")
        button.setAccessibilityRole(.button)
        button.setAccessibilityIdentifier("worktree-base")
        let panel = UDDropdownPanel(width: 300, alignment: .trailing) { panel in
            let title = repository.defaultBranch(hostingDefault: nil).map { String(localized: "默认分支（\($0.displayName)）") } ?? String(localized: "默认分支")
            return BranchFilterPanelView(branches: repository.branches, selected: page.baseOverride, allTitle: title,
                                         caption: String(localized: "领先 / 落后、「仅本分支」的提交与图谱都相对这个分支")) { [weak panel] in
                panel?.close()
                repository.setWorktreeBase($0)
            }
        }
        button.onPress = { [weak button] in button.map(panel.toggle(from:)) }
        pin(button)
        observation = UDObservation {
            let label = repository.worktreeBaseName.map { String(localized: "相对 \($0)") } ?? String(localized: "无基准分支")
            button.buttonLabel = { _ in label }
            button.labelColor = page.baseOverride == nil ? UDNSColor.text2 : UDNSColor.accentInk
            button.setAccessibilityLabel(String(localized: "基准分支：\(label)"))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 提交

/// 「提交」：提交表格（仅本分支 / 完整历史）| 选中提交的详情。
private struct WorktreeCommitsSection: View {
    let repository: RepositoryModel
    let worktree: GitWorktree

    @State private var actions: CommitTableActions?

    private var page: WorktreesModel { repository.worktreesPage }
    private var history: WorktreeHistoryModel { page.history }

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 0) {
                toolbar
                content
            }
            .resizablePane(.worktreeCommits)
            inspector
                .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { attach() }
        .onChange(of: ObjectIdentifier(repository)) { _, _ in attach() }
    }

    private func attach() {
        if actions?.repository !== repository {
            actions = .readOnly(repository) { [weak history = page.history] sha in history?.select(sha: sha) }
        }
    }

    private var toolbar: some View {
        AppKitPane { WorktreeCommitsBar(page: page) }
            .id(ObjectIdentifier(page))
            .frame(height: 36)
    }

    @ViewBuilder
    private var content: some View {
        if worktree.head == nil {
            AppKitPane { PlaceholderView(symbol: "clock", title: String(localized: "裸仓库没有检出的提交")) }
        } else if let message = history.errorMessage, history.list.count == 0 {
            AppKitPane {
                PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: message, titleColor: UDNSColor.danger,
                                button: UDButtonView(String(localized: "重试"), style: .secondary, height: 28) { repository.refreshWorktreeDetail() })
            }
            .id(message)
        } else if !history.hasLoaded {
            AppKitPane { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
        } else if history.list.count == 0 {
            let text = emptyText, page = page
            AppKitPane {
                PlaceholderView(symbol: "clock", title: text, button: page.commitScope == .unique
                    ? UDButtonView(String(localized: "查看完整历史"), style: .secondary, height: 28) { page.commitScope = .all } : nil)
            }
            .id(text)
        } else {
            VStack(spacing: 0) {
                if page.commitScope == .unique, repository.worktreeBaseRef == nil {
                    note(String(localized: "没有默认分支，显示的是完整历史；可在右上角选一个基准分支"))
                }
                HostedCommitTable(
                    repository: repository,
                    list: history.list,
                    selectedSHA: history.selectedSHA,
                    onSelect: { history.select(sha: $0) },
                    onNeedMore: { history.loadMore() },
                    actions: actions
                )
            }
        }
    }

    private var emptyText: String {
        guard page.commitScope == .unique, let base = repository.worktreeBaseName else {
            return String(localized: "还没有任何提交")
        }
        if repository.worktreeIsOnBase(worktree) {
            return String(localized: "此工作树就在基准分支 \(base) 上，没有独有的提交")
        }
        return String(localized: "没有独有的提交：这个工作树的提交都已在 \(base) 里")
    }

    private func note(_ text: String) -> some View {
        AppKitBlock(make: { NoteBlock(style: .label) }, update: { $0.show(text, color: UDNSColor.text3) })
            .padding(.horizontal, UD.Space.md)
            .padding(.bottom, UD.Space.xs)
    }

    @ViewBuilder
    private var inspector: some View {
        if let commit = history.detail.commit {
            CommitInspector(repository: repository, detail: history.detail, commit: commit)
        } else {
            AppKitPane { PlaceholderView(symbol: "clock.arrow.circlepath", title: String(localized: "选择左侧的提交查看详情；双击在图谱中定位")) }
        }
    }
}

/// 「仅本分支 / 完整历史」、读取中、已读到几个。
private final class WorktreeCommitsBar: NSView {
    private var observation: UDObservation?

    init(page: WorktreesModel) {
        super.init(frame: .zero)
        let scope = UDSegmentedView(selection: page.commitScope, options: [(.unique, String(localized: "仅本分支")), (.all, String(localized: "完整历史"))],
                                    font: UDNSFont.font(11, weight: .medium)) { page.commitScope = $0 }
        scope.setAccessibilityIdentifier("worktree-commit-scope")
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        let count = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
        pin(UDDialogStack.row([scope, UDDialogStack.spacer(), spinner, count], spacing: UD.Space.sm), vertical: 0, horizontal: UD.Space.md)
        observation = UDObservation {
            let history = page.history
            scope.selection = page.commitScope
            spinner.isHidden = !history.isLoading
            if history.isLoading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            count.isHidden = !history.hasLoaded || history.list.count == 0
            count.text = history.reachedEnd ? String(localized: "\(history.list.count) 个提交") : String(localized: "已加载 \(history.list.count) 个")
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 图谱

/// 「图谱」：本工作树（HEAD + 基准）或所有工作树（每个 HEAD + 基准）及其祖先 | 选中提交的详情。
private struct WorktreeGraphSection: View {
    let repository: RepositoryModel
    let worktree: GitWorktree

    private var page: WorktreesModel { repository.worktreesPage }

    var body: some View {
        if repository.worktreeGraphRevisions(for: worktree) == nil {
            AppKitPane { PlaceholderView(symbol: "point.3.connected.trianglepath.dotted", title: String(localized: "裸仓库没有检出的提交，没有可画的图谱")) }
        } else {
            HStack(spacing: 0) {
                GraphListColumn(
                    repository: repository,
                    graph: page.graph,
                    retry: { repository.refreshWorktreeDetail() },
                    menu: { GraphMenus.readOnlyMenu(for: $0, repository: repository) },
                    onActivate: { target in
                        if case .worktree(let tip, _) = target { page.selectedPath = tip.path }
                    },
                    worktreeTips: page.graphTips
                ) {
                    [WorktreeGraphScopeControl(page: page)]
                }
                .resizablePane(.worktreeGraph)
                GraphInspectorColumn(repository: repository, detail: page.graph.detail,
                                     hint: String(localized: "选择左侧的提交查看详情"))
                    .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

/// 「本工作树 / 所有工作树」。
private final class WorktreeGraphScopeControl: NSView {
    private var observation: UDObservation?

    init(page: WorktreesModel) {
        super.init(frame: .zero)
        let control = UDSegmentedView(selection: page.graphScope, options: [
            (WorktreeGraphScope.selected, String(localized: "本工作树")), (WorktreeGraphScope.all, String(localized: "所有工作树")),
        ], font: UDNSFont.font(11, weight: .medium)) { page.graphScope = $0 }
        control.setAccessibilityIdentifier("worktree-graph-scope")
        pin(control)
        observation = UDObservation { control.selection = page.graphScope }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 改动

/// 「改动」：选中工作树未提交的改动的只读预览。左边是文件列表（与历史 / 图谱同一套行，按已暂存 /
/// 未暂存 / 未跟踪分区），点一个文件在右边显示 diff（只读：没有按行暂存、没有暂存 / 丢弃按钮）。
private struct WorktreeChangesSection: View {
    let repository: RepositoryModel
    let changes: WorktreeChangesModel
    let isCurrent: Bool

    /// 上下排时列表最高这么高，再多就在列表里滚（diff 留在下面）。
    private static let maxListHeight: CGFloat = 260

    /// 分到的宽度放得下两列（还没量到时按两列排）。只存这个判断、不存原始宽度：拖栏宽 / 缩放窗口时
    /// 每一像素都写一次 `@State` 会让整块（提交头、文件列表、diff）跟着重算。
    @State private var twoColumns = true

    var body: some View {
        if changes.itemCount > 0 {
            // 与图谱 / 分支页的提交详情同一版式：文件（可拖宽）| diff 两列；栏宽放不下两列时退回上下排。
            Group {
                if twoColumns {
                    HStack(spacing: 0) {
                        listColumn
                            .frame(maxHeight: .infinity, alignment: .top)
                            .resizablePane(.commitFiles)
                        diff(hint: String(localized: "选择左侧的文件查看改动"))
                            .frame(minWidth: CommitInspector.minDiffWidth, maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        listColumn.frame(height: listHeight)
                        UDPaneDivider(.horizontal)
                        diff(hint: String(localized: "选择上方的文件查看改动"))
                    }
                }
            }
            // 量分到的宽度，不让两列的最小宽撑开外框（同 `CommitInspector`）。
            .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .onGeometryChange(for: Bool.self) { CommitInspector.fitsTwoColumns($0.size.width) } action: { twoColumns = $0 }
        } else {
            fileList
        }
    }

    private var listColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            fileList
            if !isCurrent {
                AppKitBlock(make: { NoteBlock(style: .label) }, update: { $0.show(String(localized: "只读预览：在本窗口打开后可暂存和提交"), color: UDNSColor.text3) })
                    .padding(.horizontal, UD.Space.lg)
                    .padding(.vertical, UD.Space.xs)
            }
        }
    }

    private func diff(hint: String) -> some View {
        DiffContentView(
            slot: changes.diff,
            onForceLoad: { changes.diff.forceLoad(client: repository.client) },
            emptyHint: hint,
            header: DiffToolbarHeader(item: changes.selectedItem)
        )
        .padding(UD.Space.md)
    }

    private var fileList: some View {
        CommitFileList(
            // 右键菜单按本窗口仓库的工作区找文件：别的工作树的文件不挂菜单。
            repository: isCurrent ? repository : nil,
            title: String(localized: "未提交的改动"),
            groups: groups,
            isLoading: changes.phase == .loading,
            errorMessage: errorMessage,
            note: note,
            selectedID: changes.selectedID
        ) { item in
            changes.select(item)
        }
    }

    private var groups: [FileListGroup<ChangeItem>]? {
        guard changes.phase == .loaded else { return nil }
        return changes.sections.map { FileListGroup(title: $0.kind.title, entries: $0.items) }
    }

    private var errorMessage: String? {
        if case .failed(let message) = changes.phase { return message }
        return nil
    }

    private var note: String? {
        switch changes.phase {
        case .unavailable(let reason): reason
        case .loaded where changes.itemCount == 0: String(localized: "工作区干净，没有未提交的改动")
        default: nil
        }
    }

    /// 按行数估的列表高度（标题行 + 分区标题 + 文件行），封顶 `maxListHeight`。
    private var listHeight: CGFloat {
        let estimate = 38 + CGFloat(changes.sections.count) * 29 + CGFloat(changes.itemCount) * 27
        return min(estimate, Self.maxListHeight)
    }
}
