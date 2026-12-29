import AppKit
import Foundation
import Observation
import OSLog
import GitKit

/// 仓库列表上一个仓库的指示器：有没有未提交的改动、当前分支相对上游领先 / 落后几个提交（同 GitHub Desktop
/// 仓库列表的 `change-indicator` 与 `ahead-behind`）。
nonisolated struct RepositoryIndicator: Equatable, Sendable {
    var hasChanges: Bool
    var ahead: Int
    var behind: Int

    init(hasChanges: Bool, ahead: Int = 0, behind: Int = 0) {
        self.hasChanges = hasChanges
        self.ahead = ahead
        self.behind = behind
    }

    /// 由 status 推出：「有改动」同 `GitStatus.hasLocalChanges`（含未跟踪、冲突）；没有上游时领先 / 落后都记 0。
    init(status: GitStatus) {
        hasChanges = status.hasLocalChanges
        ahead = status.branch.aheadBehind?.ahead ?? 0
        behind = status.branch.aheadBehind?.behind ?? 0
    }

    static let clean = RepositoryIndicator(hasChanges: false)

    /// 行上的说明（悬停提示与无障碍标签）；什么都不用提示时为 nil。
    var summary: String? {
        var parts: [String] = []
        if hasChanges { parts.append(String(localized: "有未提交的改动")) }
        if ahead > 0 && behind > 0 {
            parts.append(String(localized: "领先上游 \(ahead) 个提交，落后 \(behind) 个提交"))
        } else if ahead > 0 {
            parts.append(String(localized: "领先上游 \(ahead) 个提交"))
        } else if behind > 0 {
            parts.append(String(localized: "落后上游 \(behind) 个提交"))
        }
        return parts.isEmpty ? nil : parts.joined(separator: "，")
    }
}

/// 一个仓库的指示器状态。每个路径一份：列表行只观察自己那一份，后台逐个刷新时不连带重绘整张列表。
@Observable
final class RepositoryIndicatorEntry {
    nonisolated enum State: Equatable, Sendable {
        /// 还没查过。
        case unknown
        case ready(RepositoryIndicator)
        /// 目录不在（外接盘没插、已删除）。
        case missing
        /// git 读失败（不再是仓库、超时等）。
        case failed
    }

    fileprivate(set) var state: State = .unknown

    /// 最近一次拿到结果的时间（后台读或打开着的仓库推来的）。
    @ObservationIgnored fileprivate(set) var refreshedAt: Date?

    var indicator: RepositoryIndicator? {
        if case .ready(let indicator) = state { return indicator }
        return nil
    }

    fileprivate func apply(_ newState: State, at date: Date) {
        if state != newState { state = newState }
        refreshedAt = date
    }
}

/// 仓库列表（标题栏下拉、欢迎页、⌘K）的改动 / 领先落后指示器，全 App 一份（挂在 `RepositoryLibrary` 上）。
///
/// 照 GitHub Desktop 的 `RepositoryIndicatorUpdater`：
/// - **后台轮询**：git 环境就绪后马上查一轮，之后 App 在前台时每 `sweepInterval`（5 分钟）把过期的仓库排一遍队
///   （`startPeriodicRefresh`）；回到前台时也补查过期的；退到后台就不再取新任务。
/// - **按需**：下拉 / 欢迎页 / ⌘K 出现时 `refreshStale()`，只排超过 2 分钟没刷新的。
/// - **限流**：同时最多 `maxConcurrent`（2）个 git 进程，每个之间歇 `pacing`；跑的是 `GitClient.statusSummary`
///   （读命令、不抢锁、未跟踪目录不展开、不做重命名检测），超时 20 秒。
/// - **目录不在**（外接盘没插）只看一眼 `fileExists`，不起 git；失败与缺失的仓库按 `retryUnavailableAfter`（15 分钟）
///   才再查，不会每次打开下拉都去碰断开的卷。
/// - **打开着的仓库**不另跑 git：`attachLive` 后 `RepositoryModel` 每次刷新完把自己的 status 推过来。
@Observable
final class RepositoryIndicatorStore {
    struct Configuration {
        var maxConcurrent = 2
        /// 后台全量刷新的间隔（Desktop 是 15 分钟；这里短一些，打开下拉时状态多半已经是新的）。
        var sweepInterval: TimeInterval = 5 * 60
        /// 按需刷新时多旧算过期。
        var staleAfter: TimeInterval = 2 * 60
        /// 目录不在 / 读失败的仓库，多久后才再查。
        var retryUnavailableAfter: TimeInterval = 15 * 60
        /// 同一个工作者两次 git 之间的间歇。
        var pacing: Duration = .milliseconds(100)
        /// 后台轮询多久看一次是否到期。
        var tick: Duration = .seconds(30)
        /// 单个仓库 status 的超时。
        var timeout: Duration = .seconds(20)
    }

    /// 查一个仓库的结果（`.ready` / `.missing` / `.failed`，直接记进条目）。
    typealias ProbeResult = RepositoryIndicatorEntry.State

    /// 查一个仓库（默认跑 git；测试换成可控的假实现）。
    typealias Probe = (String) async -> ProbeResult

    let configuration: Configuration
    /// 库里的仓库路径，排队按这个顺序（最近打开的在前）。由 `RepositoryLibrary` 接上。
    @ObservationIgnored var paths: () -> [String] = { [] }

    @ObservationIgnored private var entries: [String: RepositoryIndicatorEntry] = [:]
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var queued: Set<String> = []
    @ObservationIgnored private var inFlight: Set<String> = []
    @ObservationIgnored private var liveModels: [String: [WeakRepository]] = [:]
    @ObservationIgnored private(set) var isAppActive = true
    @ObservationIgnored private var lastSweepAt: Date?
    @ObservationIgnored private var sweepTask: Task<Void, Never>?
    @ObservationIgnored private var observers: [NSObjectProtocol] = []
    @ObservationIgnored private var idleWaiters: [CheckedContinuation<Void, Never>] = []
    @ObservationIgnored private let probe: Probe
    @ObservationIgnored private let now: () -> Date

    /// 已经跑完的查询次数（测试与日志用）。
    @ObservationIgnored private(set) var probeCount = 0
    /// 同时在跑的查询数的峰值（测试用）。
    @ObservationIgnored private(set) var peakConcurrency = 0

    nonisolated private static let log = Logger(subsystem: "com.uozi.uGit", category: "indicators")

    private struct WeakRepository {
        weak var model: RepositoryModel?
    }

    init(configuration: Configuration = Configuration(), now: @escaping () -> Date = Date.init, probe: @escaping Probe) {
        self.configuration = configuration
        self.now = now
        self.probe = probe
    }

    /// 跑真实 git 的版本（git 路径每次查询时从 `environment` 取，设置里改了路径也跟着变）。
    convenience init(environment: GitEnvironment, configuration: Configuration = Configuration()) {
        let timeout = configuration.timeout
        self.init(configuration: configuration) { [weak environment] path in
            guard let client = environment?.client else { return .failed }
            return await Self.gitProbe(path: path, client: client, timeout: timeout)
        }
    }

    /// 某个仓库的指示器（行视图在 `body` 里取，只观察这一份）。
    func entry(for path: String) -> RepositoryIndicatorEntry {
        if let entry = entries[path] { return entry }
        let entry = RepositoryIndicatorEntry()
        entries[path] = entry
        return entry
    }

    // MARK: - 打开着的仓库

    /// 打开着的仓库用自己的 status：每次刷新完推过来，后台不再为它跑 git（`RepositoryModel.stop()` 之后恢复后台刷新）。
    func attachLive(_ model: RepositoryModel) {
        let path = model.root.path
        var list = liveModels[path, default: []].filter { $0.model != nil && $0.model !== model }
        list.append(WeakRepository(model: model))
        liveModels[path] = list
        model.onStatusChange = { [weak self] status in
            self?.updateLive(path: path, status: status)
        }
        if let status = model.status { updateLive(path: path, status: status) }
    }

    private func updateLive(path: String, status: GitStatus) {
        entry(for: path).apply(.ready(RepositoryIndicator(status: status)), at: now())
    }

    func isLive(_ path: String) -> Bool {
        liveModels[path]?.contains { $0.model?.isLive == true } ?? false
    }

    // MARK: - 刷新

    /// 列表出现时：把过期的仓库排进队列（打开着的、刚查过的、目录不在且没到重试时间的都跳过）。
    func refreshStale() {
        enqueue(paths().filter(isStale))
    }

    /// 后台轮询：App 在前台且距上一轮已满 `sweepInterval` 时，把库里过期的仓库排一遍（过期的判定同 `refreshStale`：
    /// 目录不在 / 读失败的仍按 `retryUnavailableAfter` 退避）。
    func sweepIfDue() {
        guard isAppActive else { return }
        let date = now()
        if let lastSweepAt, date.timeIntervalSince(lastSweepAt) < configuration.sweepInterval { return }
        lastSweepAt = date
        let all = paths()
        prune(keeping: Set(all))
        enqueue(all.filter(isStale))
    }

    /// 开始后台轮询（马上查一轮，之后每 `tick` 看一次是否到期），并跟随 App 前后台暂停 / 恢复（Desktop 只在窗口
    /// 有焦点时刷新）。App 在 git 环境就绪后调用一次（太早跑会因找不到 git 把仓库记成读失败）；测试宿主不调。
    /// - Parameter appIsActive: 起始的前后台状态，缺省取 `NSApp.isActive` 并跟随 App 前后台通知；测试显式传入时
    ///   不挂通知（测试宿主随时可能失去前台，队列会被停住）。
    func startPeriodicRefresh(appIsActive: Bool? = nil) {
        guard sweepTask == nil else { return }
        let center = NotificationCenter.default
        if appIsActive == nil { observers = [
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setAppActive(true) }
            },
            center.addObserver(forName: NSApplication.didResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.setAppActive(false) }
            },
        ] }
        isAppActive = appIsActive ?? NSApp?.isActive ?? true
        let tick = configuration.tick
        sweepTask = Task { [weak self] in
            // 马上查一轮，不等第一次打开下拉。睡眠期间不持有 self。
            while !Task.isCancelled, self != nil {
                self?.sweepIfDue()
                try? await Task.sleep(for: tick)
            }
        }
    }

    func stopPeriodicRefresh() {
        sweepTask?.cancel()
        sweepTask = nil
        observers.forEach(NotificationCenter.default.removeObserver)
        observers = []
    }

    /// App 退到后台：在跑的那个跑完，不再取新任务；回到前台接着跑，并在后台补查过期的仓库
    ///（用户多半刚在终端 / 编辑器里改过别的仓库），再看一眼是否该轮询了。
    func setAppActive(_ active: Bool) {
        guard isAppActive != active else { return }
        isAppActive = active
        if active {
            drain()
            refreshStale()
            sweepIfDue()
        }
    }

    /// 队列清空、没有在跑的查询（测试用）。
    var isIdle: Bool { queue.isEmpty && inFlight.isEmpty }

    /// 等到队列清空（测试用；App 退到后台时队列会停住，测试里不会）。
    func waitUntilIdle() async {
        if isIdle { return }
        await withCheckedContinuation { idleWaiters.append($0) }
    }

    // MARK: - 内部

    private func retryInterval(for entry: RepositoryIndicatorEntry) -> TimeInterval {
        switch entry.state {
        case .missing, .failed: configuration.retryUnavailableAfter
        case .unknown, .ready: configuration.staleAfter
        }
    }

    private func isStale(_ path: String) -> Bool {
        guard !isLive(path) else { return false }
        guard let entry = entries[path], let refreshedAt = entry.refreshedAt else { return true }
        return now().timeIntervalSince(refreshedAt) >= retryInterval(for: entry)
    }

    private func enqueue(_ paths: [String]) {
        for path in paths where !queued.contains(path) && !inFlight.contains(path) {
            queue.append(path)
            queued.insert(path)
        }
        drain()
    }

    private func drain() {
        while isAppActive, inFlight.count < configuration.maxConcurrent, !queue.isEmpty {
            let path = queue.removeFirst()
            queued.remove(path)
            if isLive(path) { continue }
            inFlight.insert(path)
            peakConcurrency = max(peakConcurrency, inFlight.count)
            Task { await run(path) }
        }
        if isIdle { resumeIdleWaiters() }
    }

    private func run(_ path: String) async {
        let result = await probe(path)
        probeCount += 1
        // 查询期间仓库被打开了：以它推来的 status 为准。
        if !isLive(path) {
            entry(for: path).apply(result, at: now())
        }
        if configuration.pacing > .zero, !queue.isEmpty {
            try? await Task.sleep(for: configuration.pacing)
        }
        inFlight.remove(path)
        drain()
    }

    private func resumeIdleWaiters() {
        let waiters = idleWaiters
        idleWaiters = []
        waiters.forEach { $0.resume() }
    }

    /// 已从库里移除的仓库不再留指示器。
    private func prune(keeping paths: Set<String>) {
        for path in entries.keys where !paths.contains(path) && !isLive(path) {
            entries[path] = nil
        }
        liveModels = liveModels.filter { !$0.value.allSatisfy { $0.model == nil } }
    }

    @concurrent
    private static func gitProbe(path: String, client: GitClient, timeout: Duration) async -> ProbeResult {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return .missing
        }
        do {
            let status = try await client.statusSummary(in: URL(fileURLWithPath: path, isDirectory: true), timeout: timeout)
            return .ready(RepositoryIndicator(status: status))
        } catch {
            log.info("indicator \((path as NSString).lastPathComponent, privacy: .public) failed: \(String(describing: error), privacy: .public)")
            return .failed
        }
    }
}
