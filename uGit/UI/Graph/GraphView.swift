import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// Git Graph 页：图谱表格（可拖宽）| 选中提交的信息、改动文件与 diff。
struct GraphView: View {
    let repository: RepositoryModel

    private var graph: GraphModel { repository.graph }

    var body: some View {
        HStack(spacing: 0) {
            GraphListColumn(
                repository: repository,
                graph: graph,
                retry: { graph.reload(repository.graphSource) },
                menu: { GraphMenus.menu(for: $0, repository: repository) },
                onActivate: { GraphMenus.activate($0, repository: repository) },
                worktreeTips: repository.worktreesPage.graphTips
            ) {
                [UDLabel(String(localized: "图谱"), style: .emphasis, lines: 1), BranchFilterTrigger(repository: repository)]
            }
            .id(ObjectIdentifier(repository))
            .resizablePane(.graphList)
            // 详情栏至少留 260：窗口窄或开着右侧助手面板时，压的是图谱栏（见 `resizablePane`）。
            GraphInspectorColumn(repository: repository, detail: graph.detail)
                .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { repository.ensureGraphLoaded() }
    }
}

// MARK: - 图谱列

/// 图谱表格一栏：头部（标题与过滤由调用方给）+ 搜索 + 表格 + 底部计数。图谱页与工作树页的「图谱」标签共用，
/// 各自给自己的 `GraphModel` 和右键菜单。
struct GraphListColumn: View {
    let repository: RepositoryModel
    let graph: GraphModel
    let retry: () -> Void
    let menu: (GraphHitTarget) -> NSMenu?
    let onActivate: (GraphHitTarget) -> Void
    /// 别的工作树的 HEAD（挂工作树芯片）。
    var worktreeTips: GraphWorktreeTips = .empty
    let header: () -> [NSView]

    @Environment(HostingServices.self) private var hosting: HostingServices?

    var body: some View {
        AppKitPane(make: {
            GraphListView(graph: graph, header: header(), retry: retry) { tips in
                GraphRows(repository: repository, graph: graph, hosting: hosting, menu: menu, onActivate: onActivate, tips: tips)
            }
        }, update: { if $0.tips.value !== worktreeTips { $0.tips.value = worktreeTips } })
    }
}

final class GraphListView: NSView {
    let tips = DialogState(GraphWorktreeTips.empty)
    private var observation: UDObservation?

    fileprivate init(graph: GraphModel, header: [NSView], retry: @escaping () -> Void, rows: (DialogState<GraphWorktreeTips>) -> GraphRows) {
        super.init(frame: .zero)
        let search = UDSearchFieldView(placeholder: String(localized: "搜索 SHA、标题、作者、引用"), showsHotkeyChip: false, showsFocusRing: false) {
            graph.setSearchText($0)
        }
        search.setAccessibilityIdentifier("graph-search")
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        let column = ListColumnView(header: header + [UDDialogStack.spacer(), spinner], blocks: [search])
        let footer = UDLabel(style: .label, color: UDNSColor.text4, lines: 1, yieldsWidth: true)
        for view in [column, footer] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor), column.trailingAnchor.constraint(equalTo: trailingAnchor), column.topAnchor.constraint(equalTo: topAnchor),
            column.bottomAnchor.constraint(equalTo: footer.topAnchor, constant: -4),
            footer.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.lg), footer.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.lg),
            footer.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -4),
        ])
        let list = rows(tips)
        observation = UDObservation {
            search.text = graph.searchText
            spinner.isHidden = !graph.isLoading
            if graph.isLoading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            footer.text = Self.footerText(graph)
            if graph.snapshot.rowCount > 0 {
                column.showList(list)
            } else if let message = graph.errorMessage {
                column.show(["failed", message]) {
                    PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: message, titleColor: UDNSColor.danger,
                                    button: UDButtonView(String(localized: "重试"), style: .secondary, height: 28, onPress: retry))
                }
            } else if !graph.hasLoaded {
                column.show("loading") { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
            } else if graph.isSearching {
                let text = String(localized: "已加载的 \(graph.loadedCount) 个提交中没有匹配「\(graph.searchText)」的提交"), hasMore = !graph.reachedEnd
                column.show([text, String(hasMore)]) {
                    PlaceholderView(symbol: "magnifyingglass", title: text, button: hasMore
                        ? UDButtonView(String(localized: "再加载 \(GraphModel.batchSize) 个提交"), style: .secondary, height: 28) { graph.loadMore() } : nil)
                }
            } else {
                column.show("empty") { PlaceholderView(symbol: "point.3.connected.trianglepath.dotted", title: String(localized: "还没有任何提交")) }
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func footerText(_ graph: GraphModel) -> String {
        let loaded = graph.loadedCount
        let tail = graph.reachedEnd ? String(localized: "已全部加载") : String(localized: "滚动到底部加载更多")
        if graph.isSearching {
            return String(localized: "\(graph.snapshot.rowCount) 个匹配 · 已加载 \(loaded) 个提交 · \(tail)")
        }
        return String(localized: "已加载 \(loaded) 个提交 · \(tail)")
    }
}

private struct GraphRows: View {
    let repository: RepositoryModel
    let graph: GraphModel
    let hosting: HostingServices?
    let menu: (GraphHitTarget) -> NSMenu?
    let onActivate: (GraphHitTarget) -> Void
    let tips: DialogState<GraphWorktreeTips>

    @State private var avatarSource = CommitAvatarProvider()

    /// 有托管服务时绑好头像来源（作者 + 共同作者）；没有（测试里）就不画头像。
    private var avatarProvider: CommitAvatarProvider? {
        guard let hosting else { return nil }
        avatarSource.bind(store: hosting.avatars, model: hosting.model(for: repository))
        return avatarSource
    }

    var body: some View {
        GraphTableView(
            snapshot: graph.snapshot,
            selectedSHA: graph.selectedSHA,
            onSelect: { graph.select(sha: $0) },
            onNeedMore: { graph.loadMore() },
            menu: menu,
            onActivate: onActivate,
            avatars: avatarProvider,
            avatarsVersion: hosting?.avatars.version ?? 0,
            worktreeTips: tips.value
        )
    }
}

/// 按分支过滤：全部分支，或某个本地 / 远端分支及其祖先。下拉顶部可搜索（分支多时一屏翻不完），名字单行、中间省略。
private final class BranchFilterTrigger: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        let graph = repository.graph
        let trigger = UDDropdownTriggerView(systemImage: "line.3.horizontal.decrease", style: .note)
        trigger.setAccessibilityIdentifier("graph-branch-filter")
        let panel = UDDropdownPanel(width: 300) { panel in
            BranchFilterPanelView(branches: repository.branches, selected: graph.branchFilter) { [weak panel] in
                panel?.close()
                graph.setBranchFilter($0)
            }
        }
        trigger.onPress = { [weak trigger] in trigger.map(panel.toggle(from:)) }
        panel.onOpenChange = { [weak trigger] in trigger?.isOpen = $0 }
        pin(trigger)
        observation = UDObservation {
            let filter = graph.branchFilter
            let label = filter.map { ref in repository.branches.first { $0.refName == ref }?.displayName ?? ref } ?? String(localized: "全部分支")
            trigger.title = label
            trigger.titleColor = filter == nil ? UDNSColor.text3 : UDNSColor.accentInk
            trigger.setAccessibilityLabel(String(localized: "分支过滤：\(label)"))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 详情列

/// 选中提交：头部在上，下面改动文件 | diff 两列（`CommitInspector`，分支页同用）。工作树页的「图谱」标签也用。
struct GraphInspectorColumn: View {
    let repository: RepositoryModel
    let detail: CommitDetailModel
    var hint = String(localized: "选择左侧的提交查看详情；右键点击提交或分支标记可执行更多操作")

    var body: some View {
        if let commit = detail.commit {
            CommitInspector(repository: repository, detail: detail, commit: commit)
        } else {
            AppKitPane { PlaceholderView(symbol: "point.3.connected.trianglepath.dotted", title: hint) }
        }
    }
}
