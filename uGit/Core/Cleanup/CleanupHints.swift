import Foundation
import GitKit
import Observation

/// 分支页、工作树页逐项的「已合并」标记（docs/branch-cleanup.md §4）：在后台离线扫一遍本仓库
/// （`CleanupScanService.scan`，不 fetch、不读 PR，含远端分支），按引用名 / 工作树路径存结论。
///
/// - 只在两页之一出现过后才扫（`RepositoryModel.ensureCleanupHints`），refs 变了重扫；
///   重新出现时结论超过 `freshness` 才重扫（工作树里的改动不触发 refs 变化）；
/// - 一次扫描顶掉上一次；扫完之前旧结论留着（不闪），失败时清空（不给过期的标记）；
/// - 本窗口的工作树按「正在用」保留，所以它和检出在它里面的分支不打标记。
@Observable
final class CleanupHints {
    /// 一项的结论。
    struct Hint: Equatable, Sendable {
        var verdict: GitCleanupVerdict
        var reasons: [GitCleanupReason]

        /// 提交已经在基准里（祖先、补丁等价、内容已在、PR 已合并）。
        var isLanded: Bool { reasons.contains(where: Self.landedReasons.contains) }

        /// 要不要在行上标「已合并」：能清（`safe`），或提交已合并但还有别的要确认（`review`，比如工作树里有改动）。
        /// 保留项不标（默认分支、当前分支、有 open PR 的……标了反而误导）。
        var showsMergedBadge: Bool { verdict == .safe || (verdict == .review && isLanded) }

        static let landedReasons: Set<GitCleanupReason> = [.mergedAncestor, .patchEquivalent, .contentInBase, .pullRequestMerged]
    }

    /// 结论超过这么久，页面重新出现时重扫。
    static let freshness: Duration = .seconds(60)

    /// 按完整引用名（`refs/heads/x` / `refs/remotes/origin/x`）。
    private(set) var branches: [String: Hint] = [:]
    /// 按 `GitClient.canonicalPath` 后的工作树路径。
    private(set) var worktrees: [String: Hint] = [:]
    /// 对比的基准（`origin/main`），标记的提示里用。
    private(set) var base: String?
    /// 可以直接清理（`safe`）的项数（入口按钮的提示里用）。
    private(set) var safeCount = 0
    private(set) var isScanning = false

    @ObservationIgnored private var task: Task<Void, Never>?
    /// refs 变了重扫时，tip 没动的分支复用上一轮的落地结论。
    @ObservationIgnored private let cache = GitCleanupScanCache()
    @ObservationIgnored private var signature: String?
    @ObservationIgnored private var scannedAt: ContinuousClock.Instant?

    func branch(_ refName: String) -> Hint? { branches[refName] }
    func worktree(_ path: String) -> Hint? { worktrees[GitClient.canonicalPath(path)] }

    /// `canonicalPath` 是 `GitClient.canonicalPath` 的结果（列表每画一行都要查，路径先解析好，不每次读文件系统）。
    func worktree(canonicalPath: String) -> Hint? { worktrees[canonicalPath] }

    /// 扫描。`signature` 没变时：`maxAge` 为 `nil`（refs 刷新）不重扫；否则结论比 `maxAge` 新就不重扫（页面重新出现）。
    func refresh(root: URL, signature: String, client: GitClient, maxAge: Duration? = nil) {
        if signature == self.signature {
            guard let maxAge else { return }
            if isScanning { return }
            if let scannedAt, ContinuousClock.now - scannedAt < maxAge { return }
        }
        task?.cancel()
        self.signature = signature
        isScanning = true
        let target = CleanupScanService.Target(path: root.path, title: root.lastPathComponent)
        // 基准与清理窗口一致：用户在窗口里给这个仓库选过基准就用它。
        let options = CleanupScanService.Options(includeRemoteBranches: true, inUsePaths: [root.path],
                                                 baseOverrides: CleanupBaseChoices.shared.all, cache: cache)
        task = Task { [weak self] in
            let report = await Self.scan(target, options: options, client: client)
            guard let self, !Task.isCancelled else { return }
            self.apply(report)
        }
    }

    @concurrent
    private static func scan(_ target: CleanupScanService.Target, options: CleanupScanService.Options,
                             client: GitClient) async -> CleanupScanService.Report {
        await CleanupScanService.scan(target, options: options, client: client, fetch: CleanupScanService.noFetch)
    }

    private func apply(_ report: CleanupScanService.Report) {
        isScanning = false
        scannedAt = .now
        guard let scan = report.scan else {
            branches = [:]
            worktrees = [:]
            base = nil
            safeCount = 0
            return
        }
        let branches = Dictionary(scan.branches.map { ($0.branch.refName, Hint(verdict: $0.verdict, reasons: $0.reasons)) },
                                  uniquingKeysWith: { first, _ in first })
        let worktrees = Dictionary(scan.worktrees.map { (GitClient.canonicalPath($0.worktree.path), Hint(verdict: $0.verdict, reasons: $0.reasons)) },
                                   uniquingKeysWith: { first, _ in first })
        if branches != self.branches { self.branches = branches }
        if worktrees != self.worktrees { self.worktrees = worktrees }
        if base != scan.base { base = scan.base }
        let safe = branches.values.filter { $0.verdict == .safe }.count + worktrees.values.filter { $0.verdict == .safe }.count
            + scan.directories.filter { $0.verdict == .safe }.count
        if safe != safeCount { safeCount = safe }
    }

    /// 等这一轮扫完（测试用）。
    func waitUntilIdle() async { await task?.value }

    func reset() {
        task?.cancel()
        task = nil
        signature = nil
        scannedAt = nil
        branches = [:]
        worktrees = [:]
        base = nil
        safeCount = 0
        isScanning = false
    }

    /// refs 的指纹：分支名与 tip 都没变就不必重扫（工作树页的列表变化另算）。
    static func signature(branches: [GitBranch], worktrees: [GitWorktree]) -> String {
        let refs = branches.map { "\($0.refName)=\($0.sha)" }
        let trees = worktrees.map { "\($0.path)=\($0.head ?? "")" }
        return (refs + ["--"] + trees).joined(separator: "\n")
    }
}
