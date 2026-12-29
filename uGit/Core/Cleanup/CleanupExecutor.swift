import Foundation
import GitKit
import Synchronization

/// 清理的执行（docs/branch-cleanup.md §3）：按刚重扫的结果复核要清的项，再按「工作树 → 孤儿目录 → 本地分支 →
/// 远端分支」的顺序删，删前把 git 找不回的东西归档（工作树的补丁与未跟踪文件、孤儿分支的 bundle；孤儿目录整个移到
/// 废纸篓），每删一项记一条清理记录。
///
/// 规则：
/// - 只认这次重扫里 `id` 与 `token` 都对得上的项；对不上是 `stale`（扫描后又变了），找不到是 `missing`；
/// - `keep` 一律不删；远端分支只删 `safe` 的（会影响别人），远端被别人推过就不删（`--force-with-lease`）；
/// - 分支检出在某个工作树里时，那个工作树必须同一批清掉（先删工作树，删失败分支就跳过）。
///
/// 进度与取消（§3.1）：执行中逐项报 `Event`（窗口底栏的进度、行上的结果）；取消（`Cancellation`，或所在的 Task 被取消：
/// 命令行客户端断开、⌘Q）在下一个安全点生效——正在做的那一项 / 那一批做完（git 操作不随 Task 取消中途打断），
/// 之后的不再开始，记 `cancelled`。已经删掉的照常记清理记录，撤销不受影响。
///
/// 批量（§3.1）：同一个仓库的本地分支一批一条 `branch -D`、同一个 remote 的远端分支一批一条 `push`（`Tuning`），
/// 核对条件与逐个删一样；批里没成的项再逐个删，拿到和以前一样的结果。
nonisolated enum CleanupExecutor {
    /// 调用方要清的一项（来自之前的扫描结果）。
    struct Selection: Sendable, Equatable, Hashable {
        var id: String
        var token: String
    }

    enum Status: String, Sendable, Equatable {
        case deleted, stale, missing, refused, unsupported, failed, skipped
        /// 取消了，没有处理（没开始）。
        case cancelled
    }

    struct Result: Sendable, Equatable {
        var id: String
        /// `branch` / `remote_branch` / `worktree` / `directory`；找不到的项为 `unknown`。
        var kind: String
        var name: String
        var status: Status
        var message: String?
        var sha: String?
        /// 归档目录（工作树）、bundle 文件（孤儿分支）或废纸篓里的位置（孤儿目录）。
        var archive: String?
        /// 清理记录的 id（`cleanup-undo` 用）。
        var logEntry: String?
    }

    enum Planned: Sendable, Equatable {
        case branch(GitBranchCleanupItem)
        case worktree(GitWorktreeCleanupItem)
        case directory(GitDirectoryCleanupItem)

        var id: String {
            switch self {
            case .branch(let item): "branch:\(item.branch.refName)"
            case .worktree(let item): "worktree:\(item.worktree.path)"
            case .directory(let item): "directory:\(item.path)"
            }
        }

        var verdict: GitCleanupVerdict {
            switch self {
            case .branch(let item): item.verdict
            case .worktree(let item): item.verdict
            case .directory(let item): item.verdict
            }
        }
    }

    // MARK: - 进度、取消与批量

    /// 正在做哪一类。
    enum Step: Sendable, Equatable {
        case worktree, directory, branch
        case remoteBranch(remote: String)
    }

    /// 执行中的事件（一个仓库内按顺序；`applyAll` 并行跑多个仓库时各报各的）。
    enum Event: Sendable, Equatable {
        /// 执行前在这个仓库上重扫复核。
        case verifying
        /// 开始做一项或一批（`Planned.id`）。
        case started(ids: [String], step: Step)
        /// 删完工作树后 `git worktree prune`。
        case pruning
        /// 一项有了结果（复核时直接给的、执行的、取消的都报一次）。
        case finished(Result)
    }

    typealias Progress = @Sendable (Event) async -> Void

    /// 取消标记：置上之后在下一个安全点停下。
    final class Cancellation: Sendable {
        private let flag = Mutex(false)
        init() {}
        func cancel() { flag.withLock { $0 = true } }
        var isCancelled: Bool { flag.withLock { $0 } }
    }

    /// 批量的大小与仓库并行数。`serial` 是改动前的逐项写法（探针对照用）。
    struct Tuning: Sendable, Equatable {
        /// 一条 `branch -D` 删几个本地分支（本地操作，几十毫秒）。
        var localBranchBatch = 100
        /// 一条 `push` 删几个远端分支：取消在批与批之间生效，一批要在 1–2 秒内推完。
        var remoteBranchBatch = 20
        /// 同时执行几个仓库（每个仓库里仍按顺序）。
        var repositoryConcurrency = CleanupScanService.concurrency

        static let standard = Tuning()
        static let serial = Tuning(localBranchBatch: 1, remoteBranchBatch: 1, repositoryConcurrency: 1)
    }

    static let cancelledMessage = "已取消，没有处理"

    static func isStopping(_ cancellation: Cancellation?) -> Bool {
        cancellation?.isCancelled == true || Task.isCancelled
    }

    /// 在一个不随调用方取消的任务里跑：取消只在两项之间生效，正在跑的 git（推送、删工作树）不会被中途杀掉。
    private static func shielded<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) async throws -> T {
        try await Task { try await body() }.value
    }

    private final class Box<T: Sendable>: Sendable {
        private let storage = Mutex<T?>(nil)
        func set(_ value: T) { storage.withLock { $0 = value } }
        var value: T? { storage.withLock { $0 } }
    }

    // MARK: - 复核

    /// 按重扫结果把请求分成「能执行的」与「直接给结果的」。顺序跟请求一致，重复的 id 只算一次。
    static func plan(_ selections: [Selection], scan: GitCleanupScan) -> (actionable: [Planned], results: [Result]) {
        var lookup: [String: Planned] = [:]
        for item in scan.worktrees { lookup[Planned.worktree(item).id] = .worktree(item) }
        for item in scan.branches { lookup[Planned.branch(item).id] = .branch(item) }
        for item in scan.directories { lookup[Planned.directory(item).id] = .directory(item) }

        var seen: Set<String> = []
        var candidates: [(Selection, Planned)] = []
        var results: [Result] = []
        for selection in selections where seen.insert(selection.id).inserted {
            guard let planned = lookup[selection.id] else {
                results.append(Result(id: selection.id, kind: "unknown", name: selection.id, status: .missing,
                                      message: "找不到这一项（可能已经删掉了），重新扫描后再试"))
                continue
            }
            var result = Self.result(for: planned, status: .refused)
            if planned.token != selection.token {
                result.status = .stale
                result.message = "扫描之后它又有变化，重新扫描后再确认"
            } else if planned.verdict == .keep {
                result.message = "保留项不会被清理（\(planned.reasons.map(\.rawValue).joined(separator: ", "))）"
            } else if case .branch(let item) = planned, item.branch.isRemote, planned.verdict != .safe {
                result.message = "远端分支只清理「可清理」项（删了会影响其他人）"
            } else {
                candidates.append((selection, planned))
                continue
            }
            results.append(result)
        }

        // 检出在工作树里的分支：那个工作树也得在这一批里能清，否则 git 会拒绝删分支。
        let worktrees = Set(candidates.compactMap { pair -> String? in
            if case .worktree(let item) = pair.1 { return GitClient.canonicalPath(item.worktree.path) }
            return nil
        })
        var actionable: [Planned] = []
        for (_, planned) in candidates {
            if case .branch(let item) = planned, let worktree = item.checkedOutWorktree,
               !worktrees.contains(GitClient.canonicalPath(worktree)) {
                var result = Self.result(for: planned, status: .refused)
                result.message = "分支检出在工作树 \(worktree) 里：先（或同时）清理那个工作树"
                results.append(result)
                continue
            }
            actionable.append(planned)
        }
        return (actionable, results)
    }

    static func result(for planned: Planned, status: Status, message: String? = nil) -> Result {
        switch planned {
        case .branch(let item):
            Result(id: planned.id, kind: item.branch.isRemote ? "remote_branch" : "branch", name: item.branch.displayName,
                   status: status, message: message, sha: item.branch.sha)
        case .worktree(let item):
            Result(id: planned.id, kind: "worktree", name: item.worktree.path, status: status, message: message, sha: item.worktree.head)
        case .directory(let item):
            Result(id: planned.id, kind: "directory", name: item.path, status: status, message: message)
        }
    }

    // MARK: - 一个仓库：重扫复核 + 执行

    /// 执行前在 `target` 上重扫复核 `selections`，再执行能执行的项。命令行（用户在面板确认后）与清理窗口共用。
    /// `run` 把执行登记进窗口状态与退出确认（`CleanupCenter.run`）；它抛错（仓库正忙）时这些项都记 `failed`。
    ///
    /// `cache`：扫描时用的落地结论缓存（按 base sha + tip sha，结论对同一对提交是确定的），复核时没动过的分支
    /// 不再跑 cherry / merge-tree；指纹照样逐项重算。`progress` 每一项都报一次 `finished`（含复核直接给的结果）。
    @MainActor
    static func apply(
        _ selections: [Selection],
        target: CleanupScanService.Target,
        base: String?,
        inUsePaths: [String],
        client: GitClient,
        store: CleanupStore?,
        network: CleanupNetwork,
        baseChoices: CleanupBaseChoices = .shared,
        cache: GitCleanupScanCache? = nil,
        tuning: Tuning = .standard,
        cancellation: Cancellation? = nil,
        progress: Progress? = nil,
        run: (_ title: String, _ work: @escaping @Sendable () async -> [Result]) async throws -> [Result]
    ) async -> [Result] {
        guard !selections.isEmpty else { return [] }
        func reported(_ results: [Result]) async -> [Result] {
            for result in results { await progress?(.finished(result)) }
            return results
        }
        func cancelled() -> [Result] {
            selections.map { Result(id: $0.id, kind: "unknown", name: $0.id, status: .cancelled, message: cancelledMessage) }
        }
        if isStopping(cancellation) { return await reported(cancelled()) }
        await progress?(.verifying)
        let includeRemote = selections.contains { $0.id.hasPrefix("branch:refs/remotes/") }
        // `base` 是扫描时实际用的基准（token 里含它的 sha）；调用方没给时按扫描的同一套规则定（含窗口里选的基准）。
        var options = CleanupScanService.Options(base: base, includeRemoteBranches: includeRemote, inUsePaths: inUsePaths)
        options.baseOverrides = baseChoices.all
        options.cache = cache
        let report = await CleanupScanService.scan(target, options: options, client: client, fetch: CleanupScanService.noFetch)
        // 复核是只读的：取消时可以打断；没扫完就一项都不动。
        if report.failureReason == .cancelled || isStopping(cancellation) { return await reported(cancelled()) }
        guard let scan = report.scan else {
            return await reported(selections.map { Result(id: $0.id, kind: "unknown", name: $0.id, status: .failed, message: report.failure) })
        }
        let plan = plan(selections, scan: scan)
        _ = await reported(plan.results)
        guard !plan.actionable.isEmpty else { return plan.results }
        let root = URL(fileURLWithPath: target.path, isDirectory: true)
        let title = target.title
        let planned = plan.actionable
        do {
            let executed = try await run(String(localized: "正在清理「\(title)」的 \(planned.count) 项…")) {
                await execute(planned, root: root, repositoryTitle: title, client: client, store: store, network: network,
                              tuning: tuning, cancellation: cancellation, progress: progress)
            }
            return plan.results + executed
        } catch {
            let message = (error as? ExternalWriteBusy)?.description ?? GitErrorPresentation.message(for: error)
            return plan.results + (await reported(planned.map { result(for: $0, status: .failed, message: message) }))
        }
    }

    // MARK: - 多个仓库

    /// 一个仓库要清的项。
    struct Job: Sendable {
        var selections: [Selection]
        var target: CleanupScanService.Target
        var base: String?
    }

    /// 多个仓库一起执行：同时跑 `tuning.repositoryConcurrency` 个（各自仍按顺序），结果按 `jobs` 的顺序返回。
    /// 取消后还没开始的仓库不再复核，全部记 `cancelled`。`finished` 在每个仓库做完时调（主线程）。
    @MainActor
    static func applyAll(
        _ jobs: [Job],
        inUsePaths: [String],
        client: GitClient,
        store: CleanupStore?,
        network: CleanupNetwork,
        baseChoices: CleanupBaseChoices = .shared,
        cache: GitCleanupScanCache? = nil,
        tuning: Tuning = .standard,
        cancellation: Cancellation? = nil,
        progress: (@Sendable (_ job: Int, _ event: Event) async -> Void)? = nil,
        run: @escaping @MainActor (_ job: Int, _ title: String, _ work: @escaping @Sendable () async -> [Result]) async throws -> [Result],
        finished: (@MainActor (_ job: Int, _ results: [Result]) -> Void)? = nil
    ) async -> [[Result]] {
        var output = Array(repeating: [Result](), count: jobs.count)
        let limit = max(1, tuning.repositoryConcurrency)
        // 每个仓库一个子任务（主线程上跑，git 在子进程里）：一次最多 `limit` 个。
        let start: @MainActor (Int) async -> (Int, [Result]) = { index in
            let results = await applyJob(jobs[index], index: index, inUsePaths: inUsePaths, client: client, store: store, network: network,
                                         baseChoices: baseChoices, cache: cache, tuning: tuning, cancellation: cancellation,
                                         progress: progress, run: run)
            return (index, results)
        }
        await withTaskGroup(of: (Int, [Result]).self) { group in
            var next = 0
            while next < min(limit, jobs.count) {
                let index = next
                next += 1
                group.addTask { await start(index) }
            }
            while let done = await group.next() {
                output[done.0] = done.1
                finished?(done.0, done.1)
                guard next < jobs.count else { continue }
                let index = next
                next += 1
                group.addTask { await start(index) }
            }
        }
        return output
    }

    @MainActor
    private static func applyJob(
        _ job: Job, index: Int, inUsePaths: [String], client: GitClient, store: CleanupStore?, network: CleanupNetwork,
        baseChoices: CleanupBaseChoices, cache: GitCleanupScanCache?, tuning: Tuning, cancellation: Cancellation?,
        progress: (@Sendable (_ job: Int, _ event: Event) async -> Void)?,
        run: @escaping @MainActor (_ job: Int, _ title: String, _ work: @escaping @Sendable () async -> [Result]) async throws -> [Result]
    ) async -> [Result] {
        var forward: Progress?
        if let progress { forward = { @Sendable event in await progress(index, event) } }
        return await apply(job.selections, target: job.target, base: job.base, inUsePaths: inUsePaths, client: client, store: store,
                           network: network, baseChoices: baseChoices, cache: cache, tuning: tuning, cancellation: cancellation,
                           progress: forward) { title, work in
            try await run(index, title, work)
        }
    }

    /// 按清理记录恢复一个分支：本地分支 `git branch <名> <sha>`，远端分支把 sha 推回去（远端已有同名分支时拒绝）。
    /// 成功后记一条 `restored`。工作树、孤儿目录、已经恢复过的记录不处理（返回 `unsupported` / `refused`）。
    @MainActor
    static func restore(
        _ entry: CleanupStore.Entry,
        client: GitClient,
        store: CleanupStore,
        network: CleanupNetwork,
        run: (_ title: String, _ work: @escaping @Sendable () async throws -> Void) async throws -> Void
    ) async -> (status: String, message: String) {
        switch entry.kind {
        case "worktree":
            return ("unsupported", "工作树按归档里的 README.txt 恢复：\(entry.archive ?? "（没有需要归档的改动，用 git worktree add 重新检出即可）")")
        case "directory":
            return ("unsupported", "目录在废纸篓里，从废纸篓「放回原处」即可：\(entry.archive ?? entry.name)")
        default:
            break
        }
        guard let sha = entry.sha else { return ("unsupported", "这条记录没有提交，无法恢复") }
        if entry.restoredAt != nil { return ("refused", "已经恢复过") }
        // 仓库文件夹没了：不启动 git（只会报「无法启动 git」）。
        guard CleanupScanService.directoryExists(entry.repository) else {
            return ("failed", CleanupScanService.missingDirectoryMessage(entry.repository))
        }
        let root = URL(fileURLWithPath: entry.repository, isDirectory: true)
        let name = entry.name
        let remote = entry.remote
        do {
            if let remote {
                let branch = String(name.dropFirst(remote.count + 1))
                try await run(String(localized: "正在恢复远端分支「\(name)」…")) {
                    try await network.run(root) { options in
                        try await client.restoreRemoteBranch(remote: remote, branch: branch, at: sha, options: options, in: root)
                    }
                }
            } else {
                try await run(String(localized: "正在恢复分支「\(name)」…")) { try await client.restoreBranch(name, at: sha, in: root) }
            }
            try? store.markRestored(entry.id)
            return ("restored", "已恢复到 \(sha.prefix(10))")
        } catch {
            var message = (error as? ExternalWriteBusy)?.description ?? GitErrorPresentation.message(for: error)
            if let archive = entry.archive, archive.hasSuffix(".bundle") {
                message += "；可从 bundle 取回：git fetch \"\(archive)\" refs/heads/\(name):refs/heads/\(name)"
            }
            return ("failed", message)
        }
    }

    // MARK: - 执行

    /// 执行已经复核过的项。`store` 为 `nil` 时（拿不到 Application Support）需要归档的项一律不删。
    ///
    /// 顺序：工作树 → 孤儿目录 → 本地分支 → 远端分支（按 remote 分组）。每项（或每批）开始前看一次取消；
    /// 取消后没开始的项记 `cancelled`，已经删掉的照常写进清理记录。
    static func execute(
        _ planned: [Planned],
        root: URL,
        repositoryTitle: String,
        client: GitClient,
        store: CleanupStore?,
        network: CleanupNetwork = .direct,
        now: Date = Date(),
        tuning: Tuning = .standard,
        cancellation: Cancellation? = nil,
        progress: Progress? = nil
    ) async -> [Result] {
        let archiveRoot = store?.archiveDirectory(repository: root.path, title: repositoryTitle, date: now)
        var results: [Result] = []
        var handled: Set<String> = []
        var entries: [CleanupStore.Entry] = []
        var failedWorktrees: Set<String> = []
        var removedAny = false
        var pruned = false

        func record(_ planned: Planned, archive: URL?) -> CleanupStore.Entry {
            let entry: CleanupStore.Entry
            switch planned {
            case .branch(let item):
                var remote: String?
                if case .remote(let name) = item.branch.kind { remote = name }
                entry = CleanupStore.Entry(
                    id: UUID().uuidString, date: now, repository: root.path, repositoryTitle: repositoryTitle,
                    kind: remote == nil ? "branch" : "remote_branch",
                    name: item.branch.displayName, sha: item.branch.sha, verdict: item.verdict.rawValue,
                    reasons: item.reasons.map(\.rawValue), archive: archive?.path, remote: remote)
            case .worktree(let item):
                entry = CleanupStore.Entry(
                    id: UUID().uuidString, date: now, repository: root.path, repositoryTitle: repositoryTitle, kind: "worktree",
                    name: item.worktree.path, sha: item.worktree.head, branch: item.worktree.branchName,
                    verdict: item.verdict.rawValue, reasons: item.reasons.map(\.rawValue), archive: archive?.path)
            case .directory(let item):
                entry = CleanupStore.Entry(
                    id: UUID().uuidString, date: now, repository: root.path, repositoryTitle: repositoryTitle, kind: "directory",
                    name: item.path, verdict: item.verdict.rawValue, reasons: item.reasons.map(\.rawValue), archive: archive?.path)
            }
            entries.append(entry)
            return entry
        }

        func finish(_ result: Result) async {
            handled.insert(result.id)
            results.append(result)
            await progress?(.finished(result))
        }

        func deleted(_ planned: Planned, archive: URL?, message: String?) async {
            let entry = record(planned, archive: archive)
            var result = Self.result(for: planned, status: .deleted, message: message)
            result.archive = archive?.path
            result.logEntry = entry.id
            await finish(result)
        }

        func stopping() -> Bool { isStopping(cancellation) }

        // 一个本地分支（孤儿历史先打 bundle）：改动前的逐个写法，批里没删成的也走这里拿到原样的结果。
        func deleteBranch(_ item: GitBranchCleanupItem) async {
            let planned = Planned.branch(item)
            await progress?(.started(ids: [planned.id], step: .branch))
            do {
                let archive: URL? = try await shielded {
                    var archive: URL?
                    if item.reasons.contains(.orphanHistory) {
                        guard let archiveRoot else { throw ArchiveUnavailable() }
                        try FileManager.default.createDirectory(at: archiveRoot, withIntermediateDirectories: true)
                        let bundle = uniqueURL(archiveRoot.appendingPathComponent("\(CleanupStore.sanitized(item.branch.name)).bundle"))
                        try await client.createBundle(at: bundle, refs: [item.branch.refName], in: root)
                        archive = bundle
                    }
                    try await client.deleteBranchForCleanup(item.branch.name, expecting: item.branch.sha, in: root)
                    return archive
                }
                await deleted(planned, archive: archive, message: archive == nil ? nil : "历史已打包成 bundle")
            } catch is GitCleanupStale {
                await finish(Self.result(for: planned, status: .stale, message: "复核时分支已经移动，未删除"))
            } catch {
                await finish(Self.result(for: planned, status: .failed, message: Self.message(for: error)))
            }
        }

        func deleteBranches(_ items: [GitBranchCleanupItem]) async {
            guard items.count > 1 else {
                if let item = items.first { await deleteBranch(item) }
                return
            }
            await progress?(.started(ids: items.map { Planned.branch($0).id }, step: .branch))
            do {
                let outcome = try await shielded {
                    try await client.deleteBranchesForCleanup(items.map { ($0.branch.name, $0.branch.sha) }, in: root)
                }
                var retry: [GitBranchCleanupItem] = []
                for item in items {
                    let planned = Planned.branch(item)
                    if outcome.deleted.contains(item.branch.name) {
                        await deleted(planned, archive: nil, message: nil)
                    } else if outcome.stale.contains(item.branch.name) {
                        await finish(Self.result(for: planned, status: .stale, message: "复核时分支已经移动，未删除"))
                    } else {
                        retry.append(item)
                    }
                }
                for item in retry where !stopping() { await deleteBranch(item) }
            } catch {
                for item in items { await finish(Self.result(for: .branch(item), status: .failed, message: Self.message(for: error))) }
            }
        }

        func deleteRemoteBranch(_ item: GitBranchCleanupItem, remote: String) async {
            let planned = Planned.branch(item)
            await progress?(.started(ids: [planned.id], step: .remoteBranch(remote: remote)))
            do {
                try await shielded {
                    try await network.run(root) { options in
                        try await client.deleteRemoteBranchForCleanup(remote: remote, branch: item.branch.name, expecting: item.branch.sha,
                                                                      options: options, in: root)
                    }
                }
                await deleted(planned, archive: nil, message: "已从 \(remote) 删除")
            } catch {
                await finish(Self.result(for: planned, status: .failed, message: Self.message(for: error)))
            }
        }

        func deleteRemoteBranches(_ items: [GitBranchCleanupItem], remote: String) async {
            guard items.count > 1 else {
                if let item = items.first { await deleteRemoteBranch(item, remote: remote) }
                return
            }
            await progress?(.started(ids: items.map { Planned.branch($0).id }, step: .remoteBranch(remote: remote)))
            let box = Box<GitClient.RemoteBatchOutcome>()
            do {
                try await shielded {
                    try await network.run(root) { options in
                        box.set(try await client.deleteRemoteBranchesForCleanup(
                            remote: remote, branches: items.map { ($0.branch.name, $0.branch.sha) }, options: options, in: root))
                    }
                }
                let outcome = box.value ?? GitClient.RemoteBatchOutcome(retry: items.map(\.branch.name))
                var retry: [GitBranchCleanupItem] = []
                for item in items {
                    if outcome.deleted.contains(item.branch.name) {
                        await deleted(.branch(item), archive: nil, message: "已从 \(remote) 删除")
                    } else {
                        retry.append(item)
                    }
                }
                // 远端拒了的逐个再推一次：pre-receive 拒的是整条推送，逐个推时别的分支照样能删；
                // 真被拒的（远端被别人推过、受保护）拿到和以前一样的报错。
                for item in retry where !stopping() { await deleteRemoteBranch(item, remote: remote) }
            } catch {
                // 整条推送失败（连不上、认证失败）：逐个推也只会每个失败一次，不再重试。
                for item in items { await finish(Self.result(for: .branch(item), status: .failed, message: Self.message(for: error))) }
            }
        }

        phases: do {
            for case .worktree(let item) in planned {
                if stopping() { break phases }
                let planned = Planned.worktree(item)
                await progress?(.started(ids: [planned.id], step: .worktree))
                do {
                    let archive: URL? = try await shielded {
                        guard !item.worktree.isPrunable else { return nil }
                        let archive = try await archiveWorktree(item, under: archiveRoot, client: client)
                        try await client.removeWorktreeForCleanup(path: item.worktree.path, in: root)
                        return archive
                    }
                    removedAny = true
                    await deleted(planned, archive: archive, message: archive == nil ? nil : "未提交的改动已归档")
                } catch {
                    failedWorktrees.insert(GitClient.canonicalPath(item.worktree.path))
                    await finish(Self.result(for: planned, status: .failed, message: Self.message(for: error)))
                }
            }
            if removedAny {
                await progress?(.pruning)
                _ = try? await shielded { try await client.pruneWorktrees(in: root) }
                pruned = true
            }

            // 孤儿目录：git 管不到里面的内容，整个移到废纸篓（能从废纸篓放回）。
            for case .directory(let item) in planned {
                if stopping() { break phases }
                let planned = Planned.directory(item)
                await progress?(.started(ids: [planned.id], step: .directory))
                do {
                    let url = URL(fileURLWithPath: item.path, isDirectory: true)
                    let archive = try store.map { try $0.trash(url) } ?? CleanupStore.systemTrash(url)
                    await deleted(planned, archive: archive, message: "已移到废纸篓")
                } catch {
                    await finish(Self.result(for: planned, status: .failed, message: error.localizedDescription))
                }
            }

            // 本地分支：按原来的顺序，连续的可以一起删的凑成一批；孤儿历史要先打 bundle，逐个删。
            var batch: [GitBranchCleanupItem] = []
            for case .branch(let item) in planned where !item.branch.isRemote {
                if let worktree = item.checkedOutWorktree, failedWorktrees.contains(GitClient.canonicalPath(worktree)) {
                    await finish(Self.result(for: .branch(item), status: .skipped, message: "所在的工作树没有删掉，分支保留"))
                    continue
                }
                if item.reasons.contains(.orphanHistory) || tuning.localBranchBatch <= 1 {
                    if !batch.isEmpty {
                        if stopping() { break phases }
                        await deleteBranches(batch)
                        batch = []
                    }
                    if stopping() { break phases }
                    await deleteBranch(item)
                    continue
                }
                batch.append(item)
                if batch.count >= tuning.localBranchBatch {
                    if stopping() { break phases }
                    await deleteBranches(batch)
                    batch = []
                }
            }
            if !batch.isEmpty {
                if stopping() { break phases }
                await deleteBranches(batch)
            }

            // 远端分支最后删：要联网，失败了不影响本地的结果。同一个 remote 的凑成一批一条 push。
            var remotes: [String] = []
            var byRemote: [String: [GitBranchCleanupItem]] = [:]
            for case .branch(let item) in planned {
                guard case .remote(let remote) = item.branch.kind else { continue }
                if byRemote[remote] == nil { remotes.append(remote) }
                byRemote[remote, default: []].append(item)
            }
            let size = max(1, tuning.remoteBranchBatch)
            for remote in remotes {
                let items = byRemote[remote] ?? []
                for start in stride(from: 0, to: items.count, by: size) {
                    if stopping() { break phases }
                    await deleteRemoteBranches(Array(items[start..<min(start + size, items.count)]), remote: remote)
                }
            }
        }

        // 取消后没开始的项。
        for item in planned where !handled.contains(item.id) {
            await finish(Self.result(for: item, status: .cancelled, message: cancelledMessage))
        }
        if removedAny, !pruned { _ = try? await shielded { try await client.pruneWorktrees(in: root) } }
        if let store {
            try? store.append(entries)
            store.pruneArchives(now: now)
        }
        return results
    }

    struct ArchiveUnavailable: Error {}

    private static func message(for error: Error) -> String {
        if error is ArchiveUnavailable { return "无法创建归档目录，为免丢失内容未删除" }
        return GitErrorPresentation.message(for: error)
    }

    /// 工作树里 git 找不回的内容：已跟踪文件的补丁（`changes.patch`）+ 未跟踪、未忽略的文件（`untracked/`）。
    /// 没有这些内容时不建目录，返回 `nil`。ignored 产物可以再生，不归档。
    static func archiveWorktree(_ item: GitWorktreeCleanupItem, under root: URL?, client: GitClient) async throws -> URL? {
        let worktree = item.worktree.url
        let patch = try await client.uncommittedPatch(at: worktree)
        let untracked = try await client.untrackedFiles(at: worktree)
        guard !patch.isEmpty || !untracked.isEmpty else { return nil }
        guard let root else { throw ArchiveUnavailable() }

        let manager = FileManager.default
        let target = uniqueURL(root.appendingPathComponent("worktree-\(CleanupStore.sanitized(worktree.lastPathComponent))", isDirectory: true))
        try manager.createDirectory(at: target, withIntermediateDirectories: true)
        if !patch.isEmpty {
            try patch.write(to: target.appendingPathComponent("changes.patch"))
        }
        if !untracked.isEmpty {
            let base = target.appendingPathComponent("untracked", isDirectory: true)
            for path in untracked {
                let components = path.split(separator: "/")
                guard !components.isEmpty, !components.contains(where: { $0 == ".." || $0 == "." }) else { continue }
                let destination = base.appendingPathComponent(path)
                try manager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
                try manager.copyItem(at: worktree.appendingPathComponent(path), to: destination)
            }
        }
        let head = item.worktree.head ?? ""
        let checkout = item.worktree.branchName.map { "git worktree add \"\(item.worktree.path)\" \($0)" }
            ?? "git worktree add --detach \"\(item.worktree.path)\" \(head)"
        var steps = [checkout, "cd \"\(item.worktree.path)\""]
        if !patch.isEmpty { steps.append("git apply --binary \"\(target.appendingPathComponent("changes.patch").path)\"") }
        if !untracked.isEmpty { steps.append("cp -R \"\(target.appendingPathComponent("untracked").path)/.\" .") }
        let readme = """
            uGit 清理工作树前的归档
            工作树：\(item.worktree.path)
            HEAD：\(head)
            分支：\(item.worktree.branchName ?? "（分离头指针）")

            恢复：
            \(steps.map { "  " + $0 }.joined(separator: "\n"))

            """
        try Data(readme.utf8).write(to: target.appendingPathComponent("README.txt"))
        return target
    }

    /// 同名已存在时加 `-2`、`-3`…
    private static func uniqueURL(_ url: URL) -> URL {
        let manager = FileManager.default
        guard manager.fileExists(atPath: url.path) else { return url }
        let ext = url.pathExtension
        let stem = ext.isEmpty ? url.lastPathComponent : String(url.lastPathComponent.dropLast(ext.count + 1))
        var index = 2
        while true {
            let name = ext.isEmpty ? "\(stem)-\(index)" : "\(stem)-\(index).\(ext)"
            let candidate = url.deletingLastPathComponent().appendingPathComponent(name)
            if !manager.fileExists(atPath: candidate.path) { return candidate }
            index += 1
        }
    }
}

extension CleanupExecutor.Planned {
    nonisolated var token: String {
        switch self {
        case .branch(let item): item.token
        case .worktree(let item): item.token
        case .directory(let item): item.token
        }
    }

    nonisolated var reasons: [GitCleanupReason] {
        switch self {
        case .branch(let item): item.reasons
        case .worktree(let item): item.reasons
        case .directory(let item): item.reasons
        }
    }
}

extension RepositoryLibrary {
    /// 清理删掉的工作树要是在仓库列表里，一并从列表移除（目录已经不在了，留着只会是一条打不开的项）。
    func forgetDeletedWorktrees(_ results: [CleanupExecutor.Result]) {
        let deleted = Set(results.filter { ($0.kind == "worktree" || $0.kind == "directory") && $0.status == .deleted }
            .map { GitClient.canonicalPath($0.name) })
        guard !deleted.isEmpty else { return }
        for item in items where deleted.contains(GitClient.canonicalPath(item.path)) {
            remove(path: item.path)
        }
    }
}
