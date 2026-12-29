import Foundation
import Observation
import OSLog
import GitKit

/// 一个窗口里打开的仓库：status、分支、历史，以及它们的刷新。
///
/// 刷新路径：FSEvents（`RepositoryWatcher`）/ App 激活 / 手动 → `RefreshScheduler`（去抖 + 后来者
/// 优先）→ `perform(_:)`。所有 git 调用都在 GitKit 里离开主线程执行，这里只在主线程更新状态。
@Observable
final class RepositoryModel {
    let root: URL
    private(set) var layout: GitRepositoryLayout?
    private(set) var status: GitStatus?
    private(set) var branches: [GitBranch] = []
    /// 最近检出过的分支名（reflog，新的在前，最多 `recentBranchLimit` 个；可能含已删分支）。标题栏分支下拉用。
    private(set) var recentBranchNames: [String] = []
    /// remote 记录的默认分支（`refs/remotes/<remote>/HEAD`，优先 origin）；手动加 remote 的仓库通常没有。
    private(set) var remoteDefaultBranch: String?
    static let recentBranchLimit = 5
    private(set) var remotes: [GitRemote] = []
    private(set) var isRefreshing = false
    /// 标题栏转圈：后台刷新超过约 400ms 才出现，手动 ⌘R 立即出现（U22）。
    let refreshIndicator = RefreshIndicator()
    private(set) var lastRefreshedAt: Date?
    /// 状态栏显示的「已刷新」时间：只在首次加载和手动刷新完成时更新，后台刷新不让它来回变（U22）。
    private(set) var statusRefreshedAt: Date?
    private(set) var lastRefreshDuration: Duration?
    private(set) var errorMessage: String?
    /// 进行中的 merge / rebase / cherry-pick / revert（读 git 目录的状态文件）。
    private(set) var operationState: GitOperationState?
    private(set) var stashes: [GitStashEntry] = []
    private(set) var tags: [GitTag] = []
    /// 子模块（`.gitmodules` + `submodule status`，M6）。由 `applySubmoduleState` 更新。
    var submodules: [GitSubmodule] = []
    /// 根 `.gitattributes` 里有 `filter=lfs`（M6）。
    var usesLFS = false
    /// 本机装没装 git-lfs（用了 LFS 才查；nil = 还没查）。
    var lfsInstalled: Bool?
    /// 分支 / 储藏 / tag 至少成功读过一次（「还没加载」≠「真的没有」，U14）。
    private(set) var refsLoaded = false
    /// 还没读到过 refs 时读取失败的原因（分支 / 储藏页显示它和「重试」）。
    private(set) var refsError: String?
    /// 最近一次成功 fetch（手动或后台）的时间。
    var lastFetchedAt: Date?
    /// 后台定时 fetch 正在跑（标题栏同步按钮转圈，不占用 `activity`）。
    var isBackgroundFetching = false
    /// 分叉时上游的提交出现在本地分支 reflog 里（本地改写了已推送的历史），见 `ForcePushState`。
    var upstreamRewrittenLocally = false
    /// `upstreamRewrittenLocally` 是按哪一对「本地 tip > 上游 tip」算的（没变就不重查）。
    @ObservationIgnored var upstreamRewriteKey: String?

    /// 正在执行的写操作（同一时间只有一个）。状态栏显示、按钮置灰。
    /// 正在跑的写操作（只在开始 / 结束时变）。`isBusy` 由它算，界面上几十处读它，所以进度不放在这里面。
    var activity: RepositoryActivity? {
        didSet { if activityProgress != nil { activityProgress = nil } }
    }
    /// 网络操作的进度（`--progress`）：每秒变很多次，单独存，只有状态栏的进度条读它。
    var activityProgress: GitProgress?
    /// 需要用户看一眼的错误（hook 输出、推送被拒等），窗口里弹模态框。
    var alert: RepositoryAlert?
    /// 等待确认的危险操作。
    var confirmation: RepositoryConfirmation?
    /// 分支页的对话框（新建 / 重命名 / 删除 / 带改动切换）。
    var branchDialog: BranchDialog?
    /// 图谱 / 工作树页的对话框（基于提交建分支、打 tag、新建 / 删除工作树）。
    var dialog: RepositoryDialog?

    let changes = ChangesModel()
    let history = HistoryModel()
    let branchesPage = BranchesModel()
    let stashPage = StashModel()
    let graph = GraphModel()
    let worktreesPage = WorktreesModel()
    /// 分支页 / 工作树页逐项的「已合并」标记（两页之一出现过才扫）。
    let cleanupHints = CleanupHints()
    let configEditor = ConfigEditorModel()
    /// ⌘K 在本仓库里搜的文件与提交（打开 ⌘K 时按需在后台读）。
    let paletteIndex = CommandPaletteIndex()
    /// AI 生成提交信息的状态（M5）。
    let commitAssist = CommitMessageAssist()

    @ObservationIgnored let environment: GitEnvironment
    @ObservationIgnored let credentials: CredentialBroker
    /// 弹凭据窗口用的窗口标识。
    @ObservationIgnored let windowID: UUID?
    /// 提交说明草稿的持久化（按仓库路径）；`nil` 时草稿只在内存里。
    @ObservationIgnored let drafts: CommitDraftStore?
    /// 状态栏临时提示（由 `WindowModel` 接上）。
    @ObservationIgnored var onNotice: ((String, WindowModel.Notice.Kind) -> Void)?
    /// 带操作按钮的状态栏提示（丢弃后的「撤销」）。
    @ObservationIgnored var onActionNotice: ((String, WindowModel.Notice.Action) -> Void)?
    /// 最近一次丢弃前的备份（U10），状态栏「撤销」用。
    @ObservationIgnored var lastDiscardBackup: DiscardBackup?
    /// 最近一次 reset / 改写历史 / 拣选前的 HEAD（M6），状态栏「撤销」用。
    @ObservationIgnored var lastHistoryUndo: HistoryUndo?
    /// 读偏好（推送带 tag 等）；测试换成私有域。
    @ObservationIgnored var settingsDefaults: UserDefaults = .standard
    /// 系统通知（M6，由 `WindowModel` 接上；测试里可以是 nil 或记录用的假实现）。
    @ObservationIgnored var notifier: AppNotifier?
    /// 把某个目录当成仓库打开（「打开子模块」；由 `WindowModel` 接上）。
    @ObservationIgnored var onOpenRepository: ((URL) -> Void)?
    /// 请窗口切到某一页（「修改最新提交」去更改页、「在图谱中定位」去图谱页；由 `WindowModel` 接上）。
    @ObservationIgnored var onRequestSection: ((WorkspaceSection) -> Void)?
    /// 用外部编辑器 / 终端打开（文件或目录；由 `WindowModel` 接上，没配置应用时它在状态栏提示去设置 › 集成）。
    @ObservationIgnored var onOpenExternally: ((ExternalAppRole, URL) -> Void)?
    /// 在 Finder 中显示（由 `WindowModel` 接上它的 `revealInFinder`，测试换成记录；没接时直接交给 Finder）。
    @ObservationIgnored var onRevealInFinder: (([URL]) -> Void)?
    /// 在浏览器打开网页（「在 GitHub 查看」；由 `WindowModel` 接上，测试换成记录）。
    @ObservationIgnored var onOpenWebPage: ((URL) -> Void)?
    /// 托管平台上的网页地址（`RepositoryHostingModel` 创建时接上）。
    @ObservationIgnored var webLinksProvider: (() -> HostingWebLinks?)?
    /// 设置 › 集成 里选定（或「自动」找到）的外部编辑器名，「没有本地改动」的建议卡片用；没有可用的编辑器、
    /// 或没接（测试）时为 nil。由 `WindowModel` 接上。
    @ObservationIgnored var externalEditorNameProvider: (() -> String?)?
    /// 缺 git 身份时请窗口弹「设置 git 身份」；参数是设置好之后要重做的事（提交前检查时是重新提交，
    /// git 自己报缺身份时为 `nil`，用户手动重试）。没接（测试、无窗口）时退回普通的失败提示框。
    @ObservationIgnored var onRequestIdentity: (((() -> Void)?) -> Void)?
    /// 本模型里已确认过 git 能拿到身份：之后的提交不再每次多跑两条 `git var`。
    @ObservationIgnored var identityConfirmed = false
    /// 备份文件夹移到废纸篓的方式（测试换成移到临时目录）。
    @ObservationIgnored var trashItem: DiscardBackup.Trasher = DiscardBackup.moveToTrash
    /// 共享 AI provider 与本地选择（由 `WindowModel` 接上；测试里可以是 nil）。
    @ObservationIgnored var ai: AIServices?
    /// 生成提交信息用的网络层；测试换成假的。
    @ObservationIgnored var commitMessageGenerator = CommitMessageGenerator()
    /// 每次读到 status 后调用（仓库列表的改动指示器用它，不另跑 git；见 `RepositoryIndicatorStore.attachLive`）。
    @ObservationIgnored var onStatusChange: ((GitStatus) -> Void)?
    @ObservationIgnored private var scheduler: RefreshScheduler?
    @ObservationIgnored private var watcher: RepositoryWatcher?
    @ObservationIgnored private var historyRequested = false
    @ObservationIgnored var graphRequested = false
    @ObservationIgnored var worktreesRequested = false
    @ObservationIgnored var cleanupHintsRequested = false
    /// 下一轮刷新是用户手动发起的（⌘R）。
    @ObservationIgnored private var manualRefreshPending = false
    @ObservationIgnored var activityTask: Task<Void, Never>?
    @ObservationIgnored var backgroundFetchTask: Task<Void, Never>?

    private static let log = Logger(subsystem: "com.uozi.uGit", category: "repository")

    init(root: URL, environment: GitEnvironment, credentials: CredentialBroker, windowID: UUID? = nil,
         drafts: CommitDraftStore? = nil) {
        self.root = root
        self.environment = environment
        self.credentials = credentials
        self.windowID = windowID
        self.drafts = drafts
        drafts?.attach(changes.draft, root: root)
    }

    var client: GitClient { environment.client }
    var remoteNames: Set<String> { Set(remotes.map(\.name)) }

    var name: String { root.lastPathComponent }

    /// 标题栏显示的分支文案。
    var branchLabel: String? {
        guard let status else { return nil }
        switch status.branch.head {
        case .branch(let name):
            return name
        case .detached:
            let short = status.branch.oid.map { String($0.prefix(7)) } ?? ""
            return String(localized: "分离于 \(short)")
        }
    }

    /// 已 `start()` 且未 `stop()`：status 会随 FSEvents 自动刷新。
    var isLive: Bool { scheduler != nil }

    // MARK: - 生命周期

    /// 打开后调用：读布局、首次全量刷新、开始监听。
    func start() async {
        let scheduler = RefreshScheduler { [weak self] scope in
            await self?.perform(scope)
        }
        scheduler.onRunningChange = { [weak self] running in
            guard let self else { return }
            self.isRefreshing = running
            if running {
                self.refreshIndicator.begin(manual: self.manualRefreshPending)
                self.manualRefreshPending = false
            } else {
                self.refreshIndicator.end()
            }
        }
        self.scheduler = scheduler

        do {
            layout = try await client.layout(of: root)
        } catch {
            errorMessage = GitErrorPresentation.message(for: error)
        }
        // 读布局期间已经 `stop()`（快速换仓库）：不再装监听、不刷新、不开后台获取。
        guard self.scheduler === scheduler else { return }
        let filter = RepositoryWatchFilter(root: root, gitDirectory: layout?.gitDirectory, commonDirectory: layout?.commonDirectory)
        let watcher = RepositoryWatcher(filter: filter) { [weak self] scope in
            self?.scheduler?.schedule(scope)
        }
        watcher.start()
        self.watcher = watcher
        scheduler.now(.all)
        startBackgroundFetch()
    }

    func stop() {
        // 草稿先写出、再断开：下面的 `changes.reset()` 会清空编辑区，不能把空草稿当成用户的编辑存回去。
        changes.draft.onEdit = nil
        drafts?.flush()
        watcher?.stop()
        watcher = nil
        scheduler?.cancelAll()
        scheduler = nil
        refreshIndicator.end()
        backgroundFetchTask?.cancel()
        backgroundFetchTask = nil
        activityTask?.cancel()
        activityTask = nil
        commitAssist.cancel()
        paletteIndex.cancel()
        changes.reset()
        history.reset()
        branchesPage.reset()
        stashPage.reset()
        graph.reset()
        worktreesPage.reset()
        cleanupHints.reset()
        cleanupHintsRequested = false
        configEditor.reset()
    }

    /// 写操作之后立即刷新（不等 FSEvents）。
    func refreshAfterWrite() {
        scheduler?.now(.all)
    }

    /// 手动刷新（⌘R）：转圈立即出现，完成后更新状态栏的「已刷新」时间。
    func refreshNow() {
        if isRefreshing {
            refreshIndicator.promoteToManual()
        } else {
            manualRefreshPending = true
        }
        scheduler?.now(.all)
    }

    /// App 回到前台：外部工具可能改过仓库，FSEvents 在后台也照常工作，这里只是兜底。
    func refreshOnActivation() {
        scheduler?.schedule(.all)
    }

    /// History 页第一次出现时才加载历史；之后 refs 变化会自动重读第一页。
    func ensureHistoryLoaded() {
        guard !historyRequested else { return }
        historyRequested = true
        history.reload(repository: root, client: client, remoteNames: remoteNames)
    }

    // MARK: - 刷新

    private func perform(_ scope: RefreshScope) async {
        let client = client
        let root = root
        let started = ContinuousClock.now
        do {
            let needsStatus = scope.contains(.status) || status == nil
            async let statusResult = Self.readStatus(client: client, root: root, needed: needsStatus, previous: status?.entries)
            async let refsResult = Self.readRefs(client: client, root: root, needed: scope.contains(.refs))
            let (statusRead, refs) = try await (statusResult, refsResult)
            let newStatus = statusRead?.status
            try Task.checkCancellation()
            // 有冲突时顺带数各文件剩下的冲突标记（只读未合并文件；外部编辑器改完文件 → FSEvents → 这里重数）。
            let conflicts = await ConflictProgress.scan(root: root, entries: newStatus?.entries ?? [])
            try Task.checkCancellation()

            if let refs {
                refsLoaded = true
                if refsError != nil { refsError = nil }
                if refs.remotes != remotes { remotes = refs.remotes }
                if refs.branches != branches { branches = refs.branches }
                if refs.stashes != stashes { stashes = refs.stashes }
                if refs.tags != tags { tags = refs.tags }
                if refs.recentBranches != recentBranchNames { recentBranchNames = refs.recentBranches }
                if refs.remoteDefaultBranch != remoteDefaultBranch { remoteDefaultBranch = refs.remoteDefaultBranch }
                branchesPage.update(branches: branches, repository: root, client: client, remoteNames: remoteNames)
                refreshCleanupHints()
                stashPage.update(stashes: stashes, repository: root, client: client)
                if historyRequested {
                    history.reload(repository: root, client: client, remoteNames: remoteNames)
                }
                reloadM4PagesAfterRefsChange()
            }
            if let newStatus {
                if newStatus != status { status = newStatus }
                onStatusChange?(newStatus)
                let state = await Self.readOperationState(gitDirectory: layout?.gitDirectory)
                // 每个 await 之后都要再看一眼：被新一轮刷新顶掉时 git 进程被杀，`try?` 读出来的「空」不能写回去。
                try Task.checkCancellation()
                if state != operationState {
                    operationState = state
                    changes.operationStateDidChange(state)
                }
                changes.updateConflictProgress(conflicts)
                changes.update(entries: newStatus.entries, sections: statusRead?.sections, repository: root, client: client)
                changes.updateHead(oid: newStatus.branch.oid, repository: root, client: client)
                if worktreesRequested { syncWorktreeChangesWithStatus() }
                let submodules = await Self.readSubmoduleState(client: client, root: root)
                try Task.checkCancellation()
                applySubmoduleState(submodules)
            }
            if newStatus != nil || refs != nil { await updateUpstreamRewriteState() }
            try Task.checkCancellation()
            errorMessage = nil
            let now = Date()
            if refreshIndicator.isManualRun || statusRefreshedAt == nil { statusRefreshedAt = now }
            lastRefreshedAt = now
            lastRefreshDuration = ContinuousClock.now - started
            Self.log.info("refresh \(root.lastPathComponent, privacy: .public) scope=\(scope.rawValue) in \(String(describing: ContinuousClock.now - started), privacy: .public): entries=\(self.status?.entries.count ?? -1) branches=\(self.branches.count) stashes=\(self.stashes.count) tags=\(self.tags.count) operation=\(String(describing: self.operationState?.kind), privacy: .public)")
        } catch is CancellationError {
            return
        } catch {
            if Task.isCancelled { return }
            Self.log.error("refresh \(root.lastPathComponent, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            errorMessage = GitErrorPresentation.message(for: error)
            if scope.contains(.refs), !refsLoaded { refsError = errorMessage }
        }
    }

    @concurrent
    private static func readStatus(client: GitClient, root: URL, needed: Bool,
                                   previous: [GitStatusEntry]?) async throws -> (status: GitStatus, sections: [ChangesModel.Section]?)? {
        guard needed else { return nil }
        let status = try await client.status(in: root)
        // 分区要按目录树排序，几千个文件时不便宜，趁还在后台算好；条目没变就不用算（`update` 也不会用）。
        return (status, status.entries == previous ? nil : ChangesModel.sections(for: status.entries))
    }

    private struct Refs: Sendable {
        var remotes: [GitRemote]
        var branches: [GitBranch]
        var stashes: [GitStashEntry]
        var tags: [GitTag]
        var recentBranches: [String]
        var remoteDefaultBranch: String?
    }

    @concurrent
    private static func readRefs(client: GitClient, root: URL, needed: Bool) async throws -> Refs? {
        guard needed else { return nil }
        // 只有分支和默认分支要先知道 remote，其余三条和 `remotes` 一起跑，不排在它后面。
        // stash / tag 读失败（极旧的 git）不影响主流程。
        async let stashes = (try? client.stashes(in: root)) ?? []
        async let tags = (try? client.tags(in: root)) ?? []
        // 最近分支 / 默认分支只服务于分支下拉，读不到不影响主流程。
        async let recent = (try? client.recentBranches(limit: RepositoryModel.recentBranchLimit, in: root)) ?? []
        let remotes = try await client.remotes(in: root)
        async let branches = client.branches(in: root, remoteNames: Set(remotes.map(\.name)))
        let defaultRemote = remotes.first { $0.name == "origin" }?.name ?? remotes.first?.name
        async let remoteDefault = readRemoteDefault(client: client, root: root, remote: defaultRemote)
        return Refs(remotes: remotes, branches: try await branches, stashes: await stashes, tags: await tags,
                    recentBranches: await recent, remoteDefaultBranch: await remoteDefault)
    }

    @concurrent
    private static func readRemoteDefault(client: GitClient, root: URL, remote: String?) async -> String? {
        guard let remote else { return nil }
        return (try? await client.remoteDefaultBranch(remote: remote, in: root)) ?? nil
    }

    @concurrent
    private static func readOperationState(gitDirectory: URL?) async -> GitOperationState? {
        guard let gitDirectory else { return nil }
        return GitOperationState.detect(gitDirectory: gitDirectory)
    }
}
