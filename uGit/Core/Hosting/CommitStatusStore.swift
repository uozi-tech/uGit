import Foundation
import HostingKit
import Observation
import os

/// 提交的 CI 状态缓存 + 节流加载（History 行内图标、PR 列表用）。
///
/// - **只查可见行**：列表把当前可见的 sha 交给 `request(_:)`，它替换掉排队中的旧请求（后来者优先），
///   滚走的行不会再发请求；
/// - **预取**：列表顺带给出可见区附近的行（`prefetch`），排在可见行后面查，往下翻时已经有结果；
/// - **成批查、成批显示**：排队的 sha 每 `batchSize` 个打成一批交给 `Fetch`（GitHub 一次 GraphQL，
///   Gitea 在 HostingKit 里逐个并发），一批整体回来才 +1 `version` 让列表重画；可见行单独成批（不和预取的混），
///   先回来先画。同时最多 `maxConcurrent` 批；槽位占满时，已经滚走（不在新请求里）的批次直接取消，让出槽位；
/// - **结论与明细分开**：列表批量查询（GitHub）只拿总结论（`checksIncluded == false`）；CI 面板打开时
///   `loadDetails` 单独查这一个提交的每项检查（`Details`），面板的「刷新」也走它；
/// - **缓存**：按结论分档的有效期（`CommitStatusCachePolicy`），过期才重查；
/// - **限流**：遇到 `rateLimited` 暂停到恢复时间（未知则 60 秒），不丢排队；遇到 401 停止，等账号变化后重置。
@Observable
final class CommitStatusStore {
    /// 查一批 sha，整批一起返回；结果里缺的 sha 当作查询失败。
    typealias Fetch = @Sendable (_ shas: [String]) async -> [String: CommitStatusResult]
    /// 查一个提交的完整明细（CI 面板用）。
    typealias Details = @Sendable (_ sha: String) async throws -> CommitStatusSummary?

    struct Entry: Equatable {
        var summary: CommitStatusSummary?
        /// 上次查到的时间（详情面板显示「x 分钟前」）。
        var fetchedAt: Date
        var failed: Bool
        /// 用户点了「刷新」：不管有效期，下次请求一定重查（不改 `fetchedAt`，面板时间照旧）。
        var isStale = false
    }

    private static let logger = Logger(subsystem: "com.uozi.uGit", category: "hosting")

    /// 一批结果到达后 +1，列表据此只重画可见行。
    private(set) var version = 0
    /// token 失效（401）后不再查询；`reset` 时清除。
    private(set) var isUnauthorized = false

    @ObservationIgnored private(set) var entries: [String: Entry] = [:]
    /// 某个提交的结论变了（旧 → 新；第一次查到时旧为 nil）。PR 的 CI 通知用（M6）。
    @ObservationIgnored var onStateChange: ((_ sha: String, _ old: CommitCheckState?, _ new: CommitCheckState) -> Void)?
    @ObservationIgnored private var fetch: Fetch?
    @ObservationIgnored private var details: Details?
    /// 正在查明细的提交。
    @ObservationIgnored private var detailsInFlight: Set<String> = []
    @ObservationIgnored private var queue: [String] = []
    @ObservationIgnored private var inFlight: Set<String> = []
    /// 进行中的批次；被取消的从这里移走，回来的结果丢弃。
    @ObservationIgnored private var batches: [Int: (shas: [String], task: Task<Void, Never>)] = [:]
    @ObservationIgnored private var nextBatchID = 0
    /// 当前可见行（不和预取的行混在一批）。
    @ObservationIgnored private var priority: Set<String> = []
    @ObservationIgnored private var pausedUntil: Date?
    @ObservationIgnored private var resumeTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored let batchSize: Int
    @ObservationIgnored let maxConcurrent: Int
    @ObservationIgnored private let now: () -> Date

    init(batchSize: Int = 25, maxConcurrent: Int = 4, now: @escaping () -> Date = { Date() }) {
        self.batchSize = max(batchSize, 1)
        self.maxConcurrent = max(maxConcurrent, 1)
        self.now = now
    }

    /// 换了仓库 / 账号：清缓存、停掉排队，换上新的查询函数（nil 表示没有可用账号，不查）。
    /// `details` 为 nil 时面板的明细也走批量查询（测试、只有一种接口的平台）。
    func reset(fetch: Fetch?, details: Details? = nil) {
        generation += 1
        self.fetch = fetch
        self.details = details
        detailsInFlight.removeAll()
        entries.removeAll()
        queue.removeAll()
        inFlight.removeAll()
        for batch in batches.values { batch.task.cancel() }
        batches.removeAll()
        priority.removeAll()
        pausedUntil = nil
        resumeTask?.cancel()
        resumeTask = nil
        isUnauthorized = false
        version += 1
    }

    var isEnabled: Bool { fetch != nil && !isUnauthorized }

    func entry(for sha: String) -> Entry? { entries[sha] }
    func summary(for sha: String) -> CommitStatusSummary? { entries[sha]?.summary }
    func state(for sha: String) -> CommitCheckState? { entries[sha]?.summary?.state }

    /// 这个提交在排队或请求中（刷新按钮转圈）。读 `version`：开始刷新、结果回来都会 +1。
    func isLoading(_ sha: String) -> Bool {
        _ = version
        return inFlight.contains(sha) || queue.contains(sha) || detailsInFlight.contains(sha)
    }

    /// CI 面板要列每项检查：还没有明细（只有总结论或还没查）、或明细过期时单独查这个提交。
    func loadDetails(_ sha: String, force: Bool = false) {
        guard isEnabled, let details else { return prioritize(sha) }
        guard !sha.isEmpty, !detailsInFlight.contains(sha) else { return }
        if !force, let entry = entries[sha], entry.summary?.checksIncluded != false,
           CommitStatusCachePolicy.isFresh(entry, now: now()) { return }
        detailsInFlight.insert(sha)
        version += 1
        let generation = generation
        Task { [weak self] in
            let result: CommitStatusResult
            do { result = .success(try await details(sha)) } catch { result = .failure(error) }
            self?.finishDetails(sha, result: result, generation: generation)
        }
    }

    private func finishDetails(_ sha: String, result: CommitStatusResult, generation: Int) {
        guard generation == self.generation else { return }
        detailsInFlight.remove(sha)
        switch result {
        case .success(let summary):
            store(summary, for: sha)
        case .failure(HostingError.unauthorized):
            isUnauthorized = true
            queue.removeAll()
        case .failure(is CancellationError), .failure(HostingError.rateLimited):
            break
        case .failure:
            // 有结论就保留（面板照样显示结论），没有才记失败。
            if entries[sha]?.summary == nil {
                entries[sha] = Entry(summary: nil, fetchedAt: now(), failed: true)
            }
        }
        version += 1
    }

    /// 记下一个查询结果。只有总结论、而旧条目有同结论的明细时保留明细（进行中的提交每 20 秒重查结论，
    /// 开着的面板不用每次都退回「正在读取明细」）。
    private func store(_ summary: CommitStatusSummary?, for sha: String) {
        let old = entries[sha]?.summary
        var kept = summary
        if let summary, !summary.checksIncluded, let old, old.checksIncluded, old.state == summary.state {
            kept = old
        }
        entries[sha] = Entry(summary: kept, fetchedAt: now(), failed: false)
        if let new = summary?.state, new != old?.state { onStateChange?(sha, old?.state, new) }
    }

    /// 当前可见的提交（`prefetch`：附近的行，排在后面）。没缓存或缓存过期的排进队列（按传入顺序），替换掉旧队列。
    func request(_ shas: [String], prefetch: [String] = []) {
        guard isEnabled else { return }
        let date = now()
        var seen: Set<String> = []
        queue = (shas + prefetch).filter { sha in
            guard !sha.isEmpty, seen.insert(sha).inserted, !inFlight.contains(sha) else { return false }
            guard let entry = entries[sha] else { return true }
            return !CommitStatusCachePolicy.isFresh(entry, now: date)
        }
        priority = Set(shas)
        cancelStaleBatches(keeping: seen)
        pump()
    }

    /// 槽位占满、又有新的要查时，取消和这次请求毫无交集的批次（行已经滚走了）。
    private func cancelStaleBatches(keeping wanted: Set<String>) {
        guard batches.count >= maxConcurrent, !queue.isEmpty else { return }
        for (id, batch) in batches where wanted.isDisjoint(with: batch.shas) {
            batch.task.cancel()
            batches[id] = nil
            inFlight.subtract(batch.shas)
        }
    }

    /// 插到队首而不清掉排队中的可见行（提交详情里当前选中的提交）。
    func prioritize(_ sha: String) {
        guard isEnabled, !sha.isEmpty, !inFlight.contains(sha) else { return }
        if let entry = entries[sha], CommitStatusCachePolicy.isFresh(entry, now: now()) { return }
        queue.removeAll { $0 == sha }
        queue.insert(sha, at: 0)
        pump()
    }

    /// 强制重查（详情面板的「刷新」）：有明细接口时连明细一起查。
    func refresh(_ sha: String) {
        // 保留结论（`onStateChange` 要知道旧值），只让缓存过期。
        entries[sha]?.isStale = true
        version += 1
        if details != nil { loadDetails(sha, force: true) } else { prioritize(sha) }
    }

    /// 测试用：等到队列与进行中的请求都清空。
    func waitUntilIdle() async {
        while !queue.isEmpty || !inFlight.isEmpty || !detailsInFlight.isEmpty {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - 调度

    private func pump() {
        guard let fetch, !isUnauthorized else { return }
        if let pausedUntil, pausedUntil > now() { return }
        pausedUntil = nil
        while batches.count < maxConcurrent, let first = queue.first {
            // 可见行单独成批：和预取的混在一起会等更多提交一起回来。
            let isVisible = priority.contains(first)
            let batch = Array(queue.prefix { priority.contains($0) == isVisible }.prefix(batchSize))
            queue.removeFirst(batch.count)
            inFlight.formUnion(batch)
            Self.logger.debug("commit status fetch \(batch.count, privacy: .public) commits")
            let generation = generation
            let id = nextBatchID
            nextBatchID += 1
            let task = Task { [weak self] in
                let results = await fetch(batch)
                self?.finish(batch: id, results: results, generation: generation)
            }
            batches[id] = (batch, task)
        }
    }

    private func finish(batch id: Int, results: [String: CommitStatusResult], generation: Int) {
        guard generation == self.generation, let batch = batches.removeValue(forKey: id)?.shas else { return }
        inFlight.subtract(batch)
        var limited: [String] = []
        var limitedUntil: Date?
        for sha in batch {
            switch results[sha] ?? .failure(HostingError.notFound) {
            case .success(let summary):
                store(summary, for: sha)
            case .failure(is CancellationError):
                break
            case .failure(HostingError.rateLimited(let resetAt)):
                limited.append(sha)
                let until = resetAt ?? now().addingTimeInterval(60)
                limitedUntil = max(limitedUntil ?? until, until)
            case .failure(HostingError.unauthorized):
                isUnauthorized = true
            case .failure:
                // 404 / 422（提交还没推到远端）等：记一个短期失败，避免滚动时反复请求。
                entries[sha] = Entry(summary: nil, fetchedAt: now(), failed: true)
            }
        }
        if isUnauthorized {
            queue.removeAll()
        } else if let limitedUntil {
            Self.logger.notice("commit status rate limited until \(limitedUntil, privacy: .public)")
            pausedUntil = limitedUntil
            queue.removeAll { limited.contains($0) }
            queue.insert(contentsOf: limited, at: 0)
            scheduleResume(at: limitedUntil)
        }
        pump()
        version += 1
    }

    private func scheduleResume(at date: Date) {
        resumeTask?.cancel()
        let delay = max(date.timeIntervalSince(now()), 1)
        resumeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled else { return }
            self?.pausedUntil = nil
            self?.pump()
        }
    }
}

/// 缓存有效期：进行中的状态很快会变（20 秒），有结论的少变（15 分钟），
/// 没有任何检查的提交（10 分钟），请求失败的（2 分钟）。
enum CommitStatusCachePolicy {
    static func lifetime(of entry: CommitStatusStore.Entry) -> TimeInterval {
        if entry.failed { return 2 * 60 }
        switch entry.summary?.state {
        case nil: return 10 * 60
        case .pending: return 20
        case .success, .failure: return 15 * 60
        }
    }

    static func isFresh(_ entry: CommitStatusStore.Entry, now: Date) -> Bool {
        !entry.isStale && now.timeIntervalSince(entry.fetchedAt) < lifetime(of: entry)
    }
}
