import AppKit
import GitKit
import HostingKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// PR 页：当前仓库在 GitHub / Gitea 上的 open PR 列表 | 选中 PR 的详情（`PullRequestDetailColumn`：检出、CI、
/// 合并 / 关闭、正文、讨论与回复）。
///
/// 仓库还没有 remote 时这里显示「发布到 GitHub / Gitea」；没有对应账号时提示去设置里登录。
struct PullRequestsView: View {
    let repository: RepositoryModel
    @Environment(HostingServices.self) private var hosting

    var body: some View {
        let model = hosting.model(for: repository)
        PullRequestsContent(repository: repository, model: model)
            .task(id: model.syncKey) { await model.syncTarget() }
    }
}

private struct PullRequestsContent: View {
    let repository: RepositoryModel
    let model: RepositoryHostingModel

    @State private var isCreating = false

    var body: some View {
        HostingResolutionGate(model: model, feature: String(localized: "PR 与 CI"), items: "PR") {
            PublishRepositoryPanel(repository: repository, model: model)
        } ready: { context in
            HStack(spacing: 0) {
                AppKitPane { PullRequestListColumn(model: model, context: context, onCreate: startCreate) }
                    .id("\(ObjectIdentifier(model)) \(context.owner)/\(context.name)")
                    .frame(width: 340)
                UDPaneDivider()
                LayoutBarrier { PullRequestDetailColumn(repository: repository, model: model) }
            }
            .onAppear { model.loadPullRequests() }
            // 助手起草了 PR（M6 `draft_pull_request`）：打开应用内表单，标题 / 正文 / 目标分支已填好，用户确认后才创建。
            .onChange(of: model.pullRequestDraft?.id, initial: true) { _, id in
                if id != nil { isCreating = true }
            }
            // 菜单「分支 ▸ 创建 PR…」（⌥⌘R）：同列表上的「新建 PR」。
            .onChange(of: model.createPullRequestRequest, initial: true) { _, _ in
                if model.consumeCreatePullRequestRequest() { startCreate() }
            }
            .overlay {
                if isCreating {
                    CreatePullRequestForm(repository: repository, model: model, context: context, onClose: { isCreating = false })
                } else {
                    // 没有草稿时什么都不画；不在这里判断草稿，免得编辑框每敲一个字整页（含列表栏）重算。
                    HostingEditSheet(
                        thread: model.pullRequestDetail.thread,
                        titlePlaceholder: String(localized: "PR 标题"),
                        bodyPlaceholder: String(localized: "描述这次改动（支持 Markdown）")
                    )
                }
            }
        }
    }

    /// Gitea：应用内表单；GitHub：打开网页上的 compare 页。
    private func startCreate() {
        guard let context = model.context else { return }
        if context.platform == .gitea {
            isCreating = true
            return
        }
        guard let branch = repository.status?.branch.branchName else {
            model.reportOperation(.failed(String(localized: "当前处于分离头指针状态，先切换到分支再创建 PR。")))
            return
        }
        guard repository.status?.branch.upstream != nil else {
            model.reportOperation(.failed(String(localized: "分支 \(branch) 还没有推送到远端，先推送再创建 PR。")))
            return
        }
        let head = PullRequestHead.remoteBranchName(upstream: repository.status?.branch.upstream, fallback: branch)
        let base = model.defaultBranch
        Task {
            // 没有新提交：GitHub 的 compare 页只会说「没有可比较的」，不打开。
            if await model.currentBranchCommitsAhead(of: base) == 0 {
                model.reportOperation(.failed(PullRequestBranchDiff.noChangesMessage(head: branch, base: base)))
                return
            }
            if let url = model.webCompareURL(base: base, head: head) {
                NSWorkspace.shared.open(url)
            }
        }
    }
}

/// 创建 PR 时 head 分支名：优先上游分支名（`origin/feature` → `feature`），否则本地分支名。
enum PullRequestHead {
    static func remoteBranchName(upstream: String?, fallback: String) -> String {
        guard let upstream, let slash = upstream.firstIndex(of: "/") else { return fallback }
        let name = upstream[upstream.index(after: slash)...]
        return name.isEmpty ? fallback : String(name)
    }
}

// MARK: - 列表

private final class PullRequestListColumn: NSView {
    private var observation: UDObservation?

    init(model: RepositoryHostingModel, context: RepositoryHostingModel.Context, onCreate: @escaping () -> Void) {
        super.init(frame: .zero)
        typealias Filter = RepositoryHostingModel.PullRequestListFilter
        let filter = UDSegmentedView(selection: model.pullRequestFilter, options: Filter.allCases.map { ($0, $0.title) }, fillsWidth: true) { model.pullRequestFilter = $0 }
        filter.setAccessibilityIdentifier("pull-request-filter")
        let column = HostingListColumnView(title: "PR", context: context,
                                           createHelp: context.platform == .gitea ? String(localized: "新建 PR") : String(localized: "在浏览器中新建 PR"),
                                           blocks: [filter, HostingOperationBannerView(model: model)],
                                           onRefresh: { model.refreshListedPullRequests() }, onCreate: onCreate)
        pin(column)
        observation = UDObservation {
            filter.selection = model.pullRequestFilter
            // 按筛选列：进行中 = open 的（外加选中着的那个刚合并 / 关闭的），已合并 / 已关闭各自分页。
            let isEmpty = model.listedPullRequests.isEmpty
            let state: HostingListColumnView.State = if let error = model.listedPullRequestError, isEmpty {
                .failed(error, fix: model.listedPullRequestFix)
            } else if !model.listedPullRequestsLoaded {
                .loading
            } else {
                isEmpty && !model.listedPullRequestsHaveMore ? .empty(Self.emptyText(model.pullRequestFilter)) : .list
            }
            column.show(state, isRefreshing: model.isLoadingListedPullRequests, list: PullRequestRows(model: model))
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func emptyText(_ filter: RepositoryHostingModel.PullRequestListFilter) -> String {
        switch filter {
        case .open: String(localized: "没有进行中的 PR")
        case .merged: String(localized: "最近没有已合并的 PR")
        case .closed: String(localized: "最近没有关闭（未合并）的 PR")
        }
    }
}

private struct PullRequestRows: View {
    let model: RepositoryHostingModel

    var body: some View {
        let ended = model.pullRequestFilter.endedState
        HostingItemList(
            items: model.listedPullRequests, number: \.number, height: { _, _ in PullRequestRow.height },
            row: { PullRequestRow.row($0, model: model) },
            onSelect: { model.selectedPullRequestNumber = $0.number },
            accessibilityLabel: String(localized: "PR 列表"),
            hasMore: ended != nil && model.listedPullRequestsHaveMore,
            // 两类的页号可能相同：换一类时底部要换新的，重新触发。
            loadMoreToken: ended
        ) {
            guard let ended else { return NSView() }
            return HostingLoadMoreRow(
                loadingLabel: String(localized: "正在加载更多 PR"),
                // 刷新首页会取消正在读的下一页，读完页号可能还是原来的：读首页时换成 0，读完一定再触发一次。
                page: {
                    let list = model.endedPullRequests(ended).list
                    return list.isLoading ? 0 : list.page
                },
                error: { model.endedPullRequests(ended).list.moreError }, loadMore: { model.loadMoreEndedPullRequests(ended) })
        }
    }
}

/// PR 行：作者头像、（草稿 / 已合并 / 已关闭标签）标题、编号 · 作者 · 时间、CI 状态。
private enum PullRequestRow {
    private static let tagFont = DrawFont.system(10.5, .medium)
    private static let tagHeight: CGFloat = 18

    static let height: CGFloat = HostingListRowStyle.verticalPadding * 2 + tagHeight + HostingListRowStyle.linePitch + HostingListRowStyle.metaHeight

    static func row(_ pullRequest: HostingPullRequest, model: RepositoryHostingModel) -> NativeRow {
        // CI 结果存在不参与观察的字典里，到达时只递增 version：读一下，结果到了行内图标才会重画。
        _ = model.statuses.version
        let check = model.statuses.state(for: pullRequest.head.sha)
        let selected = model.selectedPullRequestNumber == pullRequest.number
        // 草稿，以及刚合并 / 关闭、还留在列表里的那一条。
        let tag = PullRequestStateTag.style(pullRequest, hidesOpen: true)
        var title: [NativeRow.Item] = [.text(.init(string: pullRequest.title, font: HostingListRowStyle.titleFont, color: NativeRowInk.text))]
        if let tag {
            title.insert(.chip(.init(string: tag.title, font: tagFont, color: NSColor(tag.tint), fill: NSColor(tag.tint.opacity(0.14)),
                                     symbol: tag.symbol, height: tagHeight, radius: tagHeight / 2, padding: UD.Space.xs)), at: 0)
        }
        let metaText = HostingRowMeta.text(pullRequest)
        var meta = HostingListRowStyle.meta(number: pullRequest.number, text: metaText)
        if let check {
            meta.append(.symbol(.init(name: check.symbolName, size: 11, weight: .semibold, color: NSColor(check.color), width: 13)))
        }
        return HostingListRowStyle.row([
            .avatars(.init(people: [.init(url: pullRequest.author?.avatarURL, fallback: pullRequest.author?.login ?? "?")], size: 22, topOffset: 1)),
            .lines([title, meta]),
        ], selected: selected, accessibility: .init(
            label: [tag?.title, pullRequest.title, "#\(pullRequest.number)", metaText, check?.label].compactMap { $0 }.joined(separator: "，"),
            identifier: "pull-request-row:\(pullRequest.number)", isSelected: selected))
    }
}
