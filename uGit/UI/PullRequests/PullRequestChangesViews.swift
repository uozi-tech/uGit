import AppKit
import GitKit
import HostingKit
import SwiftUI
import UDesignKit

// MARK: - 页签条

/// PR 详情顶上的一行（同工作树详情的标题栏）：右边「对话 / 提交 N / 改动文件 N」；不在「对话」时左边补一个
/// 紧凑的「#N 标题」（「对话」自己有大标题，不重复）。数量读到了才显示。
final class PullRequestDetailTabBar: NSView {
    private let number = UDLabel(style: UDTextStyle(size: 12, line: 17, isMonospaced: true), color: UDNSColor.text3, lines: 1)
    private let title = UDLabel(style: .emphasis, lines: 1, yieldsWidth: true)
    private var observation: UDObservation?

    init(changes: PullRequestChangesModel) {
        super.init(frame: .zero)
        let tabs = UDSegmentedView(selection: changes.tab, options: Self.options(changes)) { changes.tab = $0 }
        tabs.setAccessibilityIdentifier("pull-request-detail-tabs")
        pin(UDDialogStack.row([number, title, UDDialogStack.spacer(), tabs], spacing: UD.Space.sm), vertical: 0, horizontal: UD.Space.lg)
        var labels = tabs.options.map(\.label)
        observation = UDObservation { [weak self] in
            let options = Self.options(changes)
            if options.map(\.label) != labels {
                labels = options.map(\.label)
                tabs.options = options
            }
            tabs.selection = changes.tab
            self?.number.isHidden = changes.tab == .conversation
            self?.title.isHidden = changes.tab == .conversation
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ pullRequest: HostingPullRequest) {
        number.text = "#\(pullRequest.number)"
        title.text = pullRequest.title
        title.toolTip = pullRequest.title
    }

    private static func options(_ changes: PullRequestChangesModel) -> [(value: PullRequestChangesModel.Tab, label: String)] {
        PullRequestChangesModel.Tab.allCases.map { ($0, title($0, changes)) }
    }

    private static func title(_ tab: PullRequestChangesModel.Tab, _ changes: PullRequestChangesModel) -> String {
        switch tab {
        case .conversation:
            return String(localized: "对话")
        case .commits:
            guard let count = changes.commitCount else { return String(localized: "提交") }
            return count.isComplete ? String(localized: "提交 \(count.count)") : String(localized: "提交 \(count.count)+")
        case .files:
            guard changes.range != nil, let files = changes.files, changes.filesError == nil else { return String(localized: "改动文件") }
            return String(localized: "改动文件 \(files.count)")
        }
    }
}

// MARK: - 提交

/// 「提交」：PR 带来的提交（`<base>..<head>`，只读表格）| 选中提交的详情。同工作树详情的「提交」。
struct PullRequestCommitsTab: View {
    let repository: RepositoryModel
    let changes: PullRequestChangesModel
    let pullRequest: HostingPullRequest

    @State private var actions: CommitTableActions?

    private var history: WorktreeHistoryModel { changes.history }

    var body: some View {
        if changes.range != nil {
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 0) {
                    toolbar
                    content
                }
                // 与工作树详情的「提交」同一版式，栏宽也共用一份。
                .resizablePane(.worktreeCommits)
                inspector
                    .frame(minWidth: 260, maxWidth: .infinity, maxHeight: .infinity)
            }
            .onAppear { attach() }
            .onChange(of: ObjectIdentifier(repository)) { _, _ in attach() }
        } else {
            PullRequestChangesStatusView(changes: changes)
        }
    }

    private func attach() {
        if actions?.repository !== repository {
            actions = .readOnly(repository) { [weak history = changes.history] sha in history?.select(sha: sha) }
        }
    }

    private var toolbar: some View {
        let count = !history.hasLoaded || history.list.count == 0 ? nil
            : history.reachedEnd ? String(localized: "\(history.list.count) 个提交") : String(localized: "已加载 \(history.list.count) 个")
        return AppKitPane(make: { PullRequestRangeBar() }, update: { $0.show(pullRequest, isLoading: history.isLoading, count: count) })
            .frame(height: 36)
    }

    @ViewBuilder
    private var content: some View {
        if let message = history.errorMessage, history.list.count == 0 {
            AppKitPane {
                PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: message, titleColor: UDNSColor.danger,
                                button: UDButtonView(String(localized: "重试"), style: .secondary, height: 28) { changes.retry() })
            }
            .id(message)
        } else if !history.hasLoaded {
            AppKitPane { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
        } else if history.list.count == 0 {
            AppKitPane { PlaceholderView(symbol: "clock", title: String(localized: "没有新的提交：这个 PR 的提交都已在 \(pullRequest.base.ref) 里")) }
        } else {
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

    @ViewBuilder
    private var inspector: some View {
        if let commit = history.detail.commit {
            CommitInspector(repository: repository, detail: history.detail, commit: commit)
        } else {
            AppKitPane { PlaceholderView(symbol: "clock.arrow.circlepath", title: String(localized: "选择左侧的提交查看详情")) }
        }
    }
}

// MARK: - 改动文件

/// 「改动文件」：三点比较 `<base>...<head>`（同 GitHub 网页的 Files changed）。文件列表 | diff 两列，栏宽放不下
/// 两列时退回上下排（同工作树详情的「改动」）。只读：没有按行暂存。
struct PullRequestFilesTab: View {
    let repository: RepositoryModel
    let changes: PullRequestChangesModel
    let pullRequest: HostingPullRequest

    /// 上下排时列表最高这么高，再多就在列表里滚（diff 留在下面）。
    private static let maxListHeight: CGFloat = 260

    /// 分到的宽度放得下两列（还没量到时按两列排）。只存这个判断、不存原始宽度：拖栏宽 / 缩放窗口时
    /// 每一像素都写一次 `@State` 会让整块（提交头、文件列表、diff）跟着重算。
    @State private var twoColumns = true

    var body: some View {
        if changes.range != nil {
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
            PullRequestChangesStatusView(changes: changes)
        }
    }

    private var listColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppKitPane(make: { PullRequestRangeBar() }, update: { $0.show(pullRequest, stats: changes.stats) })
                .frame(height: 36)
            CommitFileList(
                repository: repository,
                groups: changes.files.map { [FileListGroup(entries: $0)] },
                isLoading: changes.isLoadingFiles,
                errorMessage: changes.filesError,
                note: changes.files?.isEmpty == true && changes.filesError == nil
                    ? String(localized: "与 \(pullRequest.base.ref) 相比没有改动的文件") : nil,
                selectedID: changes.selectedFilePath
            ) { file in
                changes.selectFile(file)
            }
        }
    }

    private func diff(hint: String) -> some View {
        DiffContentView(
            slot: changes.diff,
            onForceLoad: { changes.diff.forceLoad(client: repository.client) },
            emptyHint: hint,
            header: DiffToolbarHeader(path: changes.selectedFilePath, statusCode: changes.selectedFile?.status.code)
        )
        .padding(UD.Space.md)
    }

    /// 按行数估的列表高度（范围行 + 标题行 + 文件行），封顶 `maxListHeight`。
    private var listHeight: CGFloat {
        let estimate = 36 + 38 + CGFloat(changes.files?.count ?? 0) * 27
        return min(estimate, Self.maxListHeight)
    }
}

// MARK: - 公用

/// 「head → base」（等宽、过长截中间），右边是提交数或增删行数。
private final class PullRequestRangeBar: NSView {
    private let branches = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let spinner = NSProgressIndicator()
    private let count = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private let stats = DiffStatView()

    init() {
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .mini
        pin(UDDialogStack.row([branches, UDDialogStack.spacer(), spinner, count, stats], spacing: UD.Space.sm), vertical: 0, horizontal: UD.Space.lg)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ pullRequest: HostingPullRequest, isLoading: Bool = false, count text: String? = nil, stats: GitDiffStat? = nil) {
        branches.text = "\(pullRequest.head.ref) → \(pullRequest.base.ref)"
        branches.toolTip = String(localized: "从 \(pullRequest.head.ref) 合并到 \(pullRequest.base.ref)")
        spinner.isHidden = !isLoading
        if isLoading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        count.isHidden = text == nil
        count.text = text ?? ""
        self.stats.isHidden = stats == nil
        if let stats { self.stats.show(added: stats.added, removed: stats.removed) }
    }
}

/// 两端还没在本地就绪时「提交」「改动文件」共用的三态：找 / 取中、取不到（原因 + git 原始输出 + 重试）。
private struct PullRequestChangesStatusView: View {
    let changes: PullRequestChangesModel

    var body: some View {
        switch changes.phase {
        case .fetching:
            AppKitPane { PlaceholderView(symbol: nil, title: String(localized: "正在从远端获取 PR 的提交…")) }
                .id("fetching")
        case .failed(let message, let detail):
            VStack(spacing: UD.Space.md) {
                AppKitBlock(make: { FetchFailureView { changes.retry() } }, update: { $0.show(message) })
                if let detail, !detail.isEmpty {
                    TerminalOutputText(detail, maxHeight: 160)
                        .udWell()
                }
            }
            .frame(maxWidth: 520)
            .padding(UD.Space.xl)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .idle, .resolving, .missing, .ready:
            AppKitPane { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
                .id("loading")
        }
    }
}

/// 取不到 PR 的提交：原因和「重试」。
private final class FetchFailureView: BlockView {
    private let message = UDLabel(style: .note, color: UDNSColor.danger)

    init(onRetry: @escaping () -> Void) {
        super.init(frame: .zero)
        message.alignment = .center
        message.isSelectable = true
        let retry = UDButtonView(String(localized: "重试"), style: .secondary, height: 28, onPress: onRetry)
        let column = NSStackView(views: [UDSymbolView("exclamationmark.triangle", size: 22, weight: .light, color: UDNSColor.text4), message, retry])
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = UD.Space.md
        pin(column)
        message.widthAnchor.constraint(lessThanOrEqualTo: column.widthAnchor).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ text: String) { message.text = text }
}
