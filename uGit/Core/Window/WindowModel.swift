import AppKit
import Foundation
import Observation
import GitKit

/// 主窗口里的功能页（图标导航轨的各项）。
enum WorkspaceSection: String, CaseIterable, Identifiable {
    case changes, history, branches, stashes, pullRequests, issues, graph, worktrees, config

    var id: String { rawValue }

    var title: String {
        switch self {
        case .changes: String(localized: "更改")
        case .history: String(localized: "历史")
        case .branches: String(localized: "分支")
        case .stashes: String(localized: "储藏")
        case .pullRequests: String(localized: "PR")
        case .issues: String(localized: "Issue")
        case .graph: String(localized: "图谱")
        case .worktrees: String(localized: "工作树")
        case .config: String(localized: "配置")
        }
    }

    var symbol: (outline: String, filled: String) {
        switch self {
        case .changes: ("doc.badge.plus", "doc.fill.badge.plus")
        case .history: ("clock", "clock.fill")
        case .branches: ("arrow.triangle.branch", "arrow.triangle.branch")
        case .stashes: ("tray.full", "tray.full.fill")
        case .pullRequests: ("arrow.triangle.pull", "arrow.triangle.pull")
        case .issues: ("smallcircle.filled.circle", "smallcircle.filled.circle.fill")
        case .graph: ("point.3.connected.trianglepath.dotted", "point.3.filled.connected.trianglepath.dotted")
        case .worktrees: ("macwindow.on.rectangle", "macwindow.on.rectangle")
        case .config: ("wrench.and.screwdriver", "wrench.and.screwdriver.fill")
        }
    }

    var shortcut: Character {
        switch self {
        case .changes: "1"
        case .history: "2"
        case .branches: "3"
        case .stashes: "4"
        case .pullRequests: "5"
        case .issues: "6"
        case .graph: "7"
        case .worktrees: "8"
        case .config: "9"
        }
    }
}

/// 一个窗口的状态：当前打开的仓库、功能页、⌘K 切换器、仓库管理弹层、工作区扫描。
///
/// 仓库列表（`RepositoryLibrary`）与 git 环境（`GitEnvironment`）全 App 共享，这里只持引用。
@Observable
final class WindowModel {
    /// 工作区扫描的进度。
    struct ScanState: Equatable {
        var root: URL
        var progress: WorkspaceScanner.Progress
    }

    /// 状态栏上的临时提示（扫描完成、添加失败等），几秒后自动消失。
    struct Notice: Equatable {
        enum Kind { case info, success, warning }
        /// 提示后面的按钮。
        enum Action: Equatable {
            /// 撤销刚才的丢弃（`RepositoryModel.lastDiscardBackup` 的 id）。
            case undoDiscard(UUID)
            /// 撤销刚才的 reset / 改写历史 / 拣选（`RepositoryModel.lastHistoryUndo` 的 id）。
            case undoHistory(UUID)
            /// 没配置 / 找不到外部编辑器或终端：打开设置 › 集成（状态栏按钮经 `openSettings` 打开设置窗口）。
            case openIntegrationSettings

            var title: String {
                switch self {
                case .undoDiscard, .undoHistory: String(localized: "撤销")
                case .openIntegrationSettings: String(localized: "打开设置")
                }
            }
        }

        var text: String
        var kind: Kind
        var action: Action?
        var id = UUID()
    }

    let library: RepositoryLibrary
    let environment: GitEnvironment
    let credentials: CredentialBroker
    /// 提交说明草稿（全 App 一份，按仓库路径存）；`nil` 时草稿不持久化（部分测试）。
    let drafts: CommitDraftStore?
    /// M5 的共享服务（AI provider、仓库级只读、审阅、助手会话）；测试里可以不给。
    let hub: AgentHub?
    var ai: AIServices? { hub?.ai }
    /// 系统通知（M6）；测试里可以不给。
    let notifier: AppNotifier?
    /// 内置助手（每个窗口一份，会话按仓库分开）。`hub` 为 nil 时没有。
    private(set) var assistant: AssistantModel?
    /// 窗口标识：凭据弹窗按它找到发起操作的窗口。
    let id = UUID()

    private(set) var repository: RepositoryModel?
    private(set) var section: WorkspaceSection = .changes
    /// 打开过的功能页（U6 页面保活）：切走的页只是藏起来，不拆掉重建，滚动位置和选中都还在。
    /// 换仓库时清空，只留当前页（新仓库的数据要重新加载，后台页不跟着预加载）。
    private(set) var retainedSections: [WorkspaceSection] = [.changes]
    var isSwitcherPresented = false
    /// 正在编辑别名的仓库。
    var aliasEditing: RepositoryListItem?
    /// 等待确认移除的仓库。
    var removalCandidate: RepositoryListItem?
    private(set) var scan: ScanState?
    private(set) var notice: Notice?
    /// 克隆弹窗（打开时非 `nil`）。
    var clone: CloneModel?
    /// 新建仓库弹窗（打开时非 `nil`）。
    var newRepository: NewRepositoryModel?
    /// 添加时选中的那一个文件夹不是 Git 仓库：问要不要「在这里创建仓库」。
    var nonRepositoryFolder: URL?
    /// 「设置 git 身份」弹窗（首次启动 / 提交前 / 新建仓库 / git 报缺身份）。
    var identityPrompt: GitIdentityPrompt?
    /// 偏好（新建仓库的父目录、首次身份弹窗点过「稍后」）。测试换成私有域。
    @ObservationIgnored var defaults: UserDefaults = .standard
    /// ⌘Q 时本窗口还有操作在跑：等用户确认（`QuitGuard`）。
    var quitConfirmation: QuitGuard.Confirmation?
    /// 退出确认框的两个按钮交给 `QuitGuard`（App 里由 `AppServices` 接上）。
    @ObservationIgnored weak var quitGuard: QuitGuard?

    /// 选目录面板的参数。
    struct DirectoryPanelRequest: Equatable {
        var allowsMultipleSelection: Bool
        var prompt: String
        var message: String
    }

    /// 弹出选目录面板，返回选中的目录（取消时为空）。默认是模态 `NSOpenPanel`，测试换成直接返回目录。
    @ObservationIgnored var pickDirectories: @MainActor (DirectoryPanelRequest) -> [URL] = WindowModel.runOpenPanel
    /// 在 Finder 中显示。默认交给 `NSWorkspace`，测试换成记录收到的 URL。
    @ObservationIgnored var revealInFinder: @MainActor ([URL]) -> Void = { NSWorkspace.shared.activateFileViewerSelecting($0) }
    /// 外部编辑器 / 终端（全 App 一份，由 `AppServices` 接上）；nil 时一律提示去设置 › 集成。
    @ObservationIgnored var externalApps: ExternalAppIntegration?
    /// 在浏览器打开网页。默认交给 `NSWorkspace`，测试换成记录收到的 URL。
    @ObservationIgnored var openWebPage: @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) }

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    @ObservationIgnored private var noticeTask: Task<Void, Never>?

    init(library: RepositoryLibrary, environment: GitEnvironment, credentials: CredentialBroker,
         drafts: CommitDraftStore? = nil, hub: AgentHub? = nil, notifier: AppNotifier? = nil) {
        self.library = library
        self.environment = environment
        self.credentials = credentials
        self.drafts = drafts
        self.hub = hub
        self.notifier = notifier
        if let hub {
            let assistant = AssistantModel(hub: hub)
            self.assistant = assistant
            assistant.currentSection = { [weak self] in self?.section ?? .changes }
        }
    }

    var currentItem: RepositoryListItem? {
        repository.flatMap { library.item(forPath: $0.root.path) }
    }

    // MARK: - 打开 / 关闭

    /// 新窗口打开什么（ux-lessons U16）：系统恢复的窗口按 `@SceneStorage` 记下的仓库和页各自恢复；
    /// 没有记录的窗口里，App 的第一个窗口打开最近一次的仓库，之后 ⌘N 新开的窗口显示欢迎页。
    enum Restoration: Equatable {
        case repository(path: String, section: WorkspaceSection?)
        case lastOpened
        case welcome

        static func plan(scenePath: String, sceneSection: String, isFirstWindow: Bool) -> Restoration {
            if !scenePath.isEmpty {
                return .repository(path: scenePath, section: WorkspaceSection(rawValue: sceneSection))
            }
            return isFirstWindow ? .lastOpened : .welcome
        }
    }

    /// 执行恢复。记下的仓库已不在列表里（被移除）时：第一个窗口退回最近一次的仓库，其余显示欢迎页。
    func restore(_ restoration: Restoration, isFirstWindow: Bool) {
        switch restoration {
        case .repository(let path, let section):
            guard library.item(forPath: path) != nil else {
                if isFirstWindow { restoreLastRepository() }
                return
            }
            open(path: path)
            if let section { selectSection(section) }
        case .lastOpened:
            restoreLastRepository()
        case .welcome:
            break
        }
    }

    /// 启动时：打开最近一次打开的仓库。
    func restoreLastRepository() {
        guard repository == nil, let item = library.mostRecentlyOpened else { return }
        open(path: item.path)
    }

    func open(path: String) {
        if repository?.root.path == path { return }
        repository?.stop()
        let model = RepositoryModel(root: URL(fileURLWithPath: path, isDirectory: true), environment: environment,
                                    credentials: credentials, windowID: id, drafts: drafts)
        model.onNotice = { [weak self] text, kind in self?.showNotice(text, kind: kind) }
        model.onActionNotice = { [weak self] text, action in self?.showNotice(text, kind: .success, action: action) }
        model.onOpenRepository = { [weak self] url in
            Task { await self?.openDirectory(url) }
        }
        model.onOpenExternally = { [weak self] role, url in self?.openExternally(role, url: url) }
        model.onRevealInFinder = { [weak self] urls in self?.revealInFinder(urls) }
        model.onOpenWebPage = { [weak self] url in self?.openWebPage(url) }
        model.externalEditorNameProvider = { [weak self] in self?.externalApps?.resolvedApp(.editor)?.name }
        model.onRequestSection = { [weak self, weak model] section in
            guard let self, self.repository === model else { return }
            self.selectSection(section)
        }
        model.onRequestIdentity = { [weak self, weak model] retry in
            guard let self, let model else { return }
            Task {
                let saved = await self.requestIdentity(reason: retry == nil ? .operationFailed : .beforeCommit, repository: model.root)
                if saved { retry?() }
            }
        }
        model.ai = ai
        model.notifier = notifier
        library.indicators.attachLive(model)
        repository = model
        retainedSections = [section]
        assistant?.repositoryDidChange(model)
        library.markOpened(path: path)
        reportLibrarySaveFailure()
        // 立即跑到第一次等待为止：git 在后台读着，主线程同时搭第一帧。排队的话要等第一帧画完才发出去，白等几十毫秒。
        Task.immediate {
            await model.start()
            // 启动期间又换了仓库：别给已经关掉的模型读页面数据。
            guard repository === model else { return }
            loadSectionData(section, in: model)
            await library.refreshMetadata(path: path)
        }
    }

    /// 打开任意目录（`-UGitOpenRepository`、拖入等）：先加进仓库列表再打开。
    func openDirectory(_ url: URL) async {
        let result = await library.add([url])
        reportLibrarySaveFailure()
        if let path = result.resolved.first {
            open(path: path)
        } else {
            showNotice(String(localized: "所选目录不是 Git 仓库：\(url.path)"), kind: .warning)
        }
    }

    func closeRepository() {
        repository?.stop()
        repository = nil
        assistant?.repositoryDidChange(nil)
    }

    // MARK: - 外部定位（`ugitctl reveal` / 审阅）

    /// 打开仓库并定位到提交或文件。仓库刚打开时 status / 历史还没读到，等一会儿（最多约 5 秒）再选。
    func reveal(_ target: ControlRevealTarget) {
        open(path: target.repositoryPath)
        guard let repository else { return }
        if target.commit != nil {
            selectSection(.history)
        } else if target.file != nil {
            selectSection(.changes)
        }
        Task { [weak self, weak repository] in
            for _ in 0..<50 {
                guard let repository, self?.repository === repository else { return }
                if repository.lastRefreshedAt != nil { break }
                try? await Task.sleep(for: .milliseconds(100))
            }
            guard let self, let repository, self.repository === repository else { return }
            if let sha = target.commit {
                repository.history.select(sha: sha, repository: repository.root, client: repository.client)
                guard let file = target.file else { return }
                for _ in 0..<50 {
                    if let match = repository.history.detail?.files.first(where: { $0.path == file }) {
                        repository.history.selectFile(match, repository: repository.root, client: repository.client)
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            } else if let file = target.file,
                      let item = ChangesModel.item(forPath: file, in: repository.changes.sections) {
                repository.changes.select(item, repository: repository.root, client: repository.client)
            }
        }
    }

    /// 点通知回来（M6）：打开仓库；CI 通知再切到 PR 页选中那个 PR。
    func openFromNotification(_ route: UGitNotification.Route, hosting: HostingServices?) {
        open(path: route.repositoryPath)
        guard let number = route.pullRequestNumber, let repository else { return }
        selectSection(.pullRequests)
        hosting?.model(for: repository).selectedPullRequestNumber = number
    }

    func selectSection(_ section: WorkspaceSection) {
        self.section = section
        if !retainedSections.contains(section) { retainedSections.append(section) }
        if let repository { loadSectionData(section, in: repository) }
    }

    /// 第一次进入某页时才加载它的数据（历史、图谱、工作树）；配置页每次进入都读一次磁盘（草稿有改动时保留）。
    private func loadSectionData(_ section: WorkspaceSection, in repository: RepositoryModel) {
        switch section {
        case .history: repository.ensureHistoryLoaded()
        case .graph: repository.ensureGraphLoaded()
        case .worktrees: repository.ensureWorktreesLoaded()
        case .config: repository.loadConfigEditor()
        default: break
        }
    }

    // MARK: - 克隆

    func presentClone() {
        guard clone == nil else { return }
        clone = CloneModel(environment: environment, credentials: credentials, windowID: id)
    }

    /// 克隆完成：加入仓库列表并打开。
    func finishClone(at url: URL) async {
        clone = nil
        let result = await library.add([url])
        let saveFailed = reportLibrarySaveFailure()
        if let path = result.resolved.first {
            open(path: path)
            if !saveFailed { showNotice(String(localized: "已克隆到 \(RepositoryListItem.abbreviatingHome(url.path))"), kind: .success) }
        }
    }

    // MARK: - 新建仓库

    /// 打开新建仓库弹窗；`directory` 不为空时在那个已有文件夹里直接创建（不建子文件夹）。
    func presentNewRepository(inPlace directory: URL? = nil) {
        nonRepositoryFolder = nil
        guard newRepository == nil else { return }
        let model = NewRepositoryModel(environment: environment, inPlace: directory, defaults: defaults)
        model.requestIdentity = { [weak self] root in
            guard let self else { return false }
            return await self.requestIdentity(reason: .newRepository, repository: root)
        }
        newRepository = model
        Task { await model.loadDefaults() }
    }

    /// 弹窗里的「创建」。
    func createNewRepository() {
        guard let model = newRepository, !model.isCreating else { return }
        Task {
            guard let outcome = await model.create() else { return }
            await finishNewRepository(outcome, model: model)
        }
    }

    func dismissNewRepository() {
        guard newRepository?.isCreating != true else { return }
        newRepository = nil
    }

    /// 创建完成：加入仓库列表并打开。
    private func finishNewRepository(_ outcome: NewRepositoryModel.Outcome, model: NewRepositoryModel) async {
        if newRepository === model { newRepository = nil }
        let result = await library.add([outcome.root])
        reportLibrarySaveFailure()
        if let path = result.resolved.first { open(path: path) }
        if let warning = outcome.warning {
            showNotice(warning, kind: .warning)
        } else {
            showNotice(String(localized: "已创建仓库 \(RepositoryListItem.abbreviatingHome(outcome.root.path))"), kind: .success)
        }
    }

    // MARK: - git 身份

    /// 弹「设置 git 身份」，等用户保存或取消。`true` 表示 git 现在能拿到身份。已有一个弹窗开着时直接返回 `false`。
    func requestIdentity(reason: GitIdentityPrompt.Reason, repository: URL?) async -> Bool {
        guard identityPrompt == nil else { return false }
        let client = environment.client
        let current = (try? await client.configuredIdentity(in: repository)) ?? GitIdentity()
        guard identityPrompt == nil else { return false }
        return await withCheckedContinuation { continuation in
            identityPrompt = GitIdentityPrompt(reason: reason, repository: repository, current: current, client: client) { [weak self] saved in
                self?.identityPrompt = nil
                continuation.resume(returning: saved)
            }
        }
    }

    /// 首次启动：用户级没有 git 身份就弹一次（点过「稍后」就不再主动弹，提交前的检查照旧拦）。
    /// 等 git 路径检测完（`GitEnvironment.health`）再查：没装命令行工具时跑 `/usr/bin/git` 会弹系统安装框。
    func checkIdentityOnLaunch() async {
        guard !defaults.bool(forKey: DefaultsKey.identityOnboardingDismissed) else { return }
        var waited = 0
        while environment.health == .checking, waited < 150 {
            try? await Task.sleep(for: .milliseconds(100))
            waited += 1
        }
        guard environment.isReady else { return }
        guard let has = try? await environment.client.hasExplicitIdentity(in: nil), !has else { return }
        if await requestIdentity(reason: .onboarding, repository: nil) == false {
            defaults.set(true, forKey: DefaultsKey.identityOnboardingDismissed)
        }
    }

    // MARK: - 仓库管理

    func presentAddPanel() {
        let urls = pickDirectories(DirectoryPanelRequest(
            allowsMultipleSelection: true,
            prompt: String(localized: "添加"),
            message: String(localized: "选择一个或多个 Git 仓库所在的文件夹")
        ))
        guard !urls.isEmpty else { return }
        Task { await addRepositories(urls) }
    }

    private static func runOpenPanel(_ request: DirectoryPanelRequest) -> [URL] {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = request.allowsMultipleSelection
        panel.prompt = request.prompt
        panel.message = request.message
        guard panel.runModal() == .OK else { return [] }
        return panel.urls
    }

    func addRepositories(_ urls: [URL]) async {
        let result = await library.add(urls)
        reportLibrarySaveFailure()
        if let first = result.added.first ?? result.existing.first {
            open(path: first)
        }
        // 只选了一个文件夹、它不是仓库：问要不要在这里创建（同 GitHub Desktop 的「create a repository here」）。
        if result.resolved.isEmpty, result.invalid.count == 1, let path = result.invalid.first {
            var isDirectory: ObjCBool = false
            if FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue {
                nonRepositoryFolder = URL(fileURLWithPath: path, isDirectory: true)
                return
            }
        }
        switch (result.added.count, result.invalid.count) {
        case (0, 0) where !result.existing.isEmpty:
            showNotice(String(localized: "仓库已在列表中"), kind: .info)
        case (let added, 0):
            showNotice(String(localized: "已添加 \(added) 个仓库"), kind: .success)
        case (0, let invalid):
            showNotice(String(localized: "\(invalid) 个目录不是 Git 仓库"), kind: .warning)
        case (let added, let invalid):
            showNotice(String(localized: "已添加 \(added) 个仓库，\(invalid) 个目录不是 Git 仓库"), kind: .warning)
        }
    }

    func rename(_ item: RepositoryListItem, to alias: String) {
        library.rename(path: item.path, alias: alias)
        reportLibrarySaveFailure()
        aliasEditing = nil
    }

    func confirmRemoval() {
        guard let item = removalCandidate else { return }
        removalCandidate = nil
        if repository?.root.path == item.path {
            closeRepository()
        }
        library.remove(path: item.path)
        guard !reportLibrarySaveFailure() else { return }
        showNotice(String(localized: "已从列表移除 \(item.title)（磁盘上的文件未改动）"), kind: .info)
    }

    /// 删掉工作树之后：它要是在仓库列表里，一并移除（目录已经不在了）。
    func forgetRepository(path: String) {
        let target = WorktreesModel.canonicalPath(path)
        guard let item = library.items.first(where: { WorktreesModel.canonicalPath($0.path) == target }) else { return }
        if repository?.root.path == item.path { closeRepository() }
        library.remove(path: item.path)
        reportLibrarySaveFailure()
    }

    /// 移动工作树之后：旧路径在仓库列表里就换成新路径（别名一并带过去）。
    func relocateRepository(from oldPath: String, to newPath: String) async {
        let target = WorktreesModel.canonicalPath(oldPath)
        guard let item = library.items.first(where: { WorktreesModel.canonicalPath($0.path) == target }) else { return }
        let alias = item.alias
        library.remove(path: item.path)
        reportLibrarySaveFailure()
        let result = await library.add([URL(fileURLWithPath: newPath, isDirectory: true)])
        reportLibrarySaveFailure()
        if let alias, let added = result.added.first ?? result.existing.first {
            library.rename(path: added, alias: alias)
            reportLibrarySaveFailure()
        }
    }

    func reveal(_ item: RepositoryListItem) {
        revealInFinder([URL(fileURLWithPath: item.path)])
    }

    // MARK: - 工作区扫描

    func presentScanPanel() {
        let urls = pickDirectories(DirectoryPanelRequest(
            allowsMultipleSelection: false,
            prompt: String(localized: "扫描"),
            message: String(localized: "选择要扫描的工作区目录，其中的 Git 仓库会全部加入列表")
        ))
        guard let url = urls.first else { return }
        startScan(url)
    }

    func startScan(_ root: URL) {
        scanTask?.cancel()
        scan = ScanState(root: root, progress: .init(directoriesVisited: 0, repositoriesFound: 0))
        let report: @Sendable (WorkspaceScanner.Progress) -> Void = { [weak self] progress in
            Task { @MainActor in
                guard let self, self.scan?.root == root else { return }
                self.scan?.progress = progress
            }
        }
        scanTask = Task { [weak self] in
            let scanner = WorkspaceScanner()
            do {
                let found = try await scanner.scan(root, progress: report)
                guard let self, !Task.isCancelled else { return }
                await self.finishScan(root: root, found: found)
            } catch {
                guard let self, self.scan?.root == root else { return }
                self.scan = nil
            }
        }
    }

    func cancelScan() {
        scanTask?.cancel()
        scanTask = nil
        if scan != nil {
            scan = nil
            showNotice(String(localized: "已取消扫描"), kind: .info)
        }
    }

    private func finishScan(root: URL, found: [URL]) async {
        let result = await library.add(found)
        reportLibrarySaveFailure()
        guard scan?.root == root else { return }
        scan = nil
        if let first = result.added.first ?? result.existing.first {
            open(path: first)
        }
        let folder = RepositoryListItem.abbreviatingHome(root.path)
        if found.isEmpty {
            showNotice(String(localized: "扫描完成：\(folder) 下没有找到 Git 仓库"), kind: .warning)
        } else {
            showNotice(String(localized: "扫描完成：找到 \(found.count) 个仓库，新增 \(result.added.count) 个"), kind: .success)
        }
    }

    // MARK: - 提示

    func performNoticeAction(_ action: Notice.Action) {
        notice = nil
        switch action {
        case .undoDiscard(let id):
            repository?.undoDiscard(id)
        case .undoHistory(let id):
            repository?.undoHistoryChange(id)
        case .openIntegrationSettings:
            // 设置窗口由状态栏按钮经 `openSettings` 打开（模型里拿不到 SwiftUI 的环境动作）。
            break
        }
    }

    /// 带按钮的提示多留一会儿（丢弃后 10 秒内可撤销）。
    /// 仓库列表没能写盘（SwiftData 报错）：改动已撤回，提示一句原因（不然界面像是改好了，下次启动又回去）。
    /// 返回是否失败了（失败时调用方别再用成功提示盖掉这句）。
    @discardableResult
    private func reportLibrarySaveFailure() -> Bool {
        guard let message = library.takeSaveFailure() else { return false }
        showNotice(String(localized: "仓库列表没能保存：\(message)"), kind: .warning)
        return true
    }

    func showNotice(_ text: String, kind: Notice.Kind, action: Notice.Action? = nil) {
        let notice = Notice(text: text, kind: kind, action: action)
        self.notice = notice
        noticeTask?.cancel()
        noticeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(action == nil ? 6 : 10))
            guard !Task.isCancelled, let self, self.notice?.id == notice.id else { return }
            self.notice = nil
        }
    }
}

// MARK: - 外部编辑器 / 终端

extension WindowModel {
    /// 用设置 › 集成 里选的编辑器 / 终端打开。没配置、选的应用已卸载、启动失败时在状态栏提示，按钮去设置。
    func openExternally(_ role: ExternalAppRole, url: URL) {
        guard let externalApps, let app = externalApps.resolvedApp(role) else {
            showNotice(Self.missingAppMessage(role), kind: .warning, action: .openIntegrationSettings)
            return
        }
        Task { [weak self] in
            do {
                try await externalApps.open(url, with: app, role: role)
            } catch {
                self?.showNotice(String(localized: "无法用 \(app.name) 打开：\(error.localizedDescription)"),
                                 kind: .warning, action: .openIntegrationSettings)
            }
        }
    }

    /// 用 uService 打开一份工作区配置。同一项目的另一个工作树已在 uService 里开着时，由它问要不要切过来。
    func openInUService(_ config: URL) {
        guard let externalApps, let app = externalApps.uService else {
            showNotice(String(localized: "没有安装 uService"), kind: .warning)
            return
        }
        Task { [weak self] in
            do {
                try await externalApps.launcher(app, config)
            } catch {
                self?.showNotice(String(localized: "无法用 \(app.name) 打开：\(error.localizedDescription)"), kind: .warning)
            }
        }
    }

    func openInEditor(_ item: RepositoryListItem) {
        openExternally(.editor, url: URL(fileURLWithPath: item.path, isDirectory: true))
    }

    func openInTerminal(_ item: RepositoryListItem) {
        openExternally(.terminal, url: URL(fileURLWithPath: item.path, isDirectory: true))
    }

    static func missingAppMessage(_ role: ExternalAppRole) -> String {
        switch role {
        case .editor: String(localized: "没有找到可用的编辑器，请在「设置 › 集成」中选择")
        case .terminal: String(localized: "没有找到可用的终端，请在「设置 › 集成」中选择")
        }
    }
}
