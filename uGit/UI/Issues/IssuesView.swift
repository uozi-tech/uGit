import AppKit
import HostingKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// Issue 页：当前仓库在 GitHub / Gitea 上的 Issue 列表（进行中 / 已关闭；按关键字、标签、指派给我 / 我创建的筛选）|
/// 选中 Issue 的详情（`IssueDetailColumn`：标签 / 负责人 / 里程碑、正文、评论与回复、关闭 / 重新打开、编辑）。
/// 左上「+」在应用内新建（可一起选标签、负责人、里程碑）。
///
/// 托管位置的解析、列表头 / 行底 / 加载更多、详情的讨论与编辑都和 PR 页共用（`UI/Hosting`）。
struct IssuesView: View {
    let repository: RepositoryModel
    @Environment(HostingServices.self) private var hosting

    var body: some View {
        let model = hosting.model(for: repository)
        IssuesContent(model: model, repository: repository)
            .task(id: model.syncKey) { await model.syncTarget() }
    }
}

private struct IssuesContent: View {
    let model: RepositoryHostingModel
    let repository: RepositoryModel

    @State private var isCreating = false

    var body: some View {
        HostingResolutionGate(model: model, feature: "Issue", items: "Issue") {
            HostingEmptyState(
                symbol: "icloud.and.arrow.up",
                title: String(localized: "仓库还没有远端"),
                message: String(localized: "在 PR 页把仓库发布到 GitHub 或 Gitea 后，这里会显示它的 Issue。")
            )
        } ready: { context in
            let issues = model.issues
            if issues.isDisabled {
                HostingEmptyState(
                    symbol: HostingIssue.State.open.symbol,
                    title: String(localized: "该仓库关闭了 Issue"),
                    message: String(localized: "\(context.owner)/\(context.name) 在 \(context.target.hostLabel) 上没有启用 Issue 功能，可以在仓库设置里打开。")
                )
            } else {
                HStack(spacing: 0) {
                    AppKitPane { IssueListColumn(issues: issues, context: context, onCreate: { isCreating = true }) }
                        .id("\(ObjectIdentifier(issues)) \(context.owner)/\(context.name)")
                        .frame(width: 340)
                    UDPaneDivider()
                    LayoutBarrier { IssueDetailColumn(repository: repository, issues: issues) }
                }
                .onAppear { issues.load() }
                .overlay {
                    if isCreating {
                        CreateIssueForm(issues: issues, onClose: { isCreating = false })
                    } else {
                        // 没有草稿时什么都不画；不在这里判断草稿，免得编辑框每敲一个字整页（含列表栏）重算。
                        HostingEditSheet(
                            thread: issues.detail.thread,
                            titlePlaceholder: String(localized: "Issue 标题"),
                            bodyPlaceholder: String(localized: "描述问题或需求（支持 Markdown）")
                        )
                    }
                }
            }
        }
    }
}

// MARK: - 列表

private final class IssueListColumn: NSView {
    private var observation: UDObservation?

    init(issues: IssuesModel, context: RepositoryHostingModel.Context, onCreate: @escaping () -> Void) {
        super.init(frame: .zero)
        let filter = UDSegmentedView(selection: issues.filter, options: HostingIssue.State.allCases.map { ($0, $0.title) }, fillsWidth: true) { issues.filter = $0 }
        filter.setAccessibilityIdentifier("issue-filter")
        let column = HostingListColumnView(title: "Issue", context: context, createHelp: String(localized: "新建 Issue"),
                                           blocks: [filter, IssueFilterBar(issues: issues)], onRefresh: { issues.refresh() }, onCreate: onCreate)
        pin(column)
        observation = UDObservation {
            filter.selection = issues.filter
            let current = issues.current, isEmpty = issues.listed.isEmpty
            let state: HostingListColumnView.State = if let error = current.error, isEmpty {
                .failed(error, fix: issues.currentFix)
            } else if !current.loaded {
                .loading
            } else {
                isEmpty ? .empty(Self.emptyText(issues)) : .list
            }
            column.show(state, isRefreshing: current.isLoading, list: IssueRows(issues: issues))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func emptyText(_ issues: IssuesModel) -> String {
        if issues.isFiltered {
            return issues.filter == .open ? String(localized: "没有符合筛选条件的进行中 Issue") : String(localized: "没有符合筛选条件的已关闭 Issue")
        }
        return issues.filter == .open ? String(localized: "没有进行中的 Issue") : String(localized: "没有已关闭的 Issue")
    }
}

private struct IssueRows: View {
    let issues: IssuesModel

    var body: some View {
        HostingItemList(
            items: issues.listed, number: \.number, height: IssueRow.height,
            row: { IssueRow.row($0, selected: issues.selectedIssue?.number == $0.number) },
            onSelect: { issues.select($0) },
            accessibilityLabel: String(localized: "Issue 列表"),
            hasMore: issues.current.hasMore
        ) {
            HostingLoadMoreRow(loadingLabel: String(localized: "正在加载更多 Issue"), page: { issues.current.page }, error: { issues.current.moreError }, loadMore: { issues.loadMore() })
        }
    }
}

/// 列表上方的筛选：一行搜索框（停手 0.4 秒再查）+ 标签、范围（全部 / 指派给我 / 我创建的）两个图标按钮；
/// 有标签 / 范围筛选时下面多一行可单独移除的条件和「清除」。
private final class IssueFilterBar: NSView {
    private static let debounce: Duration = .milliseconds(400)

    private let issues: IssuesModel
    private var pendingSearch: Task<Void, Never>?
    private var observation: UDObservation?

    init(issues: IssuesModel) {
        self.issues = issues
        super.init(frame: .zero)
        let search = UDSearchFieldView(placeholder: String(localized: "搜索 Issue"), showsHotkeyChip: false) { [weak self] in self?.search($0) }
        search.setAccessibilityIdentifier("issue-search")

        func menuButton(_ help: String, id: String, menu: UDDropdownMenu, onOpen: @escaping () -> Void = {}) -> UDIconButtonView {
            let button = UDIconButtonView(systemImage: "tag", accessibilityName: help)
            button.toolTip = help
            button.setAccessibilityIdentifier(id)
            button.onPress = { [weak button] in
                guard let button else { return }
                if !menu.isOpen { onOpen() }
                menu.toggle(from: button)
            }
            return button
        }
        // 第一次展开时才读标签；读到后开着的菜单自己更新。
        let labels = menuButton(String(localized: "按标签筛选"), id: "issue-label-filter",
                                menu: UDDropdownMenu(width: 240, head: String(localized: "按标签筛选"), alignment: .trailing) { Self.labelItems(issues) },
                                onOpen: { issues.loadLabels() })
        let scope = menuButton(String(localized: "按负责人 / 作者筛选"), id: "issue-scope-filter", menu: UDDropdownMenu(width: 160, alignment: .trailing) {
            IssuesModel.Scope.allCases.map { scope in UDMenuItem(label: scope.title, active: issues.scope == scope) { issues.scope = scope } }
        })

        let labelChip = FilterChipView(help: String(localized: "移除标签筛选")) { issues.labelFilter = nil }
        let scopeChip = FilterChipView(help: String(localized: "移除范围筛选")) { issues.scope = .all }
        let clear = UDButtonView(String(localized: "清除"), style: .ghost, height: 22) { [weak self] in
            self?.pendingSearch?.cancel()
            search.text = ""
            issues.clearFilters()
        }
        clear.setAccessibilityIdentifier("issue-filter-clear")
        let active = UDDialogStack.row([labelChip, scopeChip, UDDialogStack.spacer(), clear], spacing: UD.Space.xs)
        pin(UDDialogStack.group([UDDialogStack.row([search, labels, scope], spacing: UD.Space.xs), active], spacing: UD.Space.xs))

        var lastSearch = issues.searchText
        search.text = lastSearch
        observation = UDObservation {
            // 换仓库 / 清除筛选时模型清了关键字，输入框跟着清；自己正在打的字不被旧值盖掉。
            if issues.searchText != lastSearch {
                lastSearch = issues.searchText
                if search.text != lastSearch { search.text = lastSearch }
            }
            let hasLabel = issues.labelFilter != nil, hasScope = issues.scope != .all
            labels.systemImage = hasLabel ? "tag.fill" : "tag"
            labels.style = hasLabel ? .filled : .plain
            scope.systemImage = hasScope ? "person.fill" : "person"
            scope.style = hasScope ? .filled : .plain
            labelChip.isHidden = !hasLabel
            labelChip.title = issues.labelFilter ?? ""
            scopeChip.isHidden = !hasScope
            scopeChip.title = issues.scope.title
            active.isHidden = !hasLabel && !hasScope
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit { pendingSearch?.cancel() }

    private func search(_ text: String) {
        pendingSearch?.cancel()
        guard text != issues.searchText else { return }
        pendingSearch = Task { [issues] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            issues.searchText = text
        }
    }

    private static func labelItems(_ issues: IssuesModel) -> [UDMenuItem] {
        let options = issues.labelOptions
        var items = [UDMenuItem(label: String(localized: "全部标签"), active: issues.labelFilter == nil) { issues.labelFilter = nil }]
        switch options.load {
        case .failed(let message) where options.items.isEmpty:
            items.append(UDMenuItem(label: String(localized: "读取标签失败：\(message)"), systemImage: "exclamationmark.triangle"))
            items.append(UDMenuItem(label: String(localized: "重试"), systemImage: "arrow.clockwise") { issues.loadLabels(force: true) })
        case .loaded where options.items.isEmpty:
            items.append(UDMenuItem(label: String(localized: "仓库还没有标签")))
        default:
            if options.items.isEmpty {
                items.append(UDMenuItem(label: String(localized: "正在读取标签…")))
            }
        }
        items += options.items.map { label in
            UDMenuItem(label: label.name, dotColor: IssueLabelColor.color(label.color), active: issues.labelFilter == label.name) {
                issues.labelFilter = label.name
            }
        }
        return items
    }
}

/// 一个生效中的筛选条件：强调色淡底胶囊 + 名字 + ×（点一下移除）。
private final class FilterChipView: NSView {
    var title = "" {
        didSet {
            label.text = title
            press.setAccessibilityLabel("\(title)，\(help)")
        }
    }

    private let help: String
    private let label = UDLabel(style: UDTextStyle(size: 11.5, line: 16, weight: .medium), lines: 1, yieldsWidth: true)
    private let press: PressableView
    private var accent: UDObservation?

    init(help: String, onRemove: @escaping () -> Void) {
        self.help = help
        let mark = UDSymbolView("xmark", size: 8.5, weight: .bold)
        press = PressableView(UDDialogStack.row([label, mark], spacing: 3))
        super.init(frame: .zero)
        press.onPress = onRemove
        press.toolTip = help
        pin(press, vertical: 0, horizontal: UD.Space.sm)
        heightAnchor.constraint(equalToConstant: 22).isActive = true
        accent = UDObservation { [weak self] in
            self?.label.color = UDNSColor.accentInk
            mark.color = UDNSColor.accentInk
            self?.needsDisplay = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 两头的留白也算在可点区域里。
    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? press : nil }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.accentTint.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: bounds.height / 2, yRadius: bounds.height / 2).fill()
    }
}

/// Issue 行：状态图标、标题（最多两行）、编号 · 作者 · 时间 + 负责人头像（最多叠 3 个）+ 评论数、
/// 标签（GitHub 样式的小号胶囊，最多 4 个，多的写「+N」；完整的在详情里）。
enum IssueRow {
    private static let labelFont = DrawFont.system(10.5, .medium)
    private static let moreFont = DrawFont.system(10.5)
    private static let countFont = DrawFont.mono(10.5)
    private static let avatarSize: CGFloat = 15
    private static let labelHeight: CGFloat = 17
    private static let iconWidth: CGFloat = 16
    private static let maxLabels = 4
    private static let maxAvatars = 3

    static func height(_ issue: HostingIssue, width: CGFloat) -> CGFloat {
        let style = HostingListRowStyle.self
        var height = style.verticalPadding * 2 + NativeRowPainter.height(title(issue), width: width - iconWidth - UD.Space.sm)
            + style.linePitch + max(style.metaHeight, issue.assignees.isEmpty ? 0 : avatarSize)
        if !issue.labels.isEmpty { height += style.linePitch + labelHeight }
        return height
    }

    private static func title(_ issue: HostingIssue) -> NativeRowText {
        .init(string: issue.title, font: HostingListRowStyle.titleFont, color: NativeRowInk.text, maxLines: 2)
    }

    static func row(_ issue: HostingIssue, selected: Bool) -> NativeRow {
        let metaText = HostingRowMeta.text(issue)
        var meta = HostingListRowStyle.meta(number: issue.number, text: metaText)
        var spoken = [issue.stateTitle, issue.title, "#\(issue.number)", metaText]
        if !issue.assignees.isEmpty {
            let names = issue.assignees.map(\.login).formatted(.list(type: .and))
            meta.append(.avatars(.init(people: issue.assignees.prefix(maxAvatars).map { .init(url: $0.avatarURL, fallback: $0.login) },
                                       size: avatarSize, overlap: 4, toolTip: names)))
            if issue.assignees.count > maxAvatars {
                meta.append(.text(.init(string: "+\(issue.assignees.count - maxAvatars)", font: DrawFont.system(10), color: NativeRowInk.text3, priority: 1)))
            }
            spoken.append(String(localized: "负责人：\(names)"))
        }
        if issue.commentCount > 0 {
            let count = "\(issue.commentCount)"
            meta.append(.symbol(.init(name: "bubble.left", size: 9.5, color: NativeRowInk.text3, width: 12)))
            meta.append(.gap(2 - UD.Space.xs * 2)) // 图标和数字离 2pt
            meta.append(.text(.init(string: count, font: countFont, color: NativeRowInk.text3, priority: 1)))
            spoken.append(count)
        }
        var lines: [[NativeRow.Item]] = [[.text(title(issue))], meta]
        if !issue.labels.isEmpty {
            var labels = issue.labels.prefix(maxLabels).map(pill)
            if issue.labels.count > maxLabels {
                labels.append(.text(.init(string: "+\(issue.labels.count - maxLabels)", font: moreFont, color: NativeRowInk.text3, priority: 1)))
            }
            lines.append(labels)
            spoken += issue.labels.prefix(maxLabels).map(\.name)
        }
        return HostingListRowStyle.row([
            .symbol(.init(name: issue.stateSymbol, size: 13, weight: .medium, color: NSColor(issue.stateTint), width: iconWidth, topOffset: 1)),
            .lines(lines),
        ], selected: selected, accessibility: .init(
            label: spoken.joined(separator: "，"), identifier: "issue-row:\(issue.number)", isSelected: selected))
    }

    static func pill(_ label: HostingLabel) -> NativeRow.Item {
        let style = IssueLabelColor.style(label.color)
        return .chip(.init(string: label.name, font: labelFont, color: NSColor(style.text), fill: NSColor(style.fill), height: labelHeight,
                           radius: labelHeight / 2, padding: 6, stroke: NSColor(style.stroke), isFlexible: true,
                           toolTip: label.description ?? label.name))
    }
}

extension HostingIssue.State {
    var tint: Color { self == .open ? UD.success : UD.accentViolet }
}

extension HostingIssue {
    /// 已关闭但不算完成（不计划、重复）用灰色，与 GitHub 一致。
    var stateTint: Color { isClosedWithoutCompletion ? UD.text3 : state.tint }
}

// MARK: - 新建

/// 应用内新建 Issue（GitHub 与 Gitea 都走 API）。版式同编辑标题正文的弹窗；对仓库有写权限时下面可以一起选
/// 标签、负责人、里程碑（没有权限时平台会忽略或拒绝，所以不给）。
private struct CreateIssueForm: View {
    let issues: IssuesModel
    let onClose: () -> Void

    @State private var draft = DialogState(CreateIssueRequestDraft())
    @State private var submission = DialogState(DialogSubmission())

    var body: some View {
        let cancel = { if !submission.value.isRunning { onClose() } }
        AppKitModal(id: 0, width: TitleBodyDialog.width, onDismiss: cancel) {
            TitleBodyDialog.content(
                heading: String(localized: "新建 Issue"), titlePlaceholder: String(localized: "Issue 标题"),
                bodyPlaceholder: String(localized: "描述问题或需求（支持 Markdown，可选）"), title: "", body: "",
                wording: .init(confirm: String(localized: "创建 Issue"), busy: String(localized: "正在创建…"), errorPrefix: String(localized: "创建失败")),
                accessory: issues.canTriage ? metadata : nil,
                onEdit: { title, body in
                    draft.value.title = title
                    draft.value.body = body
                },
                status: { .init(canSave: !draft.value.trimmedTitle.isEmpty, isSaving: submission.value.isRunning, error: submission.value.error) },
                onCancel: cancel, onSave: submit)
        }
    }

    /// 选的都先记在表单里，创建时一起发。
    private var metadata: NSView {
        IssueMetadataView(issues: issues, source: .init(
            labels: { [draft] in draft.value.labels }, assignees: { [draft] in draft.value.assignees }, milestone: { [draft] in draft.value.milestone },
            toggleLabel: { [draft] in IssueMetadataSource.toggle($0, in: &draft.value.labels, matching: IssueMetadataSource.isSame) },
            toggleAssignee: { [draft] in IssueMetadataSource.toggle($0, in: &draft.value.assignees, matching: IssueMetadataSource.isSame) },
            setMilestone: { [draft] in draft.value.milestone = $0 },
            canEdit: { [submission] in !submission.value.isRunning }, identifier: "create-issue"), spacing: UD.Space.xs)
    }

    private func submit() {
        let draft = draft.value
        guard !draft.trimmedTitle.isEmpty else { return }
        submission.run({
            try await issues.createIssue(CreateIssueRequest(
                title: draft.trimmedTitle, body: draft.body, labels: draft.labels, assignees: draft.assignees.map(\.login), milestone: draft.milestone?.id))
        }, onSuccess: onClose)
    }
}

/// 新建 Issue 填到一半的内容。
private struct CreateIssueRequestDraft {
    var title = ""
    var body = ""
    var labels: [HostingLabel] = []
    var assignees: [HostingUser] = []
    var milestone: HostingMilestone?

    var trimmedTitle: String { title.trimmingCharacters(in: .whitespacesAndNewlines) }
}
