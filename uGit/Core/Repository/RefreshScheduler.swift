import Foundation

/// 刷新范围。工作区 / index 变化只需重读 status；HEAD、refs 变化还要重读分支和历史。
nonisolated struct RefreshScope: OptionSet, Hashable, Sendable {
    let rawValue: Int

    static let status = RefreshScope(rawValue: 1 << 0)
    static let refs = RefreshScope(rawValue: 1 << 1)
    static let all: RefreshScope = [.status, .refs]
}

/// 合并刷新请求的调度器：去抖 + 后来者优先。
///
/// - `schedule(_:)`：在 `debounce` 时间窗内到达的请求合并成一次（范围取并集）。
/// - 触发时如果上一次刷新还没跑完，先取消它（Task 取消会终止其中的 git 进程），再开新的。
///   新刷新的范围包含被取消那次的范围，不会因此丢掉要读的东西。
/// - `now(_:)`：跳过去抖立即刷新（用户点「刷新」、打开仓库）。
@MainActor
final class RefreshScheduler {
    typealias Perform = @MainActor (RefreshScope) async -> Void

    let debounce: Duration
    private let perform: Perform

    private var pendingScope: RefreshScope = []
    private var debounceTask: Task<Void, Never>?
    private var inFlight: (task: Task<Void, Never>, scope: RefreshScope, id: Int)?
    private var nextID = 0

    /// 是否有刷新正在执行（供状态栏显示）。
    private(set) var isRunning = false
    var onRunningChange: ((Bool) -> Void)?

    init(debounce: Duration = .milliseconds(250), perform: @escaping Perform) {
        self.debounce = debounce
        self.perform = perform
    }

    func schedule(_ scope: RefreshScope) {
        pendingScope.formUnion(scope)
        debounceTask?.cancel()
        debounceTask = Task { [weak self, debounce] in
            try? await Task.sleep(for: debounce)
            guard !Task.isCancelled else { return }
            self?.fire()
        }
    }

    func now(_ scope: RefreshScope) {
        pendingScope.formUnion(scope)
        debounceTask?.cancel()
        debounceTask = nil
        fire()
    }

    /// 停止一切（关闭仓库时）。
    func cancelAll() {
        debounceTask?.cancel()
        debounceTask = nil
        inFlight?.task.cancel()
        inFlight = nil
        pendingScope = []
        setRunning(false)
    }

    private func fire() {
        var scope = pendingScope
        pendingScope = []
        guard !scope.isEmpty else { return }
        if let previous = inFlight {
            previous.task.cancel()
            scope.formUnion(previous.scope)
        }
        nextID += 1
        let id = nextID
        let perform = perform
        setRunning(true)
        let task = Task { [weak self] in
            await perform(scope)
            guard let self, self.inFlight?.id == id else { return }
            self.inFlight = nil
            self.setRunning(false)
        }
        inFlight = (task, scope, id)
    }

    private func setRunning(_ running: Bool) {
        guard isRunning != running else { return }
        isRunning = running
        onRunningChange?(running)
    }
}

/// 刷新指示（标题栏转圈）什么时候出现（ux-lessons U22 / J4）：FSEvents 触发的后台刷新超过 `delay`（约
/// 400ms）还没跑完才显示，构建、`npm install` 期间不会一直闪；用户手动 ⌘R 立即显示。
@Observable
final class RefreshIndicator {
    /// 标题栏是否显示转圈。
    private(set) var isVisible = false
    /// 这一轮刷新是用户手动发起的（状态栏只在手动刷新或首次加载完成时更新「已刷新」时间）。
    private(set) var isManualRun = false
    @ObservationIgnored let delay: Duration
    @ObservationIgnored private var delayTask: Task<Void, Never>?
    @ObservationIgnored private var running = false

    init(delay: Duration = .milliseconds(400)) {
        self.delay = delay
    }

    /// 一轮刷新开始。
    func begin(manual: Bool) {
        running = true
        isManualRun = manual
        delayTask?.cancel()
        if manual {
            isVisible = true
            return
        }
        delayTask = Task { [weak self, delay] in
            try? await Task.sleep(for: delay)
            guard !Task.isCancelled, let self, self.running else { return }
            self.isVisible = true
        }
    }

    /// 刷新正在跑时用户又按了 ⌘R：立即显示，并把这一轮算作手动。
    func promoteToManual() {
        guard running else { return }
        isManualRun = true
        delayTask?.cancel()
        isVisible = true
    }

    /// 一轮刷新结束（含被取消、关仓库）。
    func end() {
        running = false
        delayTask?.cancel()
        delayTask = nil
        if isVisible { isVisible = false }
    }
}
