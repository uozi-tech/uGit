import Foundation
import GitKit
import UControlKit
import UDesignKit

// `cleanup-scan` 的响应结构与 handler（docs/branch-cleanup.md §5）。字段名随 ugitctl 与技能文档发版，
// `verdict` / `reasons` 的取值来自 GitKit 的 `GitCleanupVerdict` / `GitCleanupReason`（rawValue 有测试钉着）。

nonisolated struct ControlCleanupReport: Codable, Sendable, Equatable {
    var repositories: [ControlCleanupRepository]
    var totals: ControlCleanupTotals
}

nonisolated struct ControlCleanupTotals: Codable, Sendable, Equatable {
    var safe: Int
    var review: Int
    var keep: Int
    /// 请求带 `sizes` 时：可清理 + 需确认的工作树与孤儿目录占用之和（字节）。
    var reclaimableBytes: Int64?
}

nonisolated struct ControlCleanupRepository: Codable, Sendable, Equatable {
    /// 扫描用的目录（主工作树的根）。
    var path: String
    var title: String
    /// 对比的基准（`origin/main`）与它解析到的提交。
    var base: String?
    var baseSHA: String?
    var defaultBranch: String?
    /// `skipped` / `fetched` / `failed`（失败时照旧扫描，`fetchError` 是原因，结论基于本地已有的远端跟踪分支）。
    var fetch: String
    var fetchError: String?
    /// 这个仓库扫描失败的原因；有它时 `items` 为空。
    var error: String?
    /// 失败的种类：`base_unresolved`（定不了基准，用 `--base` 指定，可选的见 `baseCandidates`）/ `no_commits`
    /// （还没有提交）/ `directory_missing`（文件夹不在了）/ `cancelled` / `git`。`notFailureCodes` 里的不算扫描失败。
    var errorCode: String?
    /// 基准是怎么定的：`explicit`（--base）/ `chosen`（在 uGit 清理窗口里选的）/ `remote_head` / `hosting` /
    /// `conventional`（main、master）/ `only_candidate`。
    var baseSource: String?
    /// 可以选作基准的分支（定不了基准时给 `--base` 参考）。
    var baseCandidates: [String]?
    /// 托管平台的 PR 证据：`skipped`（没联网扫描）/ `used` / `unavailable`（没有能访问它的账号）/ `failed`。
    var pullRequests: String = "skipped"
    var pullRequestError: String?
    var items: [ControlCleanupItem]
}

nonisolated struct ControlCleanupItem: Codable, Sendable, Equatable {
    /// 稳定的项目 id：`branch:<完整引用名>` / `worktree:<目录>`。以后 `cleanup-apply` 凭它和 `token` 指定要清的项。
    var id: String
    /// `branch` / `remote_branch` / `worktree` / `directory`（孤儿目录）。
    var kind: String
    /// 分支的显示名（远端分支带 remote 前缀）；工作树是目录。
    var name: String
    /// 工作树目录。
    var path: String?
    /// 工作树检出的分支（短名）；分离头指针时为空。
    var branch: String?
    /// 分支检出在哪个工作树里。
    var worktree: String?
    var sha: String?
    var upstream: String?
    /// 最后一个提交的时间（ISO 8601）。
    var lastCommitAt: String?
    /// `safe` / `review` / `keep`。
    var verdict: String
    var reasons: [String]
    /// 独有提交的总数与前若干个（带标题）。只有 `unique_commits` 时有。
    var uniqueCommitCount: Int?
    var uniqueCommits: [ControlCleanupCommit]?
    /// 工作树的未提交内容。
    var changes: ControlCleanupChanges?
    /// 孤儿目录：`empty` / `leftover` / `stale_checkout` / `other_repository`，以及顶层条目数。
    var directoryKind: String?
    var entryCount: Int?
    /// 执行前复核用的指纹。
    var token: String
    /// 请求带 `sizes` 时：能清的工作树 / 孤儿目录占用的磁盘空间（字节，含忽略的文件；量不出来时没有）。
    var sizeBytes: Int64? = nil
}

nonisolated struct ControlCleanupCommit: Codable, Sendable, Equatable {
    var sha: String
    var subject: String?
}

nonisolated struct ControlCleanupChanges: Codable, Sendable, Equatable {
    /// `clean` / `landed` / `unlanded` / `unknown`。
    var landing: String
    /// 各列表最多 `ControlCleanup.pathLimit` 条，总数另给。
    var tracked: [String]
    var untracked: [String]
    var ignored: [String]
    var trackedCount: Int
    var untrackedCount: Int
    var ignoredCount: Int
}

nonisolated enum ControlCleanup {
    /// `ping` 里报告的能力名：`cleanup-apply` 认得 `requireReview`。随 ugitctl 发版，不能改。
    static let requireReviewCapability = "cleanup-require-review"
    /// 每个路径列表最多带多少条（总数另给）。
    static let pathLimit = 100
    /// 不算扫描失败的 `errorCode`：仓库还没有提交、文件夹已经不在了（本来就没什么可清理的）。
    static let notFailureCodes: Set<String> = ["no_commits", "directory_missing"]

    /// 扫描失败的仓库数（`notFailureCodes` 不算）。
    static func failureCount(_ repositories: [ControlCleanupRepository]) -> Int {
        repositories.filter { $0.error != nil && !notFailureCodes.contains($0.errorCode ?? "") }.count
    }
    static func snapshot(_ report: CleanupScanService.Report) -> ControlCleanupRepository {
        var repository = ControlCleanupRepository(
            path: report.target.path,
            title: report.target.title,
            base: report.scan?.base,
            baseSHA: report.scan?.baseSHA,
            defaultBranch: report.defaultBranch,
            fetch: "skipped",
            fetchError: nil,
            error: report.failure,
            items: []
        )
        repository.baseSource = report.baseSource.map(wireName)
        switch report.failureReason {
        case nil: break
        case .noCommits?: repository.errorCode = "no_commits"
        case .directoryMissing?: repository.errorCode = "directory_missing"
        case .baseUnresolved?:
            repository.errorCode = "base_unresolved"
            repository.baseCandidates = report.baseCandidates
        case .cancelled?: repository.errorCode = "cancelled"
        case .git?: repository.errorCode = "git"
        }
        switch report.pullRequests {
        case .skipped: repository.pullRequests = "skipped"
        case .used: repository.pullRequests = "used"
        case .unavailable: repository.pullRequests = "unavailable"
        case .failed(let message):
            repository.pullRequests = "failed"
            repository.pullRequestError = message
        }
        switch report.fetch {
        case .skipped: repository.fetch = "skipped"
        case .fetched: repository.fetch = "fetched"
        case .failed(let message):
            repository.fetch = "failed"
            repository.fetchError = message
        }
        guard let scan = report.scan else { return repository }
        repository.items = scan.worktrees.map { snapshot($0, subjects: report.subjects) }
            + scan.directories.map(snapshot)
            + scan.branches.map { snapshot($0, subjects: report.subjects) }
        return repository
    }

    static func snapshot(_ item: GitBranchCleanupItem, subjects: [String: String]) -> ControlCleanupItem {
        var result = ControlCleanupItem(
            id: "branch:\(item.branch.refName)",
            kind: item.branch.isRemote ? "remote_branch" : "branch",
            name: item.branch.displayName,
            worktree: item.checkedOutWorktree,
            sha: item.branch.sha,
            upstream: item.branch.upstream,
            lastCommitAt: item.branch.committerDate.map { ISO8601DateFormatter().string(from: $0) },
            verdict: item.verdict.rawValue,
            reasons: item.reasons.map(\.rawValue),
            token: item.token
        )
        applyUniqueCommits(item.landing, subjects: subjects, to: &result)
        return result
    }

    static func snapshot(_ item: GitWorktreeCleanupItem, subjects: [String: String]) -> ControlCleanupItem {
        var result = ControlCleanupItem(
            id: "worktree:\(item.worktree.path)",
            kind: "worktree",
            name: item.worktree.path,
            path: item.worktree.path,
            branch: item.worktree.branchName,
            sha: item.worktree.head,
            verdict: item.verdict.rawValue,
            reasons: item.reasons.map(\.rawValue),
            token: item.token
        )
        if let landing = item.landing { applyUniqueCommits(landing, subjects: subjects, to: &result) }
        if let files = item.files {
            result.changes = ControlCleanupChanges(
                landing: landingName(files.landing),
                tracked: Array(files.trackedChanges.prefix(pathLimit)),
                untracked: Array(files.untracked.prefix(pathLimit)),
                ignored: Array(files.ignored.prefix(pathLimit)),
                trackedCount: files.trackedChanges.count,
                untrackedCount: files.untracked.count,
                ignoredCount: files.ignored.count
            )
        }
        return result
    }

    static func snapshot(_ item: GitDirectoryCleanupItem) -> ControlCleanupItem {
        ControlCleanupItem(
            id: "directory:\(item.path)",
            kind: "directory",
            name: item.path,
            path: item.path,
            verdict: item.verdict.rawValue,
            reasons: item.reasons.map(\.rawValue),
            directoryKind: item.kind.rawValue,
            entryCount: item.entryCount,
            token: item.token
        )
    }

    private static func applyUniqueCommits(_ landing: GitCommitLanding, subjects: [String: String], to item: inout ControlCleanupItem) {
        guard case .unique(let commits, let count) = landing else { return }
        item.uniqueCommitCount = count
        item.uniqueCommits = commits.map { ControlCleanupCommit(sha: $0, subject: subjects[$0]) }
    }

    static func wireName(_ source: CleanupScanService.BaseSource) -> String {
        switch source {
        case .explicit: "explicit"
        case .chosen: "chosen"
        case .remoteHead: "remote_head"
        case .hosting: "hosting"
        case .conventional: "conventional"
        case .onlyCandidate: "only_candidate"
        }
    }

    static func landingName(_ landing: GitWorktreeFiles.Landing) -> String {
        switch landing {
        case .clean: "clean"
        case .landed: "landed"
        case .unlanded: "unlanded"
        case .unknown: "unknown"
        }
    }

    /// 量能清的工作树与孤儿目录（保留项不量），写进各项的 `sizeBytes`，返回总和。
    static func measureSizes(_ repositories: inout [ControlCleanupRepository]) async -> Int64 {
        let paths = repositories.flatMap(\.items).filter(isMeasurable).compactMap(\.path)
        let sizes = await CleanupSizes.measure(paths)
        var total: Int64 = 0
        for r in repositories.indices {
            for i in repositories[r].items.indices where isMeasurable(repositories[r].items[i]) {
                guard let path = repositories[r].items[i].path, let size = sizes[path] else { continue }
                repositories[r].items[i].sizeBytes = size
                total += size
            }
        }
        return total
    }

    private static func isMeasurable(_ item: ControlCleanupItem) -> Bool {
        (item.kind == "worktree" || item.kind == "directory") && item.verdict != GitCleanupVerdict.keep.rawValue && item.path != nil
    }

    static func totals(_ repositories: [ControlCleanupRepository]) -> ControlCleanupTotals {
        let verdicts = repositories.flatMap(\.items).map(\.verdict)
        return ControlCleanupTotals(
            safe: verdicts.filter { $0 == GitCleanupVerdict.safe.rawValue }.count,
            review: verdicts.filter { $0 == GitCleanupVerdict.review.rawValue }.count,
            keep: verdicts.filter { $0 == GitCleanupVerdict.keep.rawValue }.count
        )
    }
}

extension ControlHandler {
    /// `cleanup-scan`：`all` 时扫全部已管理的仓库，否则扫 `repository` 所在的那个仓库（含它的所有工作树）。
    func cleanupScan(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> ControlResponse {
        let targets: [CleanupScanService.Target]
        if request.all == true {
            targets = CleanupScanService.targets(for: dependencies.library.items)
        } else {
            targets = CleanupScanService.targets(forManagedPath: try repository(request, dependencies).path, in: dependencies.library.items)
        }

        var inUse = dependencies.openRepositories()
        if let cwd = request.cwd, cwd.hasPrefix("/") { inUse.append(cwd) }
        let options = CleanupScanService.Options(
            base: request.base,
            fetch: request.fetch ?? false,
            includeRemoteBranches: request.includeRemote ?? false,
            inUsePaths: inUse,
            pullRequests: .hosting(dependencies.hosting),
            baseOverrides: CleanupBaseChoices.shared.all,
            defaultBranchLookup: .hosting(dependencies.hosting)
        )
        let client = dependencies.environment.client
        let fetch = CleanupScanService.fetcher(client: client, network: .credentials(dependencies.credentials, client: client))

        let reports = await CleanupScanService.scanAll(targets, options: options, client: client, fetch: fetch,
                                                       progress: { ControlActivity.touch() })
        var repositories = reports.map(ControlCleanup.snapshot)
        var totals = ControlCleanup.totals(repositories)
        if request.sizes == true {
            totals.reclaimableBytes = await ControlCleanup.measureSizes(&repositories)
        }
        let failed = ControlCleanup.failureCount(repositories)
        var message = String(localized: "扫描了 \(repositories.count) 个仓库：可清理 \(totals.safe) 项，需确认 \(totals.review) 项，保留 \(totals.keep) 项")
        if let bytes = totals.reclaimableBytes, bytes > 0 { message += String(localized: "，可释放约 \(UFormat.bytes(bytes))") }
        if failed > 0 { message += String(localized: "；\(failed) 个仓库扫描失败") }
        let missing = repositories.filter { $0.errorCode == "directory_missing" }.count
        if missing > 0 { message += String(localized: "；\(missing) 个仓库的文件夹已经不在了") }
        var response = ControlResponse.success(id: request.id, message: message)
        response.cleanup = ControlCleanupReport(repositories: repositories, totals: totals)
        return response
    }
}
