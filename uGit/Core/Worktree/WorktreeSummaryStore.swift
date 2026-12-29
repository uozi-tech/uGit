import Foundation
import Observation
import GitKit

/// 一个工作树的状态汇总：列表行的未提交文件数与 `↑a ↓b`，详情「概览」的领先落后与最后一次提交。
///
/// 每项单独可能读不到（目录不在、裸仓库、命令失败、没有基准分支），读不到的是 `nil`，界面不显示——
/// 不拿 0 冒充「已同步」「没有改动」。
struct WorktreeSummary: Equatable {
    /// 读这份汇总时的 HEAD（sha）与基准（引用名）：两者都没变时，基准领先落后与最后一次提交不必重读。
    var head: String?
    var base: String?
    /// 相对基准：`ahead` = 只在工作树 HEAD 上的提交数（独有），`behind` = 只在基准上的。
    var baseAheadBehind: GitBranchStatus.AheadBehind?
    /// 未提交改动的文件数（含未跟踪文件，一个路径算一个）。
    var changeCount: Int?
    var upstream: String?
    /// 相对上游的领先落后；配置了上游但上游已删除时为 `nil`（`upstreamGone`）。
    var upstreamAheadBehind: GitBranchStatus.AheadBehind?
    var lastCommitSubject: String?
    var lastCommitDate: Date?

    var upstreamGone: Bool { upstream != nil && upstreamAheadBehind == nil }
    /// 工作区有没有未提交的改动；读不到为 `nil`。
    var hasChanges: Bool? { changeCount.map { $0 > 0 } }
}

/// 全部工作树的状态汇总，按工作树路径存。
///
/// - 限流：同时最多 `maxConcurrent`（2）个工作树在读，每个工作树最多 3 条 git：工作树目录里的轻量 status
///   （`statusSummary`：改动 + 上游领先落后）、主仓库里 `rev-list --left-right --count <HEAD>...<基准>`、
///   主仓库里 `log -1 <HEAD>`。后两条只在 HEAD 或基准变了时重读；
/// - 一次 `refresh` 顶掉上一次：还没读到的不再读；已读到的旧汇总留着直到新的到来（不闪）；
/// - 列表里没了的工作树，汇总一起丢掉。
@Observable
final class WorktreeSummaryStore {
    nonisolated static let maxConcurrent = 2
    nonisolated static let statusTimeout: Duration = .seconds(15)

    private(set) var summaries: [String: WorktreeSummary] = [:]
    /// 正在读（或排队）的工作树。
    private(set) var pending: Set<String> = []

    @ObservationIgnored private var token = 0
    @ObservationIgnored private var workers: [Task<Void, Never>] = []

    func summary(for path: String) -> WorktreeSummary? { summaries[path] }

    /// 重读这些工作树（主仓库 `root` 里读提交，各自目录里读 status）。
    func refresh(_ worktrees: [GitWorktree], base: String?, root: URL, client: GitClient) {
        cancel()
        token += 1
        let token = token
        let paths = Set(worktrees.map(\.path))
        summaries = summaries.filter { paths.contains($0.key) }
        let queue = WorkQueue(worktrees)
        pending = paths
        let previous = summaries
        for _ in 0..<min(Self.maxConcurrent, worktrees.count) {
            workers.append(Task { [weak self] in
                while let worktree = queue.next() {
                    let summary = await Self.probe(worktree, base: base, previous: previous[worktree.path], root: root, client: client)
                    guard let self, self.token == token, !Task.isCancelled else { return }
                    if self.summaries[worktree.path] != summary { self.summaries[worktree.path] = summary }
                    self.pending.remove(worktree.path)
                }
            })
        }
    }

    /// 等这一轮读完（测试用）。
    func waitUntilIdle() async {
        for worker in workers { await worker.value }
    }

    func reset() {
        cancel()
        token += 1
        summaries = [:]
        pending = []
    }

    private func cancel() {
        for worker in workers { worker.cancel() }
        workers = []
    }

    /// 几个读取任务共用的队列（都在主线程上取，不必加锁）。
    private final class WorkQueue {
        private var items: [GitWorktree]
        init(_ items: [GitWorktree]) { self.items = items }
        func next() -> GitWorktree? { items.isEmpty ? nil : items.removeFirst() }
    }

    @concurrent
    private static func probe(_ worktree: GitWorktree, base: String?, previous: WorktreeSummary?,
                              root: URL, client: GitClient) async -> WorktreeSummary {
        var summary = WorktreeSummary(head: worktree.head, base: base)
        if WorktreeChangesModel.canRead(worktree),
           let status = try? await client.statusSummary(in: worktree.url, timeout: statusTimeout) {
            summary.changeCount = status.entries.count
            summary.upstream = status.branch.upstream
            summary.upstreamAheadBehind = status.branch.aheadBehind
        }
        guard let head = worktree.head else { return summary }
        if let previous, previous.head == head, previous.base == base {
            summary.baseAheadBehind = previous.baseAheadBehind
            summary.lastCommitSubject = previous.lastCommitSubject
            summary.lastCommitDate = previous.lastCommitDate
            return summary
        }
        if let base {
            summary.baseAheadBehind = try? await client.aheadBehind(ours: head, theirs: base, in: root)
        }
        if let commit = try? await client.log(in: root, range: head, limit: 1).first {
            summary.lastCommitSubject = commit.subject
            summary.lastCommitDate = commit.committer.date
        }
        return summary
    }
}
