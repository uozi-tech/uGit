import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// History 页：提交列表 | 提交详情（信息 + 改动文件）| 选中文件的 diff。
struct HistoryView: View {
    let repository: RepositoryModel
    @Environment(HostingServices.self) private var hosting

    private var history: HistoryModel { repository.history }

    var body: some View {
        HStack(spacing: 0) {
            // 同一窗口切换项目时要跟着重建：动作还接在上一个项目上的话，点行会选中上一个项目的提交，
            // 右键 / 双击 / 拖动重排也作用到上一个项目。
            AppKitPane { HistoryListView(repository: repository, hosting: hosting) }
                .id(ObjectIdentifier(repository))
                .resizablePane(.historyList)
            CommitDetailColumn(repository: repository)
                .resizablePane(.historyDetail)
            diffColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .onAppear { repository.ensureHistoryLoaded() }
        .onChange(of: ObjectIdentifier(repository)) { _, _ in repository.ensureHistoryLoaded() }
    }

    private var diffColumn: some View {
        DiffContentView(
            slot: history.diff,
            onForceLoad: { history.diff.forceLoad(client: repository.client) },
            emptyHint: String(localized: "选择一个提交和文件查看改动"),
            submoduleActions: .repository(repository),
            header: .init(path: history.selectedFilePath,
                          placeholder: history.selectedSHA == nil && history.comparison == nil
                              ? String(localized: "未选择提交") : String(localized: "未选择文件"))
        )
        .padding(UD.Space.md)
    }
}

/// 左栏：标题 + 当前分支 + 读取中的转子、提交表格（或载入中 / 空 / 失败）。
private final class HistoryListView: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel, hosting: HostingServices) {
        super.init(frame: .zero)
        let history = repository.history
        let branch = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        let column = ListColumnView(header: [UDLabel(String(localized: "历史"), style: .emphasis, lines: 1), branch, spinner], blocks: [])
        pin(column)
        let rows = HistoryRows(repository: repository, actions: .history(repository)).environment(hosting)
        observation = UDObservation {
            branch.text = repository.branchLabel ?? ""
            spinner.isHidden = !history.isLoadingPage
            if history.isLoadingPage { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
            if let message = history.errorMessage, history.commits.isEmpty {
                column.show(["failed", message]) {
                    PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: message, titleColor: UDNSColor.danger)
                }
            } else if !history.hasLoaded {
                column.show("loading") { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
            } else if history.commits.isEmpty {
                column.show("empty") { PlaceholderView(symbol: "clock", title: String(localized: "当前分支还没有任何提交")) }
            } else {
                column.showList(rows)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct HistoryRows: View {
    let repository: RepositoryModel
    /// 多选、右键、双击、拖拽（M6）。
    let actions: CommitTableActions

    var body: some View {
        let history = repository.history
        HostedCommitTable(
            repository: repository,
            list: history.list,
            selectedSHA: history.selectedSHA,
            onSelect: { sha in history.select(sha: sha, repository: repository.root, client: repository.client) },
            onNeedMore: { history.loadMore(repository: repository.root, client: repository.client, remoteNames: repository.remoteNames) },
            actions: actions,
            selectedSHAs: history.selectedSHAs,
            unpushedSHAs: history.unpushedSHAs
        )
    }
}

/// 提交详情：头部（标题、说明、署名与元信息，限高）+ 改动文件列表（独立滚动）。
struct CommitDetailColumn: View {
    let repository: RepositoryModel

    private var history: HistoryModel { repository.history }

    var body: some View {
        if let comparison = history.comparison {
            CompareColumn(repository: repository, comparison: comparison)
        } else if let commit = history.selectedCommit {
            let detail = history.detail.flatMap { $0.commit.sha == commit.sha ? $0 : nil }
            VStack(alignment: .leading, spacing: 0) {
                CommitSummaryHeader(repository: repository, commit: commit, stats: detail?.stats)
                UDPaneDivider(.horizontal)
                CommitFileList(
                    repository: repository,
                    files: detail?.files,
                    isLoading: history.isLoadingDetail,
                    errorMessage: history.detailErrorMessage,
                    selectedPath: history.selectedFilePath
                ) { file in
                    history.selectFile(file, repository: repository.root, client: repository.client)
                }
            }
        } else {
            AppKitPane { PlaceholderView(symbol: "clock.arrow.circlepath", title: String(localized: "选择左侧的提交查看详情")) }
        }
    }
}

/// 多选时的详情栏：比较方式 + 所选范围 + 改动文件。diff 仍在右侧的 diff 区。
private struct CompareColumn: View {
    let repository: RepositoryModel
    let comparison: HistoryModel.Comparison

    private var history: HistoryModel { repository.history }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppKitBlock(make: { CompareHeaderView(repository: repository) }, update: { $0.show(comparison) })
            UDPaneDivider(.horizontal)
            CommitFileList(
                repository: repository,
                files: comparison.files,
                isLoading: history.isLoadingDetail,
                errorMessage: comparison.errorMessage,
                selectedPath: history.selectedFilePath
            ) { file in
                history.selectFile(file, repository: repository.root, client: repository.client)
            }
        }
    }
}

/// 比较方式 + 所选范围 + 一句说明。
private final class CompareHeaderView: BlockView {
    private let title = UDLabel(style: UDTextStyle(size: 13.5, line: 19, weight: .semibold))
    private let mode: UDSegmentedView<HistoryModel.CompareMode>
    private let range = UDLabel(style: .metric, color: UDNSColor.text2)
    private let hint = UDLabel(style: .label, color: UDNSColor.text3)
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        let history = repository.history
        mode = UDSegmentedView(selection: history.compareMode, options: HistoryModel.CompareMode.allCases.map { ($0, $0.title) }) {
            history.setCompareMode($0, repository: repository.root, client: repository.client)
        }
        super.init(frame: .zero)
        range.isSelectable = true
        pin(UDDialogStack.group([title, UDDialogStack.row([mode, UDDialogStack.spacer()], spacing: 0), range, hint], spacing: UD.Space.sm), inset: UD.Space.lg)
        observation = UDObservation { [mode] in mode.selection = history.compareMode }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ comparison: HistoryModel.Comparison) {
        title.text = String(localized: "比较 \(comparison.shas.count) 个提交")
        range.text = String(comparison.base.prefix(7)) + (comparison.mode == .threeDot ? "..." : "..") + String(comparison.head.prefix(7))
        hint.text = switch comparison.mode {
        case .range: String(localized: "所选提交（含最旧的一个）引入的全部改动。")
        case .twoDot: String(localized: "最旧与最新两个提交之间的直接差异，不含最旧提交本身的改动。")
        case .threeDot: String(localized: "从两者的合并基础到最新提交的改动（同 git diff A...B）。")
        }
    }
}
