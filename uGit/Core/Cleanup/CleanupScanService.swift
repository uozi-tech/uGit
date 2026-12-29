import Foundation
import GitKit

/// 清理扫描（docs/branch-cleanup.md）在 App 这一层的部分：决定扫哪些仓库、每个仓库用什么当基准、要不要先 fetch，
/// 再调 GitKit 的 `cleanupScan`。判定规则本身都在 GitKit 的 `GitCleanupClassifier`。
///
/// 命令行的 `cleanup-scan` 和以后的清理窗口共用这一份，所以这里不碰界面，也不持有状态。
nonisolated enum CleanupScanService {
    /// 扫描对象：同一个仓库（公共 git 目录相同）的多个已管理条目只扫一次，从主工作树扫，
    /// 它的 linked worktree 作为工作树项一起出现。
    struct Target: Equatable, Sendable {
        /// 扫描时的工作目录（主工作树的根；主工作树没加进 uGit 时退回某个已管理的 linked worktree）。
        var path: String
        var title: String
    }

    struct Options: Sendable {
        /// 基准修订（命令行 `--base`，对所有仓库）；`nil` 时先看 `baseOverrides`，再自动定（见 `resolveBase`）。
        var base: String?
        /// 先 `fetch --all --prune` 再判断（经 `fetch` 闭包，App 用账号凭据、不弹窗）。
        var fetch: Bool = false
        var includeRemoteBranches: Bool = false
        /// 正在用的目录（窗口里打开着的仓库、命令行调用方的当前目录）：所在的工作树一律保留。
        var inUsePaths: [String] = []
        /// 托管平台的 PR 证据（open PR 保留、PR 已合并且 head 等于 tip 可清理）。只在 `fetch`（联网扫描）时用。
        var pullRequests: CleanupPullRequests?
        /// 用户给某个仓库选的基准（`RepositoryAccess.normalized(target.path)` → 基准），见 `CleanupBaseChoices`。
        var baseOverrides: [String: String] = [:]
        /// 托管平台上的默认分支（没有 `origin/HEAD` 时用）；`nil` 时不查。
        var defaultBranchLookup: CleanupDefaultBranchLookup?
        /// 跨扫描复用的提交落地结论（窗口重扫时没变的分支不再判）。
        var cache: GitCleanupScanCache?
    }

    /// 基准是怎么定的（界面在基准旁边注明「自动」还是「你选的」）。
    enum BaseSource: String, Equatable, Sendable {
        /// 命令行 `--base`。
        case explicit
        /// 用户在清理窗口里给这个仓库选的（`CleanupBaseChoices`）。
        case chosen
        /// `<remote>/HEAD` 指向的分支。
        case remoteHead
        /// 托管平台上设的默认分支。
        case hosting
        /// 约定的名字 main / master。
        case conventional
        /// 只有一个分支可选（远端只有一个分支，或没有 remote 时本地只有一个分支）。
        case onlyCandidate
    }

    /// 扫描没做成的原因（结构化；`Report.failure` 是给命令行的一句话）。
    enum FailureReason: Equatable, Sendable {
        /// 仓库还没有任何提交（也就没有分支），没什么可清理的。
        case noCommits
        /// 仓库列表里的这个文件夹已经不在了（被删掉、移走、所在的卷没挂上）。没有跑 git，也不算扫描失败。
        case directoryMissing
        /// 定不了基准：自动规则都不适用、候选不止一个（不替用户猜：基准错了「可清理」就错了）。
        /// `missingChoice` 是之前选过、现在已经不存在的基准。
        case baseUnresolved(missingChoice: String?)
        case cancelled
        /// git 命令失败（原始输出在 `failure` 里）。
        case git
    }

    enum PullRequestState: Equatable, Sendable {
        case skipped
        case used
        /// 没有能访问这个仓库的托管账号。
        case unavailable
        case failed(String)
    }

    enum FetchState: Equatable, Sendable {
        case skipped
        case fetched
        case failed(String)
    }

    struct Report: Sendable {
        var target: Target
        var defaultBranch: String?
        var fetch: FetchState
        var pullRequests: PullRequestState = .skipped
        /// 读 PR 失败时能一键修复的入口（组织还没批准 uGit 等）；界面放在那条提醒上。
        var pullRequestFix: HostingErrorFix?
        var scan: GitCleanupScan?
        /// 独有提交的标题（按 sha）。
        var subjects: [String: String]
        /// 扫描失败的原因（给命令行的一句话，带下一步）；`scan` 为 `nil` 时才有。
        var failure: String?
        /// 同上，结构化（界面按它画「还没定基准」之类的状态，不显示 `failure` 的原文）。
        var failureReason: FailureReason?
        /// 基准是怎么定的；没定下来时为 `nil`。
        var baseSource: BaseSource?
        /// 可以选作基准的分支（远端分支带 remote 前缀）：像主干的在前（`CleanupBaseCandidates`），其余优先的 remote 排前面、
        /// 每组内最近有提交的在前。列得出分支时就有，定不了基准时界面拿它做下拉。
        var baseCandidates: [String] = []
        /// `baseCandidates` 开头有几个是像主干的（自动认出的默认分支、main / master / develop / dev / trunk）：下拉在这之后画分隔线。
        var baseCandidateTrunkCount = 0
    }

    /// 已管理的条目 → 扫描对象（按公共 git 目录去重，保持列表顺序）。
    static func targets(for items: [RepositoryListItem]) -> [Target] {
        var order: [String] = []
        var groups: [String: [RepositoryListItem]] = [:]
        for item in items {
            let key = RepositoryAccess.normalized(item.commonDirectory ?? item.path)
            if groups[key] == nil { order.append(key) }
            groups[key, default: []].append(item)
        }
        return order.compactMap { key in
            guard let members = groups[key], let first = members.first else { return nil }
            let main = members.first { item in
                guard let git = item.gitDirectory, let common = item.commonDirectory else { return false }
                return RepositoryAccess.normalized(git) == RepositoryAccess.normalized(common)
            }
            let chosen = main ?? first
            return Target(path: chosen.path, title: chosen.title)
        }
    }

    /// 某个已管理仓库所在的那一组（公共 git 目录相同）→ 扫描对象。
    static func targets(forManagedPath path: String, in items: [RepositoryListItem]) -> [Target] {
        let key = RepositoryAccess.normalized(path)
        let common = items.first { RepositoryAccess.normalized($0.path) == key }?.commonDirectory
        let members = common.map { common in items.filter { $0.commonDirectory == common } }
            ?? items.filter { RepositoryAccess.normalized($0.path) == key }
        return targets(for: members)
    }

    /// 永远不清理的分支名（本地与各 remote 上的同名分支，以及检出它们的工作树）：不管基准是自动定的还是用户选的。
    /// 窗口、命令行的扫描与执行前复核都经 `scan`，用的是同一份。只认这四个名字，不是通配。
    static let alwaysProtectedBranches = ["main", "master", "dev", "develop"]

    /// 同时扫几个仓库：按核数放宽（每个仓库里还有 `GitCleanupScanner.defaultConcurrency` 个判定并行），2 到 6 个。
    /// 小仓库的耗时是一串前后依赖的短 git 子进程（等的是进程启动，不是 CPU），仓库并行多一些才用得上核；
    /// 再多就要顾及文件描述符：App 的软上限是 256，每个在跑的 git 占 2–3 个，实测 12 个仓库并行时报
    /// 「Too many open files」。实测见 docs/branch-cleanup.md §2.4。
    static let concurrency = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount / 3))

    /// 扫描过程中的事件（窗口画「正在扫描」与逐仓库到达）。`index` 是在 `targets` 里的位置。
    enum Event: Sendable {
        case started(index: Int)
        case finished(index: Int, report: Report)
    }

    /// 限流并行扫描，结果保持 `targets` 的顺序。`progress` 每判完一项、每扫完一个仓库调用一次；
    /// `onEvent` 在每个仓库开始 / 扫完时调用一次（按仓库粒度，不会每判完一个分支就来一次）。
    /// 取消时没扫到的仓库不在结果里。
    ///
    /// 开始的顺序按 `startOrder`（工作树多的先开始），不按列表顺序：一个仓库的耗时大多花在逐个工作树的 status 上，
    /// 排在列表末尾的大仓库最后才开始，整轮就要等它（实测见 docs/branch-cleanup.md §2.4）。
    static func scanAll(
        _ targets: [Target],
        options: Options,
        client: GitClient,
        fetch: @escaping @Sendable (URL, [String]) async throws -> Void,
        concurrency: Int = Self.concurrency,
        progress: (@Sendable () -> Void)? = nil,
        onEvent: (@Sendable (Event) async -> Void)? = nil
    ) async -> [Report] {
        var results = [Report?](repeating: nil, count: targets.count)
        let order = startOrder(targets)
        await withTaskGroup(of: (Int, Report).self) { group in
            var next = 0
            func enqueue() async {
                guard next < order.count, !Task.isCancelled else { return }
                let index = order[next]
                let target = targets[index]
                next += 1
                await onEvent?(.started(index: index))
                group.addTask {
                    (index, await scan(target, options: options, client: client, fetch: fetch, progress: progress))
                }
            }
            for _ in 0..<max(1, concurrency) { await enqueue() }
            while let (index, report) = await group.next() {
                results[index] = report
                progress?()
                await onEvent?(.finished(index: index, report: report))
                await enqueue()
            }
        }
        return results.compactMap { $0 }
    }

    /// `scanAll` 开始扫的顺序（`targets` 的下标）：linked worktree 多的在前，一样多的保持列表顺序。
    /// 工作树数只读 `<公共 git 目录>/worktrees/` 的条目（不跑 git）；读不出来的按 0。
    static func startOrder(_ targets: [Target]) -> [Int] {
        let counts = targets.map { linkedWorktreeCount(at: $0.path) }
        return targets.indices.sorted { lhs, rhs in
            counts[lhs] != counts[rhs] ? counts[lhs] > counts[rhs] : lhs < rhs
        }
    }

    /// 仓库登记的 linked worktree 个数：`<公共 git 目录>/worktrees/` 下的条目数。`path` 是主工作树（`.git` 是目录）
    /// 或 linked worktree（`.git` 文件里 `gitdir: <公共 git 目录>/worktrees/<名字>`）。
    static func linkedWorktreeCount(at path: String) -> Int {
        let dotGit = URL(fileURLWithPath: path, isDirectory: true).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory) else { return 0 }
        var common = dotGit
        if !isDirectory.boolValue {
            guard let text = try? String(contentsOf: dotGit, encoding: .utf8),
                  let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:")
            else { return 0 }
            let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
            let gitDirectory = raw.hasPrefix("/") ? URL(fileURLWithPath: raw) : URL(fileURLWithPath: path).appendingPathComponent(raw)
            let parent = gitDirectory.deletingLastPathComponent()
            guard parent.lastPathComponent == "worktrees" else { return 0 }
            common = parent.deletingLastPathComponent()
        }
        let entries = (try? FileManager.default.contentsOfDirectory(atPath: common.appendingPathComponent("worktrees").path)) ?? []
        return entries.filter { !$0.hasPrefix(".") }.count
    }

    /// 真正去 fetch 的闭包：经 `CleanupNetwork`（有凭据代理时用 app 的账号凭据、不弹窗）。
    static func fetcher(client: GitClient, network: CleanupNetwork) -> @Sendable (URL, [String]) async throws -> Void {
        { root, _ in
            try await network.run(root) { options in try await client.fetch(remote: nil, options: options, in: root) }
        }
    }

    /// 不 fetch（复核、执行前的重扫）。
    static let noFetch: @Sendable (URL, [String]) async throws -> Void = { _, _ in }

    /// 扫一个仓库。不抛错：失败写进 `Report.failure` / `failureReason`，一个仓库坏了不影响其他仓库。
    ///
    /// - Parameters:
    ///   - fetch: 真正去 fetch 的闭包（仓库根、remote 地址）；`options.fetch` 为 `false` 时不调用。
    ///   - progress: 每判完一项调用一次（命令行给长请求续期）。
    static func scan(
        _ target: Target,
        options: Options,
        client: GitClient,
        fetch: @Sendable (URL, [String]) async throws -> Void,
        progress: (@Sendable () -> Void)? = nil
    ) async -> Report {
        let root = URL(fileURLWithPath: target.path, isDirectory: true)
        var report = Report(target: target, defaultBranch: nil, fetch: .skipped, scan: nil, subjects: [:], failure: nil)
        // 文件夹没了就不启动 git：在不存在的目录里起进程只会报「无法启动 git」，看着像 git 坏了。
        guard directoryExists(target.path) else {
            report.failureReason = .directoryMissing
            report.failure = missingDirectoryMessage(target.path)
            return report
        }
        do {
            let remotes = try await client.remotes(in: root)
            if options.fetch, !remotes.isEmpty {
                do {
                    try await fetch(root, remotes.map(\.url))
                    report.fetch = .fetched
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    report.fetch = .failed(GitErrorPresentation.message(for: error))
                }
                progress?()
            }

            // 分支只列一次：定基准、给候选、判定共用（fetch 之后列，远端分支是新的）。`<remote>/HEAD` 和它一起读。
            async let remoteDefault = Self.remoteDefaultBranch(remotes: remotes, client: client, in: root)
            let branches = try await client.branches(in: root, remoteNames: Set(remotes.map(\.name)))
            var ordered = CleanupBaseCandidates.order(branches, remotes: remotes, defaultName: nil)
            report.baseCandidates = ordered.candidates
            report.baseCandidateTrunkCount = ordered.trunkCount
            guard !branches.isEmpty else { throw Unresolved.noCommits }
            let chosen = options.baseOverrides[RepositoryAccess.normalized(target.path)]
            let resolved = try await resolveBase(options.base, chosen: chosen, remotes: remotes, branches: branches,
                                                 remoteDefault: await remoteDefault, lookup: options.defaultBranchLookup, client: client, in: root)
            report.defaultBranch = resolved.defaultBranch
            report.baseSource = resolved.source
            // 认出了默认分支：它排在候选最前面。
            ordered = CleanupBaseCandidates.order(branches, remotes: remotes, defaultName: resolved.defaultBranch)
            report.baseCandidates = ordered.candidates
            report.baseCandidateTrunkCount = ordered.trunkCount
            var hosting: [String: GitCleanupHostingSignal] = [:]
            if options.fetch, let pullRequests = options.pullRequests, !remotes.isEmpty {
                do {
                    if let signals = try await pullRequests.signals(root, remotes) {
                        hosting = signals
                        report.pullRequests = .used
                    } else {
                        report.pullRequests = .unavailable
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    report.pullRequests = .failed(CleanupPullRequests.message(for: error))
                    report.pullRequestFix = CleanupPullRequests.fix(for: error)
                }
                progress?()
            }
            var policy = GitCleanupPolicy(
                base: resolved.base,
                defaultBranch: resolved.defaultBranch,
                inUsePaths: options.inUsePaths,
                includeRemoteBranches: options.includeRemoteBranches,
                hosting: hosting
            )
            policy.protectedDefaultNames = resolved.protectedNames
            policy.protectedBranchPatterns = alwaysProtectedBranches
            let scan = try await client.cleanupScan(policy: policy, in: root, branches: branches, cache: options.cache, progress: progress)
            report.scan = scan
            let unique = scan.branches.flatMap(\.landing.uniqueCommits) + scan.worktrees.flatMap { $0.landing?.uniqueCommits ?? [] }
            report.subjects = (try? await client.commitSubjects(Array(Set(unique)), in: root)) ?? [:]
        } catch is CancellationError {
            report.scan = nil
            report.failureReason = .cancelled
            report.failure = String(localized: "扫描已取消")
        } catch let unresolved as Unresolved {
            report.scan = nil
            switch unresolved {
            case .noCommits:
                report.failureReason = .noCommits
                report.failure = String(localized: "这个仓库还没有提交，没有可清理的分支")
            case .base(let missing):
                report.failureReason = .baseUnresolved(missingChoice: missing)
                report.failure = missing.map { String(localized: "之前选的基准「\($0)」已经不存在，请用 --base 指定基准") }
                    ?? String(localized: "找不到默认分支（没有 origin/HEAD、main 或 master），请用 --base 指定基准")
            }
        } catch {
            report.scan = nil
            report.failureReason = .git
            report.failure = GitErrorPresentation.message(for: error)
        }
        return report
    }

    /// 仓库目录还在、而且是个目录（同侧栏指示器的 `.missing` 判断）。
    static func directoryExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    /// 文件夹不在了的说明（命令行的 `error`、执行 / 恢复时每一项的原因）。
    static func missingDirectoryMessage(_ path: String) -> String {
        String(localized: "找不到这个文件夹（\(RepositoryListItem.abbreviatingHome(path))），可能已被删除或移走；可在 uGit 的仓库列表里移除它")
    }

    /// 定不下来的情况（`scan` 里转成 `FailureReason`）。
    enum Unresolved: Error, Equatable {
        case noCommits
        case base(missingChoice: String?)
    }

    /// 定下来的基准。
    struct ResolvedBase: Equatable, Sendable {
        var base: String
        /// 默认分支短名（报告里的 `defaultBranch`；按它保护本地与各 remote 的同名分支）。
        var defaultBranch: String
        var source: BaseSource
        /// 另外按默认分支保护的短名：基准是用户给的（`--base` / 窗口里选的）时，基准自己的分支名和自动认出的
        /// 默认分支都保护（只多保护、不少保护）。
        var protectedNames: [String] = []
    }

    /// 基准与默认分支，按顺序：
    /// 1. 命令行 `--base`（`explicit`）；
    /// 2. 用户在窗口里给这个仓库选的（`chosen`；已经不存在时报「还没定基准」，不悄悄换成别的）；
    /// 3. 默认分支：`<remote>/HEAD` → 托管平台的默认分支（`lookup`，只在没有 `<remote>/HEAD` 时查）→ main → master
    ///    （同分支下拉的 `defaultBranchName`）；
    /// 4. 只有一个候选：优先的 remote 上只有一个分支，或者没有 remote、本地只有一个分支；
    /// 5. 其余（候选不止一个）抛 `Unresolved.base`：交给用户选，不猜。
    ///
    /// 默认分支名有远端分支时基准用 `<remote>/<名>`，否则用本地分支。remote 优先 `origin`。
    /// `remoteDefault`：优先的 remote 的 `<remote>/HEAD` 指向的分支（`remoteDefaultBranch`，调用方和列分支一起读好）。
    static func resolveBase(
        _ explicit: String?,
        chosen: String? = nil,
        remotes: [GitRemote],
        branches: [GitBranch],
        remoteDefault: String?,
        lookup: CleanupDefaultBranchLookup? = nil,
        client: GitClient,
        in root: URL
    ) async throws -> ResolvedBase {
        let remote = preferredRemote(remotes)
        var hostingDefault: String?
        if remoteDefault == nil, let lookup, !remotes.isEmpty { hostingDefault = await lookup.defaultBranch(root, remotes) }
        let defaultName = BranchPickerFilter.defaultBranchName(remoteDefault: remoteDefault, hostingDefault: hostingDefault, branches: branches)

        /// 用户给的基准：分支名去掉 remote 前缀（`origin/dev` → `dev`）也算默认分支保护起来。
        func given(_ revision: String, source: BaseSource) -> ResolvedBase {
            var shortName = revision
            if let remote = remotes.first(where: { revision.hasPrefix($0.name + "/") }) {
                shortName = String(revision.dropFirst(remote.name.count + 1))
            } else if !branches.contains(where: { !$0.isRemote && $0.name == revision }) {
                shortName = revision.split(separator: "/").last.map(String.init) ?? revision
            }
            let protected = [shortName] + (defaultName.map { $0 == shortName ? [] : [$0] } ?? [])
            return ResolvedBase(base: revision, defaultBranch: defaultName ?? shortName, source: source, protectedNames: protected)
        }
        if let explicit = explicit?.trimmingCharacters(in: .whitespacesAndNewlines), !explicit.isEmpty {
            return given(explicit, source: .explicit)
        }
        if let chosen = chosen?.trimmingCharacters(in: .whitespacesAndNewlines), !chosen.isEmpty {
            // 下拉里选的是分支名；不在分支里时再认一次修订（以后可能选 tag / 提交），都不是就报出来。
            let known = baseCandidates(branches, remotes: remotes).contains(chosen)
            if !known, (try? await client.resolveCommit(chosen, in: root)) == nil {
                throw Unresolved.base(missingChoice: chosen)
            }
            return given(chosen, source: .chosen)
        }

        func automatic(_ name: String, source: BaseSource) -> ResolvedBase {
            if let remote, branches.contains(where: { $0.refName == "refs/remotes/\(remote.name)/\(name)" }) {
                return ResolvedBase(base: "\(remote.name)/\(name)", defaultBranch: name, source: source)
            }
            return ResolvedBase(base: name, defaultBranch: name, source: source)
        }
        if let defaultName {
            let source: BaseSource = defaultName == remoteDefault ? .remoteHead : defaultName == hostingDefault ? .hosting : .conventional
            return automatic(defaultName, source: source)
        }
        let pool: [GitBranch]
        if let remote {
            pool = branches.filter { $0.kind == .remote(remote.name) }
        } else {
            pool = branches.filter { !$0.isRemote }
        }
        if pool.count == 1, let only = pool.first {
            return automatic(only.name, source: .onlyCandidate)
        }
        throw Unresolved.base(missingChoice: nil)
    }

    /// 优先的 remote 的 `<remote>/HEAD` 指向的分支名；没有 remote、没有 `<remote>/HEAD` 或读不出来时为 `nil`。
    static func remoteDefaultBranch(remotes: [GitRemote], client: GitClient, in root: URL) async -> String? {
        guard let remote = preferredRemote(remotes) else { return nil }
        return try? await client.remoteDefaultBranch(remote: remote.name, in: root)
    }

    /// 优先的 remote：`origin`，没有就第一个。
    static func preferredRemote(_ remotes: [GitRemote]) -> GitRemote? {
        remotes.first { $0.name == "origin" } ?? remotes.first
    }

    /// 基准下拉的候选（顺序见 `CleanupBaseCandidates.order`）。
    static func baseCandidates(_ branches: [GitBranch], remotes: [GitRemote]) -> [String] {
        CleanupBaseCandidates.order(branches, remotes: remotes, defaultName: nil).candidates
    }
}

/// 基准下拉的候选排序：「还没定基准」时用户要从里面挑主分支，所以像主干的排最前面，功能分支（最近有提交的往往是它们）在后。
///
/// 1. 主干组：自动认出的默认分支（有的话），然后约定名 `trunkNames`；同名的远端版本与本地版本挨着，优先的 remote 在前、
///    本地其次、别的 remote 最后。
/// 2. 其余：优先的 remote 的分支 → 本地分支 → 别的 remote 的分支；每组内最近有提交的在前，同时间按名字。
nonisolated enum CleanupBaseCandidates {
    /// 像主干的约定名：默认分支的常用名（同分支下拉）在前，再是长期开发分支的常用名。
    static let trunkNames = BranchPickerFilter.conventionalDefaultNames + ["develop", "dev", "trunk"]

    struct Ordered: Equatable {
        var candidates: [String]
        /// `candidates` 开头属于主干组的个数。
        var trunkCount: Int
    }

    static func order(_ branches: [GitBranch], remotes: [GitRemote], defaultName: String?) -> Ordered {
        let preferred = CleanupScanService.preferredRemote(remotes)?.name
        func group(_ branch: GitBranch) -> Int {
            switch branch.kind {
            case .remote(let name): name == preferred ? 0 : 2
            case .local: 1
            }
        }
        let sorted = branches.sorted { lhs, rhs in
            let (l, r) = (group(lhs), group(rhs))
            if l != r { return l < r }
            let (ld, rd) = (lhs.committerDate ?? .distantPast, rhs.committerDate ?? .distantPast)
            if ld != rd { return ld > rd }
            return lhs.displayName < rhs.displayName
        }
        var seen: Set<String> = []
        var trunk: [String] = []
        var trunkRanks: [String] = []
        for name in [defaultName].compactMap({ $0 }) + trunkNames where !trunkRanks.contains(name) { trunkRanks.append(name) }
        for name in trunkRanks {
            for branch in sorted where branch.name == name && seen.insert(branch.displayName).inserted {
                trunk.append(branch.displayName)
            }
        }
        let rest = sorted.map(\.displayName).filter { seen.insert($0).inserted }
        return Ordered(candidates: trunk + rest, trunkCount: trunk.count)
    }
}

extension GitCommitLanding {
    /// `git cherry` 的 `+` 提交（只有 `.unique` 有）。
    nonisolated var uniqueCommits: [String] {
        if case .unique(let commits, _) = self { return commits }
        return []
    }
}
