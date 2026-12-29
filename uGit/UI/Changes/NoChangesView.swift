import GitKit
import HostingKit
import SwiftUI
import UDesignKit

/// 工作区没有任何改动时 diff 区的空状态（照 GitHub Desktop「No local changes」）：标题 + 一句分支状态 +
/// 按当前状态挑选的建议（`NoChangesContext.suggestions`）+ 当前分支的「最近提交」。建议的按钮复用菜单命令
/// 背后的同一批动作。版式在 `NoChangesContent`（不碰模型，可单独渲染）。
struct NoChangesView: View {
    let repository: RepositoryModel

    /// 托管服务；界面测试里没注入时为 nil（没有 PR 相关建议）。
    @Environment(HostingServices.self) private var hosting: HostingServices?
    @Environment(\.openSettings) private var openSettings
    /// 外部编辑器名：出现时、App 回到前台时读（设置 › 集成里改了会跟着变）。
    @State private var editorName: String?
    /// 当前分支相对默认分支的新提交数（「创建 PR」卡片要用）；按分支、上游、默认分支、刷新时间重比。
    @State private var commitsAheadOfDefault: Int?

    var body: some View {
        let hostingModel = hosting?.model(for: repository)
        let context = Self.context(repository: repository, hosting: hostingModel, editorName: editorName,
                                   commitsAheadOfDefault: commitsAheadOfDefault)
        let history = repository.history
        NoChangesContent(
            summary: context.summary,
            suggestions: context.suggestions,
            recent: .resolve(hasCommits: context.hasCommits, commits: history.commits, hasLoaded: history.hasLoaded),
            branch: context.branch,
            isBusy: repository.isBusy,
            run: { run($0, hosting: hostingModel) },
            openIntegrationSettings: openIntegrationSettings,
            openCommit: { repository.showInHistory($0) },
            openHistory: { repository.onRequestSection?(.history) }
        )
        .onAppear(perform: reloadEditorName)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in reloadEditorName() }
        // 「最近提交」用历史页的同一份列表（`git log HEAD` 第一页），不另跑命令；之后 refs 变了它自己重读。
        .task(id: context.hasCommits) {
            if context.hasCommits { repository.ensureHistoryLoaded() }
        }
        .task(id: aheadKey(hostingModel)) {
            // 不先清成 nil：每次刷新都会重比，清掉会让卡片闪一下。
            guard let hostingModel, hostingModel.context != nil else { commitsAheadOfDefault = nil; return }
            let ahead = await hostingModel.currentBranchCommitsAhead(of: hostingModel.defaultBranch)
            if !Task.isCancelled { commitsAheadOfDefault = ahead }
        }
        // 托管仓库：读一次 PR 列表，才知道该建议「创建 PR」还是「查看 PR」（PR 页读过就不再读）。
        .task(id: hostingModel?.context?.target.remoteURL) {
            if hostingModel?.context != nil { hostingModel?.loadPullRequests() }
        }
    }

    private func reloadEditorName() {
        editorName = repository.externalEditorNameProvider?()
    }

    private func openIntegrationSettings() {
        UserDefaults.standard.set(SettingsRoot.Tab.integrations.rawValue, forKey: SettingsRoot.tabKey)
        openSettings()
    }

    private func run(_ suggestion: NoChangesSuggestion, hosting: RepositoryHostingModel?) {
        switch suggestion {
        case .publishRepository:
            repository.onRequestSection?(.pullRequests)
        case .publishBranch, .push:
            repository.push(force: false)
        case .pull:
            repository.pull()
        case .createPullRequest:
            // 同「分支 ▸ 创建 PR…」：切到 PR 页，由它走「新建 PR」的流程。
            repository.onRequestSection?(.pullRequests)
            hosting?.requestCreatePullRequest()
        case .viewPullRequest(let number, _, _):
            hosting?.selectedPullRequestNumber = number
            repository.onRequestSection?(.pullRequests)
        case .viewStash:
            if let entry = repository.currentBranchStashes.first { repository.showStash(entry) }
        case .openInEditor:
            repository.openInExternalEditor()
        case .revealInFinder:
            repository.revealRepositoryInFinder()
        case .viewOnWeb:
            if let links = repository.webLinks { repository.openWebPage(links.repositoryURL) }
        }
    }

    /// 从仓库与托管模型拼出挑选建议要的状态。
    private func aheadKey(_ hosting: RepositoryHostingModel?) -> String {
        [repository.currentBranchName ?? "", repository.status?.branch.upstream ?? "", hosting?.defaultBranch ?? "",
         hosting?.context?.target.remoteName ?? "", "\(repository.lastRefreshedAt?.timeIntervalSince1970 ?? 0)"].joined(separator: "|")
    }

    static func context(repository: RepositoryModel, hosting: RepositoryHostingModel?, editorName: String?,
                        commitsAheadOfDefault: Int? = nil) -> NoChangesContext {
        let branch = repository.currentBranchName
        var hostingInfo: NoChangesContext.Hosting?
        if let hosting, let context = hosting.context {
            let open = branch.flatMap { name in
                hosting.pullRequests.first {
                    $0.state == .open && $0.head.ref == name && PullRequestCheckoutPlan.isSameRepository($0)
                }
            }
            hostingInfo = NoChangesContext.Hosting(
                platform: context.platform.shortName,
                defaultBranch: hosting.defaultBranch,
                pullRequestsLoaded: hosting.pullRequestsLoaded,
                openPullRequest: open.map { .init(number: $0.number, title: $0.title) },
                commitsAheadOfDefault: commitsAheadOfDefault
            )
        }
        let stashes = repository.currentBranchStashes
        return NoChangesContext(
            branch: branch,
            hasCommits: repository.status?.branch.oid != nil,
            hasRemotes: !repository.remotes.isEmpty,
            syncAction: repository.syncAction,
            remote: repository.upstreamTarget?.remote ?? repository.defaultRemote,
            operationInProgress: repository.operationState != nil,
            hosting: hostingInfo,
            editorName: editorName,
            webPlatform: repository.webLinks?.platformName,
            stash: stashes.first.map { .init(count: stashes.count, message: $0.displayMessage) },
            // 上游已被删除（gone）时没有领先 / 落后数，不说「与它同步」。
            upstream: repository.status?.branch.aheadBehind != nil ? repository.status?.branch.upstream : nil,
            headShortSHA: repository.status?.branch.oid.map { String($0.prefix(7)) }
        )
    }
}

