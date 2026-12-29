import Foundation
import Observation
import UControlKit

/// 「agent 要清理，人来点头」（docs/branch-cleanup.md §5 `cleanup-apply`）：命令行把复核过的待清理项推进来，
/// uGit 在一个窗口里弹「清理审阅」面板，用户勾选后点「清理」才执行；点「取消」或 agent 等不及就撤回。
/// 执行本身在 handler（`CleanupExecutor`），这里只管等用户决定，以及把执行登记进窗口状态 / 退出确认。
///
/// 面板分三段（`Phase`）：审阅 → 点「清理」后留在原处显示执行进度（可取消）→ 执行完换成结果汇总（删了几项、
/// 没删成的原因、归档位置、怎么恢复），用户点「完成」才关。执行中不能关（ESC 被忽略），命令行那头的应答不受影响。
@Observable
final class CleanupCenter {
    struct Item: Identifiable, Equatable {
        /// 仓库 + 项目 id（不同仓库的工作树 id 不会撞，分支 id 会）。
        var id: String { Self.key(repository: repositoryPath, item: item.id) }
        var repositoryPath: String
        var repositoryTitle: String
        var item: ControlCleanupItem

        static func key(repository: String, item: String) -> String { "\(repository)\n\(item)" }
    }

    struct Request: Identifiable, Equatable {
        let id: UUID
        let items: [Item]
        let createdAt: Date
        /// 在哪个窗口里弹（`nil` = 还没分到窗口，哪个窗口都显示）。
        var windowID: UUID?
        var phase: Phase = .reviewing
        /// 用户点「清理」时勾选的项（`Item.id`）。存在这里而不是面板的 `@State`：执行中面板可能被别的弹窗
        /// （如退出确认）顶掉再重建，重建后仍要知道哪些行没勾选。
        var approved: Set<String> = []
    }

    enum Phase: Equatable {
        /// 等用户勾选确认（`pending` 只含这一段）。
        case reviewing
        /// 用户点了「清理」，正在执行（进度在 `applyProgress`）。
        case applying
        /// 执行完了：结果汇总，等用户点「完成」。
        case finished(Summary)
    }

    /// 面板里一行执行后的结果（`Item.id` → 结果）。
    enum ItemOutcome: Equatable {
        case deleted
        /// 审阅时没勾选。
        case skipped
        /// 取消后没开始。
        case notStarted
        /// 没删成（复核时变了、被拒绝、失败……）：原因。
        case notDeleted(String)
    }

    /// 执行结果汇总（面板「已完成」一段）：与命令行收到的 `results` 同一份数据，只算面板里列出的项。
    struct Summary: Equatable {
        var total = 0
        var deleted = 0
        /// 本地与远端分支。
        var branches = 0
        var worktrees = 0
        var directories = 0
        /// 没删成的项按状态计数（`stale` / `refused` / `failed` / `missing` / `unsupported`），不含 `skipped` / `cancelled`。
        var notDeleted: [String: Int] = [:]
        var skipped = 0
        var notStarted = 0
        /// 工作树改动的归档目录、孤儿分支的 bundle、目录在废纸篓里的位置。
        var archives: [String] = []
        /// 删掉的分支的清理记录 id（`cleanup undo <id>`）。
        var logEntries: [String] = []
        var outcomes: [String: ItemOutcome] = [:]

        var cancelled: Bool { notStarted > 0 }
        var problemCount: Int { notDeleted.values.reduce(0, +) }

        /// 从 `cleanup-apply` 的逐项结果算：`repository` + `id` 对上 `Item.id`。
        init(results: [ControlCleanupResult] = []) {
            total = results.count
            for result in results {
                let key = Item.key(repository: result.repository, item: result.id)
                switch result.status {
                case "deleted":
                    deleted += 1
                    switch result.kind {
                    case "branch", "remote_branch": branches += 1
                    case "directory": directories += 1
                    default: worktrees += 1
                    }
                    if let archive = result.archive { archives.append(archive) }
                    if result.kind == "branch" || result.kind == "remote_branch", let entry = result.logEntry { logEntries.append(entry) }
                    outcomes[key] = .deleted
                case "skipped":
                    skipped += 1
                    outcomes[key] = .skipped
                case "cancelled":
                    notStarted += 1
                    outcomes[key] = .notStarted
                default:
                    notDeleted[result.status, default: 0] += 1
                    outcomes[key] = .notDeleted(result.message ?? result.status)
                }
            }
        }
    }

    enum Outcome: Equatable, Sendable {
        /// 用户确认，带上勾选的项（`Item.id`）。
        case approved(Set<String>)
        case rejected
        case withdrawn
    }

    /// 面板上的清理审阅（审阅中、执行中、已完成待关闭），先来的在前。
    private(set) var sessions: [Request] = []
    /// 等用户决定的清理审阅，先来的在前。
    var pending: [Request] { sessions.filter { $0.phase == .reviewing } }
    /// 执行中的进度（按 `Request.id`；与 `sessions` 分开存，进度更新只让面板重绘、不惊动窗口的弹窗判断）。
    private(set) var applyProgress: [UUID: CleanupModel.ApplyProgress] = [:]
    /// 执行中已经有结果的行。
    private(set) var applyOutcomes: [UUID: [String: ItemOutcome]] = [:]

    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Outcome, Never>] = [:]
    @ObservationIgnored private var keepAliveTasks: [UUID: Task<Void, Never>] = [:]
    /// 有新审阅：露出一个窗口并 `assign` 过去（App 接 `WindowRegistry`）。
    @ObservationIgnored var onRequest: ((Request) -> Void)?
    /// 窗口里打开着的这个仓库的模型：执行走它的 `performExternal`（状态栏、与界面操作互斥、⌘Q 计入）。
    @ObservationIgnored var repositoryModel: ((String) -> RepositoryModel?)?
    /// 没有窗口打开该仓库时，执行登记成 `QuitGuard` 的后台操作。确认退出时先让在跑的清理停在下一个安全点
    /// （正在推送的那一批、正在删的那个工作树做完），等它收尾再退出。
    @ObservationIgnored weak var quitGuard: QuitGuard? {
        didSet {
            quitGuard?.addDrainable(QuitGuard.Drainable(
                stop: { [weak self] in self?.cancelAll() },
                isDraining: { [weak self] in self?.isApplying ?? false }
            ))
            // 审阅面板还没结束（等用户点、或正在执行）：自动更新先别重启，否则命令行那头只收到空响应。
            quitGuard?.addUpdateHold { [weak self] in self?.holdsRelaunch ?? false }
        }
    }

    /// 有审阅在等用户决定或正在执行（只剩结果待关闭的不算）。
    var holdsRelaunch: Bool {
        sessions.contains { session in
            if case .finished = session.phase { return false }
            return true
        }
    }
    /// 正在执行的清理（窗口与命令行）的取消标记。
    @ObservationIgnored private var cancellations: [UUID: CleanupExecutor.Cancellation] = [:]
    /// 面板里执行中的审阅 → 它的取消标记（面板上的「取消」）。
    @ObservationIgnored private var requestCancellations: [UUID: CleanupExecutor.Cancellation] = [:]
    /// 执行中已经计过的行（同一项的结果只计一次）。
    @ObservationIgnored private var finishedKeys: [UUID: Set<String>] = [:]

    /// 有清理正在执行。
    var isApplying: Bool { !cancellations.isEmpty }

    /// 登记一次执行（结束时 `unregister`），⌘Q 时经 `cancelAll` 停下。
    func register(_ cancellation: CleanupExecutor.Cancellation) -> UUID {
        let id = UUID()
        cancellations[id] = cancellation
        return id
    }

    func unregister(_ id: UUID) {
        cancellations[id] = nil
    }

    /// 让所有在跑的清理停在下一个安全点。
    func cancelAll() {
        for cancellation in cancellations.values { cancellation.cancel() }
    }

    func request(forWindow windowID: UUID) -> Request? {
        sessions.first { $0.windowID == windowID || $0.windowID == nil }
    }

    func request(id: UUID) -> Request? { sessions.first { $0.id == id } }

    func assign(_ id: UUID, to windowID: UUID) {
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].windowID = windowID
    }

    /// 挂一个审阅并等结果。`timeout` 到了、或调用方的任务被取消（客户端断开）都按「撤回」收场；
    /// 等待期间定时 `ControlActivity.touch()`，长连接不会被判成卡死。
    func submit(_ request: Request, timeout: Duration) async -> Outcome {
        let id = request.id
        return await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: .withdrawn)
                    return
                }
                waiters[id] = continuation
                // 上一次的结果还没关：新的审阅顶替它（结果命令行那头也有）。
                sessions.removeAll { if case .finished = $0.phase { true } else { false } }
                sessions.append(request)
                onRequest?(request)
                keepAliveTasks[id] = Task { [weak self] in
                    let clock = ContinuousClock()
                    let deadline = clock.now.advanced(by: timeout)
                    while clock.now < deadline {
                        ControlActivity.touch()
                        try? await Task.sleep(for: .seconds(2))
                        if Task.isCancelled || self?.waiters[id] == nil { return }
                    }
                    self?.finish(id, with: .withdrawn)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, with: .withdrawn) }
        }
    }

    /// 用户点了「清理」：面板留着，换成执行进度（命令行那头随后 `beginApplying` / `record` / `complete`）。
    func approve(_ id: UUID, selected: Set<String>) {
        guard !selected.isEmpty else { return finish(id, with: .rejected) }
        guard waiters[id] != nil, let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].phase = .applying
        sessions[index].approved = selected
        applyProgress[id] = CleanupModel.ApplyProgress(total: selected.count)
        applyOutcomes[id] = [:]
        finish(id, with: .approved(selected))
    }

    func reject(_ id: UUID) {
        finish(id, with: .rejected)
    }

    /// 结束等待：审阅中的面板随之关掉（批准的面板已经换成执行进度，留着）。
    private func finish(_ id: UUID, with outcome: Outcome) {
        keepAliveTasks.removeValue(forKey: id)?.cancel()
        sessions.removeAll { $0.id == id && $0.phase == .reviewing }
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: outcome)
    }

    // MARK: - 面板里的执行进度与结果

    /// 执行开始：实际要执行的项数（复核后能清的）与取消标记（面板上的「取消」）。
    func beginApplying(_ id: UUID, total: Int, cancellation: CleanupExecutor.Cancellation) {
        guard sessions.contains(where: { $0.id == id && $0.phase == .applying }) else { return }
        requestCancellations[id] = cancellation
        applyProgress[id]?.total = total
    }

    /// 执行事件（`CleanupExecutor.applyAll` 的 `progress`）：`repository` 是这一项所在的仓库。
    func record(_ id: UUID, repository: CleanupScanService.Target, event: CleanupExecutor.Event) {
        guard var progress = applyProgress[id] else { return }
        switch event {
        case .verifying:
            if !progress.running.contains(repository.title) { progress.running.append(repository.title) }
            progress.step = .verifying(repository: repository.title)
        case .started(let ids, let step):
            let name = ids.count == 1 ? displayName(id, repository: repository.path, item: ids[0]) : nil
            progress.step = .deleting(step, count: ids.count, name: name, repository: repository.title)
        case .pruning:
            progress.step = .pruning(repository: repository.title)
        case .finished(let result):
            let key = Item.key(repository: repository.path, item: result.id)
            guard finishedKeys[id, default: []].insert(key).inserted else { return }
            progress.completed += 1
            switch result.status {
            case .deleted:
                progress.deleted += 1
                applyOutcomes[id]?[key] = .deleted
            case .cancelled:
                applyOutcomes[id]?[key] = .notStarted
            default:
                progress.failed += 1
                applyOutcomes[id]?[key] = .notDeleted(result.message ?? result.status.rawValue)
            }
        }
        if progress != applyProgress[id] { applyProgress[id] = progress }
    }

    /// 一个仓库做完了。
    func repositoryDone(_ id: UUID, repository: CleanupScanService.Target) {
        applyProgress[id]?.running.removeAll { $0 == repository.title }
    }

    /// 面板上的「取消」：做完正在进行的这一步就停。
    func cancelApplying(_ id: UUID) {
        guard let cancellation = requestCancellations[id], applyProgress[id]?.isCancelling == false else { return }
        cancellation.cancel()
        applyProgress[id]?.isCancelling = true
    }

    /// 执行结束：面板换成结果汇总（`results` 是面板里列出的项的结果，与命令行收到的一致）。
    func complete(_ id: UUID, results: [ControlCleanupResult]) {
        requestCancellations[id] = nil
        finishedKeys[id] = nil
        applyProgress[id] = nil
        applyOutcomes[id] = nil
        guard let index = sessions.firstIndex(where: { $0.id == id }) else { return }
        sessions[index].phase = .finished(Summary(results: results))
    }

    /// 结果看完了，关掉面板。执行中不关。
    func dismiss(_ id: UUID) {
        sessions.removeAll { session in
            guard session.id == id, case .finished = session.phase else { return false }
            return true
        }
    }

    private func displayName(_ id: UUID, repository: String, item: String) -> String {
        let key = Item.key(repository: repository, item: item)
        if let entry = sessions.first(where: { $0.id == id })?.items.first(where: { $0.id == key }) {
            return RepositoryListItem.abbreviatingHome(entry.item.name)
        }
        return CleanupModel.shortName(item)
    }

    /// 在仓库上执行一段写操作：窗口里开着这个仓库就走它的 `performExternal`，否则登记后台操作。
    func run<T: Sendable>(repositoryPath: String, title: String, _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        if let model = repositoryModel?(repositoryPath) {
            return try await model.performExternal(title) { try await work() }
        }
        let token = quitGuard?.beginBackground(title)
        defer { if let token { quitGuard?.endBackground(token) } }
        return try await work()
    }
}
