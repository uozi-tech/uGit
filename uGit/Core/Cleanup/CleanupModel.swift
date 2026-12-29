import Foundation
import GitKit
import Observation

/// 「仓库 ▸ 清理分支与工作树…」窗口的状态（docs/branch-cleanup.md §4）：扫哪些仓库、三档筛选、勾选、
/// 执行与 10 秒撤销。判定在 GitKit，扫描 / 复核 / 执行与命令行共用 `CleanupScanService` / `CleanupExecutor`。
///
/// 全 App 一份（窗口只有一个）；从菜单或工作树 / 分支页打开时经 `present(scope:)` 指定范围。
@Observable
final class CleanupModel {
    enum Scope: Hashable {
        case all
        /// 仓库列表里的一个分组（`RepositoryGrouping.Group.id`）。
        case group(String)
        /// 某个仓库（及它所有的工作树）。
        case repository(String)
    }

    enum Filter: String, CaseIterable, Identifiable {
        case all, safe, review, keep
        var id: String { rawValue }
    }

    /// 列表的一行：一个分支或工作树。
    ///
    /// 列表滚动时会反复读的东西（`id`、`displayName`、`verdict`、联动的工作树）在建行时算好存下来，
    /// 行视图求值不再拼字符串、不再调 `realpath`。
    struct Row: Identifiable, Equatable {
        let id: String
        let target: CleanupScanService.Target
        /// 扫描用的基准（执行前复核要用同一个）。
        let base: String?
        let item: ControlCleanupItem
        let verdict: GitCleanupVerdict
        /// 列表里的名字：分支是短名（远端分支带 remote 前缀）；工作树、孤儿目录在仓库目录里时是相对路径
        /// （`.claude/worktrees/agent-a3f9`），主工作树是仓库目录名，其余是缩写了 home 的路径。
        let displayName: String
        /// 分支检出所在的工作树那一行的 `id`（同一个仓库里）；没有检出在 linked worktree 里时为 `nil`。
        fileprivate(set) var linkedWorktreeID: String?
        /// 工作树 / 孤儿目录的规范路径（`GitClient.canonicalPath`），分支为 `nil`。
        let canonicalPath: String?

        init(target: CleanupScanService.Target, base: String?, item: ControlCleanupItem) {
            self.init(target: target, base: base, item: item, canonicalRoot: GitClient.canonicalPath(target.path))
        }

        /// `canonicalRoot` 是 `GitClient.canonicalPath(target.path)`（同一个仓库的行共用，只算一次）。
        init(target: CleanupScanService.Target, base: String?, item: ControlCleanupItem, canonicalRoot: String) {
            self.target = target
            self.base = base
            self.item = item
            id = CleanupCenter.Item.key(repository: target.path, item: item.id)
            verdict = GitCleanupVerdict(rawValue: item.verdict) ?? .keep
            if item.kind == "worktree" || item.kind == "directory", let path = item.path {
                let worktree = GitClient.canonicalPath(path)
                canonicalPath = worktree
                if worktree == canonicalRoot {
                    displayName = (canonicalRoot as NSString).lastPathComponent
                } else if worktree.hasPrefix(canonicalRoot + "/") {
                    displayName = String(worktree.dropFirst(canonicalRoot.count + 1))
                } else {
                    displayName = RepositoryListItem.abbreviatingHome(path)
                }
            } else {
                canonicalPath = nil
                displayName = item.name
            }
        }
    }

    /// 一个仓库的扫描结果。
    struct Section: Identifiable, Equatable {
        var id: String { target.path }
        var target: CleanupScanService.Target
        var base: String?
        /// 扫描失败、要显示出来的原因（git 出错）。还没定基准、仓库还没有提交、取消不放这里，看 `failureReason`。
        var failure: String?
        var fetchError: String?
        var pullRequestError: String?
        /// 读 PR 失败时的一键修复（「去 GitHub 批准」等）。
        var pullRequestFix: HostingErrorFix? = nil
        var rows: [Row]
        /// 结构化的失败原因（`nil` = 扫成了）。
        var failureReason: CleanupScanService.FailureReason? = nil
        /// 基准是怎么定的（自动的哪一条，还是用户选的）；没定下来时为 `nil`。
        var baseSource: CleanupScanService.BaseSource? = nil
        /// 可以选作基准的分支（`origin/dev`、`dev`…，常用的在前），给基准下拉用。
        var baseCandidates: [String] = []
        /// `baseCandidates` 开头像主干的个数（下拉在这之后画分隔线）。
        var baseTrunkCount = 0
        /// 用户给这个仓库选的基准（`CleanupBaseChoices`）；自动定的为 `nil`。
        var chosenBase: String? = nil
        /// 这是上一轮的结果，这一轮还没扫到它（扫描中显示为过期 / 变淡）。
        var isStale = false
        /// 这个仓库正在扫（整轮里轮到它，或者单独重扫，比如刚改了基准）。
        var isScanning = false
        /// 扫完的时间。
        var scannedAt: Date? = nil

        /// 还没定基准：自动规则定不下来（候选不止一个），或者之前选的基准没了。界面让用户从 `baseCandidates` 里选。
        var needsBase: Bool {
            if case .baseUnresolved = failureReason { return true }
            return false
        }

        /// 之前选过、现在已经不存在的基准（`needsBase` 时才可能有）。
        var missingBaseChoice: String? {
            if case .baseUnresolved(let missing) = failureReason { return missing }
            return nil
        }

        /// 仓库还没有任何提交（没有分支，也就没有可清理的）。
        var hasNoCommits: Bool { failureReason == .noCommits }

        /// 仓库列表里的这个文件夹已经不在了（没有跑 git；界面给「从仓库列表移除」）。
        var isDirectoryMissing: Bool { failureReason == .directoryMissing }

        /// 分组下的提示块，按显示顺序（纯值，界面照着画）。
        var notices: [Notice] {
            var notices: [Notice] = []
            if needsBase { notices.append(.needsBase) }
            if hasNoCommits { notices.append(.noCommits) }
            if isDirectoryMissing { notices.append(.directoryMissing) }
            if failure != nil { notices.append(.failure) }
            if fetchError != nil { notices.append(.fetchError) }
            if pullRequestError != nil { notices.append(.pullRequestError) }
            return notices
        }
    }

    /// 分组下的一种提示块。只有 `failure`（git 出错）是错误样式；还没有提交、文件夹不在了都不算扫描失败。
    enum Notice: Hashable {
        /// 还没定基准（要用户选）。
        case needsBase
        /// 仓库还没有提交（中性说明）。
        case noCommits
        /// 文件夹不在了（中性说明 +「从仓库列表移除」）。
        case directoryMissing
        /// git 出错（错误样式，保留原始输出）。
        case failure
        /// 获取远端失败（提醒）。
        case fetchError
        /// 读 PR 失败（提醒）。
        case pullRequestError
    }

    /// 勾选的汇总（`selectionSummary`）。
    struct SelectionSummary: Equatable {
        /// 勾选的行数（只算还在结果里的）。
        var count = 0
        /// 其中「需确认」的。
        var review = 0
        /// 勾选的工作树 / 目录量好的占用之和。
        var bytes: Int64 = 0
        /// 勾选的工作树 / 目录里还在量的个数。
        var measuring = 0
        var isEmpty: Bool { count == 0 }
    }

    /// 一轮扫描的进度（`scanProgress`，整轮扫描时才有）。
    struct ScanProgress: Equatable {
        /// 这一轮要扫的仓库数。
        var total: Int
        /// 已经扫完的仓库数。
        var completed: Int
        /// 正在扫的仓库（标题，按范围里的顺序）。
        var running: [String]
        /// 同上，仓库路径（`Section.id`）。
        var runningPaths: [String] = []
        /// 这一轮开始时还没有任何结果（首次扫描）；`false` 是重扫（旧结果留着、标成 `isStale`）。
        var isInitial: Bool
        /// 0…1。
        var fraction: Double { total == 0 ? 1 : Double(completed) / Double(total) }
    }

    /// 扫描处在哪个阶段。
    enum ScanPhase: Equatable {
        /// 没在扫。
        case idle
        /// 首次扫描：还没有任何结果（列表空着，显示进度）。
        case initial
        /// 重扫：旧结果留着，正在逐个仓库更新。
        case rescanning
    }

    /// 上一次执行的结果（底栏显示，10 秒内可撤销分支删除）。
    struct LastRun: Equatable {
        let id = UUID()
        var deleted: Int
        /// 本地与远端分支。
        var branches: Int
        var directories: Int
        /// 删掉的工作树与目录量得出的占用之和。
        var freedBytes: Int64 = 0
        /// 能撤销的分支删除（清理记录 id）。
        var undoableEntries: [String]
        var archives: [String]
        /// 没删成的项：名字 + 原因。
        var problems: [Problem]
        var undoDeadline: Date
        var undone = false
        /// 中途取消了：`total` 项里做了 `deleted` 项，其余没开始（`notStarted`，不算进 `problems`）。
        var cancelled = false
        /// 这次要清的项数（勾选数）。
        var total = 0
        var notStarted = 0

        struct Problem: Equatable {
            var name: String
            var message: String
        }
    }

    /// 执行中的进度（底栏读它）。事件按 `progressInterval` 合并后一次写进来，几百项也不会每项刷一遍界面。
    struct ApplyProgress: Equatable {
        /// 这次要清的项数（勾选数）。
        var total: Int
        /// 有了结果的项（删掉的、没删成的、取消的）。
        var completed = 0
        var deleted = 0
        /// 没删成的（不含取消后没开始的）。
        var failed = 0
        /// 正在执行的仓库（标题，按勾选的顺序）。
        var running: [String] = []
        /// 最近开始的一步。
        var step: ApplyStep?
        /// 点了取消，等正在做的那一项 / 那一批做完。
        var isCancelling = false

        var fraction: Double { total == 0 ? 1 : Double(completed) / Double(total) }
    }

    /// 正在做的一步（文案在 `CleanupApplyText`）。
    enum ApplyStep: Equatable {
        /// 执行前重新核对这个仓库。
        case verifying(repository: String)
        /// 删一项或一批：`name` 是单项时那一行的名字。
        case deleting(CleanupExecutor.Step, count: Int, name: String?, repository: String)
        /// 删完工作树后整理工作树记录。
        case pruning(repository: String)
    }

    /// 执行后一行的结果（列表里就地标出，行不挪位置；取消后没开始的项不标、保持勾选）。
    enum RowOutcome: Equatable {
        case deleted
        /// 没删成（复核时变了、远端拒绝……）：原因。
        case failed(String)
    }

    /// 执行进度合并上屏的间隔（ux-lessons K5）。
    static let progressInterval: Duration = .milliseconds(100)

    /// 撤销保留多久。
    static let undoInterval: Duration = .seconds(10)

    @ObservationIgnored let library: RepositoryLibrary
    @ObservationIgnored let environment: GitEnvironment
    @ObservationIgnored let credentials: CredentialBroker?
    /// 联网扫描时读 PR 证据（没有时只看 git）；也用来查托管平台上的默认分支。
    @ObservationIgnored var hosting: HostingServices? {
        didSet { defaultBranchLookup = hosting.map(CleanupDefaultBranchLookup.hosting) }
    }
    @ObservationIgnored let store: CleanupStore?
    /// 用户给各仓库选的基准（窗口、命令行、执行前复核共用）。
    @ObservationIgnored let baseChoices: CleanupBaseChoices
    /// 跨扫描复用的提交落地结论：重扫（切范围、勾「包含远端分支」、清理后）时没变的分支不再判。
    @ObservationIgnored let scanCache = GitCleanupScanCache()
    /// 托管平台上的默认分支（没有 `origin/HEAD` 时定基准用）；接上 `hosting` 时自动建。
    @ObservationIgnored private var defaultBranchLookup: CleanupDefaultBranchLookup?
    /// 执行登记（窗口里开着该仓库就走它的 `performExternal`，否则登记后台操作）。
    @ObservationIgnored let center: CleanupCenter
    /// 窗口里打开着的仓库：它们所在的工作树一律保留。
    @ObservationIgnored var openRepositories: () -> [String] = { [] }

    var scope: Scope = .all
    /// 扫描前先 `fetch --all --prune`（账号凭据、不弹窗），并读托管平台的 PR 证据。
    var fetchFirst = false
    /// 把远端分支也列进来（只能清「可清理」的，删了会影响其他人）。
    var includeRemote = false
    var filter: Filter = .all {
        didSet { if filter != oldValue { rebuildVisibleSections() } }
    }
    /// 各仓库的结果，按范围里的顺序。扫描中逐个仓库到达（扫完一个就进来）；重扫时旧结果留着、标 `isStale`。
    private(set) var sections: [Section] = []
    /// 至少完整扫完过一轮（取消的不算）。
    private(set) var hasScanned = false
    /// 有扫描在跑：整轮扫描，或者单独重扫某个仓库（改了基准、清理之后）。
    private(set) var isScanning = false
    /// 上一轮扫完的时间。
    private(set) var scannedAt: Date?
    /// 整轮扫描的进度；没在整轮扫描时为 `nil`（单独重扫某个仓库看 `Section.isScanning`）。
    private(set) var scanProgress: ScanProgress?
    /// 上一轮是被取消的（`cancelScan`）：没扫到的仓库不在 `sections` 里，扫到一半的留着旧结果（`isStale`）。
    private(set) var lastScanCancelled = false
    /// 勾选的行（`Row.id`）。保留项不能勾。可能留着已经不在结果里的 id（换了范围、扫描取消），汇总与 `selectedRows` 只算在的。
    private(set) var selection: Set<String> = []
    /// 勾选的汇总（底栏读它）：勾一行、量完一个占用时增量更新，不随行数涨；结果整批变了才按勾选重算。
    private(set) var selectionSummary = SelectionSummary()

    // 预先算好的派生数据（`sections` / `filter` / `selection` 变了才重算），列表滚动时读它们不再全量遍历。
    /// 全部行（按仓库、仓库内按扫描结果的顺序）。
    private(set) var allRows: [Row] = []
    /// 当前筛选下要显示的分区（空分区不显示；扫描失败、还没定基准的仓库总是显示）。
    private(set) var visibleSections: [Section] = []
    /// 勾选的行，按列表顺序。现算（O(行数)）：只给确认框、执行和测试用，底栏读 `selectionSummary`。
    var selectedRows: [Row] { allRows.filter { selection.contains($0.id) } }
    @ObservationIgnored private var rowsByID: [String: Row] = [:]
    /// 工作树那一行的 id → 检出在它里面的分支行的 id。
    @ObservationIgnored private var branchIDsByWorktreeID: [String: [String]] = [:]
    @ObservationIgnored private var counts: [Filter: Int] = [:]
    /// 右侧详情显示的行。
    var focusedID: String?
    /// 工作树 / 孤儿目录占用的磁盘空间（`Row.id` → 字节；量不出来的没有）。扫完在后台量，只量能清的项。
    private(set) var sizes: [String: Int64] = [:]
    /// 还在量的行。
    private(set) var measuring: Set<String> = []
    /// 「清理所选」的确认框。
    var isConfirming = false
    private(set) var isApplying = false
    private(set) var lastRun: LastRun?
    /// 执行中的进度；没在执行时为 `nil`。
    private(set) var applyProgress: ApplyProgress?
    /// 这次执行里各行的结果（`Row.id` →）：行视图各自读自己那一项。
    private(set) var applyOutcomes: [String: RowOutcome] = [:]
    /// 批量大小与仓库并行数（探针换成 `.serial` 对照）。
    @ObservationIgnored var executionTuning = CleanupExecutor.Tuning.standard
    /// 进度合并上屏了几次（探针：几百项的执行不该刷几百次）。
    @ObservationIgnored private(set) var progressFlushes = 0
    @ObservationIgnored private var cancellation: CleanupExecutor.Cancellation?
    @ObservationIgnored private var pendingProgress: [PendingProgress] = []
    @ObservationIgnored private var progressFlushTask: Task<Void, Never>?
    /// 这次执行的各个仓库（`applyAll` 的 job 序号 →）。
    @ObservationIgnored private var applyTargets: [CleanupScanService.Target] = []
    @ObservationIgnored private var applyFinishedKeys: Set<String> = []

    nonisolated private enum PendingProgress: Sendable {
        case event(job: Int, CleanupExecutor.Event)
        case repositoryDone(job: Int)
    }

    @ObservationIgnored private var scanTask: Task<Void, Never>?
    /// 单独重扫某个仓库的任务（按仓库路径）。
    @ObservationIgnored private var refreshTasks: [String: Task<Void, Never>] = [:]
    /// 每个仓库的扫描代次：发起扫描时加一，结果回来时代次对不上（又发起了新的扫描、取消了）就丢掉。
    @ObservationIgnored private var generations: [String: Int] = [:]
    /// 这一轮整轮扫描的范围（排 `sections` 的顺序）。
    @ObservationIgnored private var order: [String] = []
    /// 扫各仓库时用的选项指纹（包含远端、先获取）：切范围时同样选项下刚扫过的仓库不重扫。
    @ObservationIgnored private var scanKeys: [String: String] = [:]
    @ObservationIgnored private var sizeTasks: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var undoTimer: Task<Void, Never>?

    /// 切范围时，同样选项下多久以内扫过的仓库直接用旧结果（同 `CleanupHints.freshness`）。
    static let reuseInterval: TimeInterval = 60

    init(library: RepositoryLibrary, environment: GitEnvironment, credentials: CredentialBroker?, store: CleanupStore?, center: CleanupCenter,
         baseChoices: CleanupBaseChoices = .shared) {
        self.library = library
        self.environment = environment
        self.credentials = credentials
        self.store = store
        self.center = center
        self.baseChoices = baseChoices
    }

    // MARK: - 范围

    /// 打开窗口时调用：换了范围（或还没扫过）就重扫。
    func present(scope: Scope) {
        guard scope != self.scope || !hasScanned else { return }
        self.scope = scope
        scan(reusingRecent: hasScanned)
    }

    func setIncludeRemote(_ on: Bool) {
        guard on != includeRemote else { return }
        includeRemote = on
        scan()
    }

    func select(scope: Scope) {
        guard scope != self.scope else { return }
        self.scope = scope
        scan(reusingRecent: true)
    }

    /// 范围下拉里的选项：全部、当前范围的仓库（若是单个仓库）、各分组（不含「最近」）。
    var scopeChoices: [Scope] {
        var choices: [Scope] = [.all]
        if case .repository = scope { choices.append(scope) }
        choices += library.groups.filter { $0.kind != .recent }.map { .group($0.id) }
        return choices
    }

    func title(for scope: Scope) -> String {
        switch scope {
        case .all:
            return String(localized: "全部仓库")
        case .group(let id):
            return library.groups.first { $0.id == id }?.label ?? String(localized: "分组")
        case .repository(let path):
            return library.item(forPath: path)?.title ?? URL(fileURLWithPath: path).lastPathComponent
        }
    }

    private var targets: [CleanupScanService.Target] {
        switch scope {
        case .all:
            return CleanupScanService.targets(for: library.items)
        case .group(let id):
            let members = library.groups.first { $0.id == id }?.items.map(\.item) ?? []
            return CleanupScanService.targets(for: members)
        case .repository(let path):
            return CleanupScanService.targets(forManagedPath: path, in: library.items)
        }
    }

    private var network: CleanupNetwork { .credentials(credentials, client: environment.client) }

    // MARK: - 扫描

    /// 扫描所处的阶段（首次 / 重扫 / 没在扫）。
    var scanPhase: ScanPhase {
        guard isScanning else { return .idle }
        if let scanProgress { return scanProgress.isInitial ? .initial : .rescanning }
        return .rescanning
    }

    private func options() -> CleanupScanService.Options {
        CleanupScanService.Options(
            fetch: fetchFirst, includeRemoteBranches: includeRemote, inUsePaths: openRepositories(),
            pullRequests: hosting.map(CleanupPullRequests.hosting), baseOverrides: baseChoices.all,
            defaultBranchLookup: defaultBranchLookup, cache: scanCache
        )
    }

    private var scanKey: String { "\(includeRemote)|\(fetchFirst)" }

    /// 整轮扫描当前范围的仓库。结果逐个仓库进 `sections`（顺序仍按范围）；旧结果留到新结果来，期间标 `isStale`；
    /// 不在新范围里的仓库立即移出。没变的分支靠 `scanCache` 不再判。
    ///
    /// `reusingRecent`：同样选项下 `reuseInterval` 以内扫过、不过期的仓库直接用旧结果（切范围时用）；刷新按钮不复用。
    func scan(reusingRecent: Bool = false) {
        if !isApplying, !applyOutcomes.isEmpty { applyOutcomes = [:] }
        scanTask?.cancel()
        for task in refreshTasks.values { task.cancel() }
        refreshTasks = [:]
        let targets = targets
        order = targets.map(\.path)
        let keys = Set(order)
        let now = Date()
        let key = scanKey
        let reusable: Set<String> = reusingRecent ? Set(sections.filter { section in
            !section.isStale && section.failureReason == nil && scanKeys[section.target.path] == key
                && section.scannedAt.map { now.timeIntervalSince($0) < Self.reuseInterval } == true
        }.map(\.target.path)) : []
        let pending = targets.filter { !reusable.contains($0.path) }

        sections = order.compactMap { path in
            guard var section = sections.first(where: { $0.target.path == path }) else { return nil }
            section.isStale = !reusable.contains(path)
            section.isScanning = false
            return section
        }
        for (path, task) in sizeTasks where !keys.contains(path) { task.cancel(); sizeTasks[path] = nil }
        var generation: [String: Int] = [:]
        for target in pending {
            generations[target.path, default: 0] += 1
            generation[target.path] = generations[target.path]
        }
        let initial = !hasScanned && sections.isEmpty
        lastScanCancelled = false
        rebuildIndex()
        guard !pending.isEmpty else {
            finishRound()
            return
        }
        scanProgress = ScanProgress(total: pending.count, completed: 0, running: [], runningPaths: [], isInitial: initial)
        updateIsScanning()

        let options = options()
        let client = environment.client
        let fetch = CleanupScanService.fetcher(client: client, network: network)
        let roundGeneration = generation
        scanTask = Task { [weak self] in
            _ = await CleanupScanService.scanAll(pending, options: options, client: client, fetch: fetch, onEvent: { [weak self] event in
                await self?.handle(event, targets: pending, generation: roundGeneration, key: key)
            })
            guard let self, !Task.isCancelled else { return }
            self.finishRound()
        }
    }

    /// 取消正在跑的扫描（整轮与单独重扫）：在跑的 git 子进程随之终止；已经到的结果留着，
    /// 没扫到的仓库保留上一轮的结果（`isStale`）或者不出现。
    func cancelScan() {
        guard isScanning else { return }
        scanTask?.cancel()
        scanTask = nil
        for task in refreshTasks.values { task.cancel() }
        refreshTasks = [:]
        for path in order { generations[path, default: 0] += 1 }
        for index in sections.indices { sections[index].isScanning = false }
        scanProgress = nil
        lastScanCancelled = true
        updateIsScanning()
        rebuildIndex()
    }

    /// 单独重扫一个仓库（改了基准之后、清理 / 撤销之后）：别的仓库不动。整轮扫描正在跑时，
    /// 这个仓库在那一轮里的结果作废，以这次为准。
    func rescan(_ target: CleanupScanService.Target) {
        let path = target.path
        generations[path, default: 0] += 1
        let generation = generations[path] ?? 0
        refreshTasks[path]?.cancel()
        if let index = sections.firstIndex(where: { $0.target.path == path }) {
            sections[index].isScanning = true
            sections[index].isStale = true
        }
        let options = options()
        let client = environment.client
        let fetch = CleanupScanService.fetcher(client: client, network: network)
        let key = scanKey
        refreshTasks[path] = Task { [weak self] in
            let report = await Self.scanOne(target, options: options, client: client, fetch: fetch)
            guard let self, !Task.isCancelled, self.generations[path] == generation else { return }
            self.refreshTasks[path] = nil
            self.apply(report, key: key)
            self.updateIsScanning()
        }
        updateIsScanning()
        rebuildIndex()
    }

    @concurrent
    private static func scanOne(_ target: CleanupScanService.Target, options: CleanupScanService.Options, client: GitClient,
                                fetch: @escaping @Sendable (URL, [String]) async throws -> Void) async -> CleanupScanService.Report {
        await CleanupScanService.scan(target, options: options, client: client, fetch: fetch)
    }

    private func handle(_ event: CleanupScanService.Event, targets: [CleanupScanService.Target],
                        generation: [String: Int], key: String) {
        switch event {
        case .started(let index):
            let target = targets[index]
            guard generations[target.path] == generation[target.path] else { return }
            if let position = sections.firstIndex(where: { $0.target.path == target.path }) {
                sections[position].isScanning = true
            }
            if var progress = scanProgress {
                let running = targets.filter { progress.runningPaths.contains($0.path) || $0.path == target.path }
                progress.runningPaths = running.map(\.path)
                progress.running = running.map(\.title)
                scanProgress = progress
            }
        case .finished(let index, let report):
            let target = targets[index]
            if var progress = scanProgress {
                progress.completed += 1
                if let position = progress.runningPaths.firstIndex(of: target.path) {
                    progress.runningPaths.remove(at: position)
                    progress.running.remove(at: position)
                }
                scanProgress = progress
            }
            guard generations[target.path] == generation[target.path] else { return }
            apply(report, key: key)
        }
    }

    private func finishRound() {
        scanTask = nil
        scanProgress = nil
        hasScanned = true
        scannedAt = Date()
        updateIsScanning()
    }

    private func updateIsScanning() {
        let scanning = scanProgress != nil || !refreshTasks.isEmpty
        if scanning != isScanning { isScanning = scanning }
    }

    /// 一个仓库的结果到了：替换（或按范围顺序插入）它的分区，更新勾选、详情、占用。取消的结果不覆盖旧的。
    private func apply(_ report: CleanupScanService.Report, key: String) {
        let path = report.target.path
        let existing = sections.firstIndex { $0.target.path == path }
        if report.failureReason == .cancelled {
            if let existing { sections[existing].isScanning = false }
            rebuildIndex()
            return
        }
        let section = Self.section(for: report, chosenBase: baseChoices.base(for: path))
        if let existing {
            sections[existing] = section
        } else {
            let rank = order.firstIndex(of: path) ?? Int.max
            let position = sections.firstIndex { (order.firstIndex(of: $0.target.path) ?? Int.max) > rank } ?? sections.endIndex
            sections.insert(section, at: position)
        }
        scanKeys[path] = key

        // 可清理的默认勾上；之前勾过、这次仍能清的保留勾选（只动这个仓库的行）。
        let prefix = CleanupCenter.Item.key(repository: path, item: "")
        let previous = selection.filter { $0.hasPrefix(prefix) }
        var updated = selection.subtracting(previous)
        for row in section.rows where row.verdict == .safe || (row.verdict == .review && previous.contains(row.id)) {
            updated.insert(row.id)
        }
        selection = updated
        rebuildIndex()
        if let focusedID, rowsByID[focusedID] == nil { self.focusedID = nil }
        measureSizes(section)
    }

    /// 报告 → 分区（建行时把行的派生数据算好）。
    static func section(for report: CleanupScanService.Report, chosenBase: String?) -> Section {
        let snapshot = ControlCleanup.snapshot(report)
        let root = GitClient.canonicalPath(report.target.path)
        var rows = snapshot.items.map { Row(target: report.target, base: snapshot.base, item: $0, canonicalRoot: root) }
        var worktreeIDs: [String: String] = [:]
        for row in rows where row.item.kind == "worktree" {
            if let path = row.canonicalPath { worktreeIDs[path] = row.id }
        }
        for index in rows.indices {
            guard let worktree = rows[index].item.worktree else { continue }
            rows[index].linkedWorktreeID = worktreeIDs[GitClient.canonicalPath(worktree)]
        }
        let shownFailure: String?
        switch report.failureReason {
        case .git?: shownFailure = snapshot.error
        default: shownFailure = nil
        }
        return Section(
            target: report.target, base: snapshot.base, failure: shownFailure, fetchError: snapshot.fetchError,
            pullRequestError: snapshot.pullRequestError, pullRequestFix: report.pullRequestFix, rows: rows, failureReason: report.failureReason,
            baseSource: report.baseSource, baseCandidates: report.baseCandidates, baseTrunkCount: report.baseCandidateTrunkCount, chosenBase: chosenBase,
            isStale: false, isScanning: false, scannedAt: Date()
        )
    }

    // MARK: - 基准

    /// 用户给某个仓库选的基准（自动定的为 `nil`）。
    func chosenBase(for target: CleanupScanService.Target) -> String? {
        baseChoices.base(for: target.path)
    }

    /// 给某个仓库指定基准（从 `Section.baseCandidates` 里选；`nil` = 回到自动）：记下来（命令行、执行前复核也用它），
    /// 然后只重扫这一个仓库。
    func setBase(_ base: String?, for target: CleanupScanService.Target) {
        let normalized = base?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = normalized?.isEmpty == false ? normalized : nil
        guard value != baseChoices.base(for: target.path) else { return }
        baseChoices.set(value, for: target.path)
        if let index = sections.firstIndex(where: { $0.target.path == target.path }) {
            sections[index].chosenBase = value
        }
        rescan(target)
    }

    // MARK: - 占用空间

    /// 只量能清的工作树与孤儿目录（保留项不会腾出空间，主工作树可能很大）。旧的值留到新值来（不闪）。按仓库量，
    /// 一个仓库的结果到了只重量这个仓库的。
    private func measureSizes(_ section: Section) {
        let path = section.target.path
        sizeTasks[path]?.cancel()
        var byPath: [String: String] = [:]
        for row in section.rows where Self.isMeasurable(row) {
            if let path = row.item.path { byPath[path] = row.id }
        }
        let ids = Set(byPath.values)
        let prefix = CleanupCenter.Item.key(repository: path, item: "")
        sizes = sizes.filter { !$0.key.hasPrefix(prefix) || ids.contains($0.key) }
        measuring = measuring.filter { !$0.hasPrefix(prefix) }.union(ids)
        rebuildSelectionSummary()
        guard !byPath.isEmpty else {
            sizeTasks[path] = nil
            return
        }
        let paths = Array(byPath.keys).sorted()
        sizeTasks[path] = Task { [weak self] in
            await CleanupSizes.measure(paths) { path, size in
                await MainActor.run {
                    guard let self, !Task.isCancelled, let id = byPath[path] else { return }
                    let old = self.sizes[id]
                    if let size { self.sizes[id] = size } else { self.sizes[id] = nil }
                    let wasMeasuring = self.measuring.remove(id) != nil
                    if self.selection.contains(id), let row = self.rowsByID[id], Self.isMeasurable(row) {
                        self.selectionSummary.bytes += (size ?? 0) - (old ?? 0)
                        if wasMeasuring { self.selectionSummary.measuring -= 1 }
                    }
                }
            }
        }
    }

    static func isMeasurable(_ row: Row) -> Bool {
        (row.item.kind == "worktree" || row.item.kind == "directory") && row.verdict != .keep && row.item.path != nil
    }

    /// 这些行能腾出的空间：量好的加起来；`pending` 表示还有在量的。
    func reclaimable(_ rows: [Row]) -> (bytes: Int64, pending: Bool) {
        let measurable = rows.filter(Self.isMeasurable)
        return (measurable.compactMap { sizes[$0.id] }.reduce(0, +), measurable.contains { measuring.contains($0.id) })
    }

    // MARK: - 列表

    func count(_ filter: Filter) -> Int { counts[filter] ?? 0 }

    private func rebuildIndex() {
        allRows = sections.flatMap(\.rows)
        var byID: [String: Row] = [:]
        var branches: [String: [String]] = [:]
        var counts: [Filter: Int] = [.all: allRows.count, .safe: 0, .review: 0, .keep: 0]
        for row in allRows {
            byID[row.id] = row
            if let worktree = row.linkedWorktreeID { branches[worktree, default: []].append(row.id) }
            switch row.verdict {
            case .safe: counts[.safe, default: 0] += 1
            case .review: counts[.review, default: 0] += 1
            case .keep: counts[.keep, default: 0] += 1
            }
        }
        rowsByID = byID
        branchIDsByWorktreeID = branches
        self.counts = counts
        rebuildVisibleSections()
        rebuildSelectionSummary()
    }

    private func rebuildVisibleSections() {
        let filter = filter
        visibleSections = sections.compactMap { section in
            var section = section
            if filter != .all { section.rows = section.rows.filter { Self.matches($0, filter) } }
            let keep = !section.rows.isEmpty || section.failure != nil || section.fetchError != nil || section.needsBase
                || (filter == .all && (section.hasNoCommits || section.isDirectoryMissing))
            return keep ? section : nil
        }
    }

    /// 按勾选重算汇总（O(勾选数)）：结果整批变了、占用重量时调。
    private func rebuildSelectionSummary() {
        var summary = SelectionSummary()
        for id in selection {
            guard let row = rowsByID[id] else { continue }
            Self.add(row, sign: 1, to: &summary, sizes: sizes, measuring: measuring)
        }
        if summary != selectionSummary { selectionSummary = summary }
    }

    private static func add(_ row: Row, sign: Int, to summary: inout SelectionSummary, sizes: [String: Int64], measuring: Set<String>) {
        summary.count += sign
        if row.verdict == .review { summary.review += sign }
        guard isMeasurable(row) else { return }
        summary.bytes += Int64(sign) * (sizes[row.id] ?? 0)
        if measuring.contains(row.id) { summary.measuring += sign }
    }

    private static func matches(_ row: Row, _ filter: Filter) -> Bool {
        switch filter {
        case .all: true
        case .safe: row.verdict == .safe
        case .review: row.verdict == .review
        case .keep: row.verdict == .keep
        }
    }

    var focused: Row? { focusedID.flatMap { rowsByID[$0] } }

    /// 按 `Row.id` 取行（O(1)）。
    func row(id: String) -> Row? { rowsByID[id] }

    func isSelectable(_ row: Row) -> Bool { row.verdict != .keep && !isApplying }

    /// 勾选 / 取消。分支检出在某个工作树里时两者一起：勾分支带上工作树，取消工作树也取消分支
    /// （git 不让删检出着的分支，执行时先删工作树）。
    func toggle(_ row: Row) {
        guard isSelectable(row) else { return }
        let on = !selection.contains(row.id)
        set(row, on)
        if row.item.kind == "branch", on, let worktree = linkedWorktree(of: row) {
            set(worktree, true)
        }
        if row.item.kind == "worktree", !on {
            for id in branchIDsByWorktreeID[row.id] ?? [] {
                if let branch = rowsByID[id] { set(branch, false) }
            }
        }
    }

    private func set(_ row: Row, _ on: Bool) {
        guard row.verdict != .keep else { return }
        if on {
            guard selection.insert(row.id).inserted else { return }
        } else {
            guard selection.remove(row.id) != nil else { return }
        }
        // 增量更新汇总：勾一行是 O(1)。
        Self.add(row, sign: on ? 1 : -1, to: &selectionSummary, sizes: sizes, measuring: measuring)
    }

    /// 分支检出所在的工作树那一行。
    func linkedWorktree(of row: Row) -> Row? {
        row.linkedWorktreeID.flatMap { rowsByID[$0] }
    }

    // MARK: - 执行

    func apply() {
        isConfirming = false
        let rows = selectedRows
        guard !rows.isEmpty, !isApplying else { return }
        isApplying = true
        undoTimer?.cancel()
        lastRun = nil
        applyOutcomes = [:]
        var targets: [CleanupScanService.Target] = []
        var groups: [String: [Row]] = [:]
        for row in rows {
            if groups[row.target.path] == nil { targets.append(row.target) }
            groups[row.target.path, default: []].append(row)
        }
        let jobs = targets.map { target in
            let group = groups[target.path] ?? []
            return CleanupExecutor.Job(selections: group.map { CleanupExecutor.Selection(id: $0.item.id, token: $0.item.token) },
                                       target: target, base: group.first?.base)
        }
        applyTargets = targets
        applyFinishedKeys = []
        pendingProgress = []
        applyProgress = ApplyProgress(total: rows.count)
        let cancellation = CleanupExecutor.Cancellation()
        self.cancellation = cancellation
        let registration = center.register(cancellation)
        let client = environment.client
        let inUse = openRepositories()
        let paths = targets.map(\.path)
        Task {
            let executed = await CleanupExecutor.applyAll(
                jobs, inUsePaths: inUse, client: client, store: store, network: network, baseChoices: baseChoices,
                cache: scanCache, tuning: executionTuning, cancellation: cancellation,
                // 外层 Task 本来就强持有 self 直到执行结束，这里不用 weak。
                progress: { job, event in await self.receive(.event(job: job, event)) },
                run: { [center] job, title, work in try await center.run(repositoryPath: paths[job], title: title, work) },
                finished: { job, results in
                    self.library.forgetDeletedWorktrees(results)
                    self.receive(.repositoryDone(job: job))
                }
            )
            center.unregister(registration)
            flushProgress()
            var results: [CleanupExecutor.Result] = []
            var freed: Int64 = 0
            var touched: [String] = []
            for (index, group) in executed.enumerated() {
                let path = paths[index]
                results += group
                freed += group.filter { $0.status == .deleted }
                    .compactMap { sizes[CleanupCenter.Item.key(repository: path, item: $0.id)] }.reduce(0, +)
                // 只重扫真的动过的仓库（取消后一项都没开始的不用重扫）。
                if group.contains(where: { $0.status != .cancelled }) { touched.append(path) }
            }
            finish(results, total: rows.count, cancelled: cancellation.isCancelled, freed: freed, repositories: touched)
        }
    }

    /// 取消正在执行的清理：正在做的那一项 / 那一批做完就停（不留下做了一半的项），之后的不再开始。
    /// 已经删掉的不恢复（分支照样 10 秒内可撤销）。
    func cancelApply() {
        guard isApplying, let cancellation, var progress = applyProgress, !progress.isCancelling else { return }
        cancellation.cancel()
        progress.isCancelling = true
        applyProgress = progress
    }

    /// 执行事件先攒着，`progressInterval` 后一次写进 `applyProgress` / `applyOutcomes`。
    private func receive(_ event: PendingProgress) {
        pendingProgress.append(event)
        guard progressFlushTask == nil else { return }
        progressFlushTask = Task { [weak self] in
            try? await Task.sleep(for: Self.progressInterval)
            guard !Task.isCancelled else { return }
            self?.flushProgress()
        }
    }

    private func flushProgress() {
        progressFlushTask?.cancel()
        progressFlushTask = nil
        guard !pendingProgress.isEmpty, var progress = applyProgress else { return }
        var outcomes = applyOutcomes
        var running = Set(progress.running)
        for pending in pendingProgress {
            switch pending {
            case .repositoryDone(let job):
                running.remove(applyTargets[job].title)
            case .event(let job, let event):
                let target = applyTargets[job]
                switch event {
                case .verifying:
                    running.insert(target.title)
                    progress.step = .verifying(repository: target.title)
                case .started(let ids, let step):
                    let name = ids.count == 1 ? rowsByID[CleanupCenter.Item.key(repository: target.path, item: ids[0])]?.displayName : nil
                    progress.step = .deleting(step, count: ids.count, name: name ?? ids.first.map(Self.shortName), repository: target.title)
                case .pruning:
                    progress.step = .pruning(repository: target.title)
                case .finished(let result):
                    let key = CleanupCenter.Item.key(repository: target.path, item: result.id)
                    guard applyFinishedKeys.insert(key).inserted else { continue }
                    progress.completed += 1
                    switch result.status {
                    case .deleted:
                        progress.deleted += 1
                        outcomes[key] = .deleted
                    case .cancelled:
                        break
                    default:
                        progress.failed += 1
                        outcomes[key] = .failed(result.message ?? result.status.rawValue)
                    }
                }
            }
        }
        pendingProgress = []
        progress.running = applyTargets.map(\.title).filter { running.contains($0) }
        progressFlushes += 1
        if progress != applyProgress { applyProgress = progress }
        if outcomes != applyOutcomes { applyOutcomes = outcomes }
    }

    /// 没在列表里的项（行还没建好）：取 id 的最后一段当名字。
    static func shortName(_ id: String) -> String {
        if let range = id.range(of: "refs/heads/") { return String(id[range.upperBound...]) }
        if let range = id.range(of: "refs/remotes/") { return String(id[range.upperBound...]) }
        return (id as NSString).lastPathComponent
    }

    /// 清理 / 撤销之后只重扫动过的仓库（别的仓库结果不变）；仓库列表因此变了（删掉的工作树移出列表，范围跟着变）
    /// 就整轮重扫，没动过的仓库照样复用刚扫的结果。
    private func rescanAfterChange(_ paths: [String]) {
        let touched = Set(paths.map(RepositoryAccess.normalized))
        for index in sections.indices where touched.contains(RepositoryAccess.normalized(sections[index].target.path)) {
            sections[index].isStale = true
        }
        let current = targets
        if current.map(\.path) != order {
            scan(reusingRecent: true)
            return
        }
        for target in current where touched.contains(RepositoryAccess.normalized(target.path)) {
            rescan(target)
        }
    }

    private func finish(_ results: [CleanupExecutor.Result], total: Int, cancelled: Bool, freed: Int64, repositories: [String]) {
        let deleted = results.filter { $0.status == .deleted }
        let notStarted = results.filter { $0.status == .cancelled }.count
        lastRun = LastRun(
            deleted: deleted.count,
            branches: deleted.filter { $0.kind == "branch" || $0.kind == "remote_branch" }.count,
            directories: deleted.filter { $0.kind == "directory" }.count,
            freedBytes: freed,
            undoableEntries: deleted.filter { $0.kind == "branch" || $0.kind == "remote_branch" }.compactMap(\.logEntry),
            archives: deleted.compactMap(\.archive),
            problems: results.filter { $0.status != .deleted && $0.status != .cancelled }.map {
                LastRun.Problem(name: $0.name, message: $0.message ?? $0.status.rawValue)
            },
            undoDeadline: Date().addingTimeInterval(10),
            cancelled: cancelled || notStarted > 0,
            total: total,
            notStarted: notStarted
        )
        isApplying = false
        applyProgress = nil
        cancellation = nil
        scheduleUndoExpiry()
        rescanAfterChange(repositories)
    }

    /// 10 秒内能撤销（只恢复分支；工作树的改动已经归档，按归档里的说明恢复）。
    var canUndo: Bool {
        guard let lastRun, !lastRun.undone, !lastRun.undoableEntries.isEmpty, !isApplying else { return false }
        return Date() < lastRun.undoDeadline
    }

    private func scheduleUndoExpiry() {
        undoTimer?.cancel()
        undoTimer = Task { [weak self] in
            try? await Task.sleep(for: Self.undoInterval)
            guard !Task.isCancelled, let self, var run = self.lastRun else { return }
            // 让 `canUndo` 重新求值：把截止时间写回一次。
            run.undoDeadline = Date()
            self.lastRun = run
        }
    }

    func undo() {
        guard canUndo, let run = lastRun, let store else { return }
        isApplying = true
        applyOutcomes = [:]
        let client = environment.client
        let entries = Dictionary(store.entries().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        Task {
            var problems: [LastRun.Problem] = []
            for id in run.undoableEntries {
                guard let entry = entries[id] else { continue }
                let outcome = await CleanupExecutor.restore(entry, client: client, store: store, network: network) { [center] title, work in
                    try await center.run(repositoryPath: entry.repository, title: title, work)
                }
                if outcome.status != "restored" { problems.append(LastRun.Problem(name: entry.name, message: outcome.message)) }
            }
            var updated = run
            updated.undone = true
            updated.problems = problems
            lastRun = updated
            isApplying = false
            rescanAfterChange(run.undoableEntries.compactMap { entries[$0]?.repository })
        }
    }

    // MARK: - 文件夹不在了

    /// 文件夹已经不在了的仓库：从仓库列表移除（同侧栏的「从列表移除」，用同一个 `RepositoryLibrary.remove`，磁盘不动），
    /// 分区随即消失，别的仓库的结果不动、不整轮重扫。同一个仓库（公共 git 目录相同）的条目里只移除目录也不在了的；
    /// 剩下的条目会换一个目录当扫描对象，只补扫它。
    func removeMissingRepository(_ section: Section) {
        guard section.isDirectoryMissing, !isApplying else { return }
        let path = section.target.path
        let key = RepositoryAccess.normalized(path)
        let common = library.items.first { RepositoryAccess.normalized($0.path) == key }?.commonDirectory
        let members = library.items.filter { item in
            RepositoryAccess.normalized(item.path) == key || (common != nil && item.commonDirectory == common)
        }
        for item in members where !CleanupScanService.directoryExists(item.path) {
            library.remove(path: item.path)
        }

        // 这个仓库在跑的扫描作废（整轮扫描里还没轮到它的话，结果回来时代次对不上就丢掉）。
        generations[path, default: 0] += 1
        refreshTasks[path]?.cancel()
        refreshTasks[path] = nil
        sizeTasks[path]?.cancel()
        sizeTasks[path] = nil
        scanKeys[path] = nil
        sections.removeAll { $0.target.path == path }
        let prefix = CleanupCenter.Item.key(repository: path, item: "")
        selection = selection.filter { !$0.hasPrefix(prefix) }
        let current = targets
        let added = current.filter { !order.contains($0.path) }
        order = current.map(\.path)
        rebuildIndex()
        updateIsScanning()
        for target in added { rescan(target) }
    }

    func dismissLastRun() {
        undoTimer?.cancel()
        lastRun = nil
        applyOutcomes = [:]
    }
}
