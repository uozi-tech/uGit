import AppKit
import GitKit
import HostingKit
import SwiftUI
import UDesignKit

/// History 的提交列表 + 托管装饰（M3）：作者头像、行内 CI 图标；悬停 CI 图标显示明细浮层
/// （`UDAnchoredPanel`，点一下固定，再点或点外面关闭）。只为可见行查头像与 CI（见 `CommitStatusStore`）。
struct HostedCommitTable: View {
    let repository: RepositoryModel
    let list: CommitList
    let selectedSHA: String?
    let onSelect: (String) -> Void
    let onNeedMore: () -> Void
    /// M6：多选与历史操作（右键、双击、拖拽）。
    var actions: CommitTableActions?
    var selectedSHAs: [String]?
    /// 还没推送的提交（行尾画「未推送」标识）；只有当前分支的历史页给。
    var unpushedSHAs: Set<String> = []

    @Environment(HostingServices.self) private var hosting
    @State private var decorations = HistoryRowDecorations()
    @State private var anchor: CGRect = .zero
    @State private var panelSHA: String?
    @State private var panelVisible = false

    var body: some View {
        let model = hosting.model(for: repository)
        let _ = decorations.bind(model: model, avatars: hosting.avatars, onHover: hover, onClick: click)
        CommitTableView(
            list: list,
            selectedSHA: selectedSHA,
            onSelect: onSelect,
            onNeedMore: onNeedMore,
            decorations: decorations,
            decorationsVersion: model.statuses.version &* 31 &+ hosting.avatars.version,
            actions: actions,
            selectedSHAs: selectedSHAs,
            unpushedSHAs: unpushedSHAs
        )
        // 浮层的锚点放在表格**下面**（background），并且不参与命中测试（见 `panelAnchor`）：它只用来给浮层定位。
        .background(alignment: .topLeading) { panelAnchor(model: model) }
        .task(id: model.syncKey) { await model.syncTarget() }
        .task(id: model.context?.target.remoteURL) { await decorations.refreshPendingPeriodically() }
    }

    private func panelAnchor(model: RepositoryHostingModel) -> some View {
        let repository = repository
        let presented = Binding<Bool>(
            get: { panelVisible },
            set: { newValue in
                // 点图标固定浮层的那一下，抬起鼠标会被浮层当成「点了外面」——刚固定时忽略这次关闭。
                if !newValue, decorations.justPinned { return }
                panelVisible = newValue
                if !newValue {
                    decorations.pinnedSHA = nil
                    panelSHA = nil
                }
            }
        )
        return Color.clear
            .frame(width: max(anchor.width, 1), height: max(anchor.height, 1))
            .padding(.leading, anchor.minX)
            .padding(.top, anchor.minY)
            .anchoredPanel(isPresented: presented, gap: 4, alignment: .trailing) { _ in
                if let sha = panelSHA {
                    CommitStatusPanelContent(model: model, sha: sha, onOpen: { repository.openWebPage($0) })
                }
            }
            // 必须挂在 `.anchoredPanel` 外面：它往背景里放了一个锚点 NSView，大小就是上面连 padding 在内的整块——
            // 从表格左上角到（上次悬停的）CI 图标右下角。原先这块在表格的 overlay 里、压在表格上面，命中测试只关了
            // 里面的 `Color.clear`：鼠标划过某行的 CI 图标之后，从首行到那一行、图标左边的整片区域按下去都落在这个
            // 空视图上——行照常画着，却点不动、拖不起来、右键没菜单，直到下一次悬停把锚点挪走（悬停结束时 `anchor`
            // 不复位）。`TableGeometryUITests` 钉着。
            .allowsHitTesting(false)
    }

    private func hover(_ sha: String?, _ rect: CGRect) {
        if decorations.pinnedSHA != nil { return }
        show(sha, rect)
    }

    private func click(_ sha: String, _ rect: CGRect) {
        if decorations.pinnedSHA == sha {
            decorations.pinnedSHA = nil
            show(nil, .zero)
        } else {
            decorations.pin(sha)
            show(sha, rect)
        }
    }

    /// 先收起再在新位置展开：浮层只在呈现时按锚点定位。
    private func show(_ sha: String?, _ rect: CGRect) {
        guard sha != panelSHA || (sha != nil && !panelVisible) else { return }
        panelVisible = false
        panelSHA = sha
        guard let sha else { return }
        anchor = rect
        DispatchQueue.main.async {
            guard panelSHA == sha else { return }
            panelVisible = true
        }
    }
}

/// 浮层内容：在自己的 body 里读 `statuses`，查询结果到达时浮层跟着更新。
private struct CommitStatusPanelContent: View {
    let model: RepositoryHostingModel
    let sha: String
    let onOpen: (URL) -> Void

    var body: some View {
        CommitChecksPanel(
            summary: model.statuses.summary(for: sha),
            entry: model.statuses.entry(for: sha),
            onRefresh: { model.statuses.refresh(sha) },
            isRefreshing: model.statuses.isLoading(sha),
            loadDetails: { model.statuses.loadDetails(sha) },
            onOpen: onOpen
        )
    }
}

/// `CommitRowDecorations` 的实现：从 `RepositoryHostingModel.statuses` / `AvatarImageStore` 取数据，
/// 可见行变化时为它们发起（节流的）查询。
final class HistoryRowDecorations: CommitRowDecorations {
    private weak var model: RepositoryHostingModel?
    private let avatars = CommitAvatarProvider()
    private var onHover: (String?, CGRect) -> Void = { _, _ in }
    private var onClick: (String, CGRect) -> Void = { _, _ in }
    private var visible: [GitCommit] = []
    private var nearby: [GitCommit] = []
    var pinnedSHA: String?
    private var pinnedAt: Date?

    var justPinned: Bool { pinnedAt.map { Date().timeIntervalSince($0) < 0.4 } ?? false }

    func pin(_ sha: String) {
        pinnedSHA = sha
        pinnedAt = Date()
    }

    func bind(
        model: RepositoryHostingModel,
        avatars: AvatarImageStore,
        onHover: @escaping (String?, CGRect) -> Void,
        onClick: @escaping (String, CGRect) -> Void
    ) {
        let changed = model !== self.model
        self.model = model
        self.avatars.bind(store: avatars, model: model)
        self.onHover = onHover
        self.onClick = onClick
        if changed { visible = []; nearby = [] }
    }

    func avatar(for commit: GitCommit) -> NSImage? { avatars.author(of: commit) }

    func coAuthorAvatar(for commit: GitCommit) -> NSImage? { avatars.coAuthor(of: commit) }

    func checkState(for sha: String) -> CommitCheckState? {
        model?.statuses.state(for: sha)
    }

    func visibleCommitsChanged(_ commits: [GitCommit], nearby: [GitCommit]) {
        visible = commits
        self.nearby = nearby
        requestVisible()
    }

    func statusHoverChanged(sha: String?, anchor: CGRect) { onHover(sha, anchor) }
    func statusClicked(sha: String, anchor: CGRect) { onClick(sha, anchor) }

    /// CI 查可见行 + 附近（可见行排前面先查）；头像只要可见行。
    private func requestVisible() {
        model?.statuses.request(visible.map(\.sha), prefetch: nearby.map(\.sha))
        avatars.request(visible)
    }

    /// 可见行里有「进行中」的 CI 时，每 30 秒重查一次（缓存过期才会真的发请求）。
    func refreshPendingPeriodically() async {
        while !Task.isCancelled {
            try? await Task.sleep(for: .seconds(30))
            guard !Task.isCancelled, let model else { return }
            if visible.contains(where: { model.statuses.state(for: $0.sha) == .pending }) {
                model.statuses.request(visible.map(\.sha))
            }
        }
    }
}
