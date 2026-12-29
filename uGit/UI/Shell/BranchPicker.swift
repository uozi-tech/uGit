import AppKit
import GitKit
import HostingKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 标题栏分支下拉的候选（纯逻辑，可单测），分组照 GitHub Desktop `groupBranches`：
///
/// - 默认分支：remote 记录的默认分支（`origin/HEAD`）→ 托管平台的默认分支 → 本地的 main / master；
///   有同名本地分支用本地的，否则用远端的；
/// - 最近：reflog 里最近检出过、现在还在的本地分支（不含默认分支）；
/// - 其他：其余本地分支（按最近提交倒序），再接没被跟踪、也没有同名本地分支的远端分支（点即检出成本地分支）；
/// - 过滤：分支名（远端含 `origin/` 前缀）不区分大小写的子串匹配，三组都过滤。
nonisolated enum BranchPickerFilter {
    /// 默认分支的约定名（按优先级）：没有 `origin/HEAD`、托管平台也没说时按它认；清理的基准候选也从它起排。
    static let conventionalDefaultNames = ["main", "master"]

    struct Result: Equatable {
        var defaultBranch: GitBranch?
        var recent: [GitBranch]
        var other: [GitBranch]
        var isEmpty: Bool { defaultBranch == nil && recent.isEmpty && other.isEmpty }
    }

    /// 默认分支名：按优先级取第一个存在的。
    static func defaultBranchName(remoteDefault: String?, hostingDefault: String?, branches: [GitBranch]) -> String? {
        let names = Set(branches.map(\.name))
        for candidate in [remoteDefault, hostingDefault] + conventionalDefaultNames.map(Optional.some) {
            if let candidate, names.contains(candidate) { return candidate }
        }
        return nil
    }

    static func filter(_ branches: [GitBranch], recentNames: [String] = [], defaultName: String? = nil, query: String) -> Result {
        let name = NameFilter(query)
        func matches(_ branch: GitBranch) -> Bool { name.matches(branch.displayName) }
        let newest: (GitBranch, GitBranch) -> Bool = {
            ($0.committerDate ?? .distantPast) > ($1.committerDate ?? .distantPast)
        }
        let locals = branches.filter { !$0.isRemote }
        let trackedUpstreams = Set(locals.compactMap(\.upstream))
        let localByName = Dictionary(locals.map { ($0.name, $0) }, uniquingKeysWith: { first, _ in first })
        let remotes = branches.filter { $0.isRemote && !trackedUpstreams.contains($0.displayName) && localByName[$0.name] == nil }

        let defaultBranch = defaultName.flatMap { name in localByName[name] ?? remotes.first { $0.name == name } }
        var used = Set(defaultBranch.map { [$0.refName] } ?? [])
        let recent = recentNames.compactMap { localByName[$0] }.filter { used.insert($0.refName).inserted }
        // 先过滤再排序（排序是稳定的，结果一样）：几千个分支时每敲一个字少排一遍。
        let isOther: (GitBranch) -> Bool = { !used.contains($0.refName) && matches($0) }
        let other = locals.filter(isOther).sorted(by: newest) + remotes.filter(isOther).sorted(by: newest)
        return Result(
            defaultBranch: defaultBranch.flatMap { matches($0) ? $0 : nil },
            recent: recent.filter(matches),
            other: other
        )
    }
}

/// 标题栏的当前分支：点开是分支下拉（照 GitHub Desktop 的分支下拉）。
///
/// 两个页签：「分支」——过滤框 + 新建分支，分组为默认分支 / 最近 / 其他；「拉取请求」——当前仓库在
/// GitHub / Gitea 上的 open PR，点一个即检出。底部「管理分支」进分支页。
/// 切换走 `requestSwitch`：工作区有改动时照常先问「带走 / 留下」（弹窗挂在主窗口上，从哪里发起都一样）。
struct BranchSelector: View {
    let window: WindowModel
    let repository: RepositoryModel
    let branch: String
    @Environment(\.titleBarIsActive) private var isActive
    /// 测试宿主里可能没有注入；没有就不显示「拉取请求」页签。
    @Environment(HostingServices.self) private var hosting: HostingServices?

    var body: some View {
        AppKitIntrinsic(make: { BranchSelectorView(window: window, repository: repository, hostingModel: hosting?.model(for: repository)) },
                        update: { $0.isActive = isActive })
            .id(ObjectIdentifier(repository))
    }
}

private final class BranchSelectorView: NSView {
    var isActive = true { didSet { trigger.titleColor = NSColor(TitleBarStyle.secondary(isActive)) } }

    private let trigger = UDDropdownTriggerView(systemImage: "arrow.triangle.branch", style: .code)
    private let panel: UDDropdownPanel
    private var observation: UDObservation?

    init(window: WindowModel, repository: RepositoryModel, hostingModel: RepositoryHostingModel?) {
        panel = UDDropdownPanel(width: 360) { panel in
            BranchPickerView(window: window, repository: repository, hostingModel: hostingModel, close: { [weak panel] in panel?.close() })
        }
        super.init(frame: .zero)
        trigger.toolTip = String(localized: "切换分支")
        trigger.onPress = { [weak self] in self.map { $0.panel.toggle(from: $0.trigger) } }
        panel.onOpenChange = { [weak self] in self?.trigger.isOpen = $0 }
        pin(trigger)
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let branch = repository.branchLabel ?? ""
            trigger.title = branch
            trigger.detail = repository.status?.branch.aheadBehind.flatMap { AheadBehindLabel.text(ahead: $0.ahead, behind: $0.behind) }
            trigger.setAccessibilityLabel(String(localized: "当前分支 \(branch)，切换分支"))
            invalidateIntrinsicContentSize()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private enum BranchPickerTab: Hashable { case branches, pullRequests }

private final class BranchPickerView: NSView {
    @Observable
    final class State {
        var tab = BranchPickerTab.branches
        var query = ""
        /// 几千个分支时过滤排序不便宜，条件没变就用上次的结果。
        @ObservationIgnored let memo = BodyMemo<BranchPickerQuery, BranchPickerFilter.Result>()
    }

    private var observation: UDObservation?

    init(window: WindowModel, repository: RepositoryModel, hostingModel: RepositoryHostingModel?, close: @escaping () -> Void) {
        super.init(frame: .zero)
        let state = State()
        let tabs = UDSegmentedView(selection: state.tab, options: [(.branches, String(localized: "分支")), (.pullRequests, String(localized: "PR"))]) { state.tab = $0 }
        let tabRow = UDDialogStack.row([tabs, UDDialogStack.spacer()], spacing: 0)
        tabRow.isHidden = hostingModel == nil

        let search = UDSearchFieldView(placeholder: String(localized: "过滤分支"), showsHotkeyChip: false) { state.query = $0 }
        let create = UDButtonView(String(localized: "新建分支"), style: .secondary, systemImage: "plus") {
            close()
            repository.branchDialog = .create(startPoint: nil)
        }
        create.toolTip = String(localized: "新建分支（⇧⌘N）")
        let filterRow = UDDialogStack.row([search, create], spacing: 6)
        let note = PanelNoteView()
        let list = HostedListView(height: 27, BranchPickerRows(repository: repository, hostingModel: hostingModel, state: state, close: close))
        let branches = UDDialogStack.group([filterRow, note, list], spacing: 4)
        // 切到「PR」页签才建：一建就会去拉列表。
        let pullRequests = NSView()

        pin(UDDialogStack.group([
            tabRow, branches, pullRequests, PanelSeparatorView(),
            UDPanelActionView(String(localized: "管理分支"), systemImage: "arrow.triangle.branch") {
                close()
                window.selectSection(.branches)
            },
        ], spacing: 4), inset: 6)
        observation = UDObservation {
            if let hostingModel {
                let count = hostingModel.pullRequestsLoaded ? hostingModel.pullRequests.count : 0
                tabs.options = [(.branches, String(localized: "分支")), (.pullRequests, count > 0 ? String(localized: "PR \(count)") : String(localized: "PR"))]
                if state.tab == .pullRequests, pullRequests.subviews.isEmpty {
                    pullRequests.pin(HostedFieldsView(BranchPickerPullRequests(window: window, model: hostingModel, dismiss: close)))
                }
            }
            tabs.selection = state.tab
            branches.isHidden = state.tab != .branches
            pullRequests.isHidden = state.tab != .pullRequests
            create.isEnabled = !repository.isBusy
            let rows = BranchPickerRows(repository: repository, hostingModel: hostingModel, state: state, close: close)
            let result = rows.result
            note.text = repository.branches.isEmpty ? String(localized: "正在读取分支…") : String(localized: "没有匹配的分支")
            note.isHidden = !result.isEmpty
            list.isHidden = result.isEmpty
            list.contentHeight = min(rows.list(result).contentHeight, 360)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct BranchPickerRows: View {
    let repository: RepositoryModel
    let hostingModel: RepositoryHostingModel?
    let state: BranchPickerView.State
    let close: () -> Void

    var body: some View { list(result) }

    var result: BranchPickerFilter.Result {
        let key = BranchPickerQuery(branches: repository.branches, recentNames: repository.recentBranchNames,
                                    remoteDefault: repository.remoteDefaultBranch,
                                    hostingDefault: hostingModel?.context != nil ? hostingModel?.defaultBranch : nil, query: state.query)
        return state.memo(key) {
            BranchPickerFilter.filter(key.branches, recentNames: key.recentNames, defaultName: key.defaultName, query: key.query)
        }
    }

    func list(_ result: BranchPickerFilter.Result) -> BranchChoiceList {
        BranchChoiceList(sections: BranchChoiceList.sections(result, headerHeight: 22, leading: 9), style: Self.style, isDisabled: repository.isBusy) { branch in
            close()
            BranchActions.activate(repository: repository, branch: branch)
        }
    }

    private static let style = BranchChoiceList.Style(
        rowHeight: 27, horizontalPadding: 9, headIsCurrent: true, dateColor: NativeRowInk.text3, identifierPrefix: "branch-picker-row:",
        metrics: NativeListMetrics(inset: 0, bottomPadding: UD.Space.xs))
}

/// 「拉取请求」页签：open PR 列表，点一个即检出（同 GitHub Desktop）；检出失败时跳到 PR 页看原因。
private struct BranchPickerPullRequests: View {
    let window: WindowModel
    let model: RepositoryHostingModel
    let dismiss: () -> Void

    var body: some View {
        content
            .task(id: model.syncKey) {
                await model.syncTarget()
                model.loadPullRequests()
            }
            .onChange(of: model.context != nil) { _, ready in
                if ready { model.loadPullRequests() }
            }
    }

    @ViewBuilder
    private var content: some View {
        switch model.resolution {
        case .ready:
            if let error = model.pullRequestError {
                note(error)
            } else if !model.pullRequestsLoaded {
                ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(UD.Space.lg)
            } else if model.pullRequests.isEmpty {
                note(String(localized: "没有进行中的 PR"))
            } else {
                let sections = [NativeListSection(rows: model.pullRequests.map(Row.init))]
                NativeList(
                    sections: sections,
                    metrics: Self.metrics,
                    row: { row, _ in self.row(row.pullRequest) },
                    onClick: { row, _ in
                        if !model.isOperationRunning { checkout(row.pullRequest) }
                    },
                    accessibilityLabel: String(localized: "PR 列表")
                )
                .frame(height: min(Self.metrics.height(of: sections), 360))
                .padding(.top, UD.Space.xs)
            }
        case .loading, .resolving:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity).padding(UD.Space.lg)
        case .noRemote:
            note(String(localized: "仓库还没有远端，发布后才有 PR。"))
        case .unsupportedRemote:
            note(String(localized: "远端不是 GitHub / Gitea 仓库，没有 PR。"))
        case .signInRequired(let host):
            note(String(localized: "还没有登录 \(host) 的账号，请在「设置 › 账号」中登录。"))
        case .noAccess(let host):
            note(String(localized: "\(host) 上已登录的账号无权访问此仓库。"))
        }
    }

    private struct Row: Identifiable, Equatable {
        let pullRequest: HostingPullRequest
        var id: Int { pullRequest.number }
    }

    private static let metrics = NativeListMetrics(rowHeight: 43, inset: 0, bottomPadding: UD.Space.xs)
    private static let titleFont = DrawFont.system(12.5)
    private static let draftFont = DrawFont.system(10, .medium)
    private static let metaFont = DrawFont.system(10.5)

    private func row(_ pullRequest: HostingPullRequest) -> NativeRow {
        _ = model.statuses.version // CI 结果到达时行内图标跟着重画
        let check = model.statuses.state(for: pullRequest.head.sha)
        let disabled = model.isOperationRunning
        let draft = pullRequest.isDraft ? String(localized: "草稿") : nil
        let meta = "#\(pullRequest.number) · \(HostingRowMeta.text(pullRequest))"
        var title: [NativeRow.Item] = [.text(.init(string: pullRequest.title, font: Self.titleFont, color: NativeRowInk.text))]
        if let draft { title.insert(.text(.init(string: draft, font: Self.draftFont, color: NativeRowInk.text3, priority: 1)), at: 0) }
        var items: [NativeRow.Item] = [
            .symbol(.init(name: "arrow.triangle.pull", size: 11, color: NativeRowInk.text3, width: 14, topOffset: 2)),
            .lines([title, [.text(.init(string: meta, font: Self.metaFont, color: NativeRowInk.text3))]]),
        ]
        if let check {
            items.append(.symbol(.init(name: check.symbolName, size: 11, weight: .semibold, color: NSColor(check.color), width: 13, topOffset: 2)))
        }
        return NativeRow(
            items: items, spacing: 8, lineSpacing: UD.Space.xs, linePitch: 2, topInset: 6, leading: 9, trailing: 9,
            opacity: disabled ? 0.5 : 1, highlightsOnHover: !disabled,
            accessibility: .init(label: [draft, pullRequest.title, meta, check?.label].compactMap { $0 }.joined(separator: "，"),
                                 identifier: "branch-picker-pr:\(pullRequest.number)"))
    }

    private func checkout(_ pullRequest: HostingPullRequest) {
        dismiss()
        model.selectedPullRequestNumber = pullRequest.number
        Task {
            await model.checkout(pullRequest)
            if case .failed = model.operation { window.selectSection(.pullRequests) }
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(UD.caption)
            .foregroundStyle(UD.text3)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity)
            .padding(UD.Space.lg)
    }
}
