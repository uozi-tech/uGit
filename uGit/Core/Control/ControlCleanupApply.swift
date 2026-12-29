import Foundation
import GitKit
import UControlKit

// `cleanup-apply` / `cleanup-log` / `cleanup-undo`（docs/branch-cleanup.md §5）。字段名随 ugitctl 与技能文档发版。

nonisolated struct ControlCleanupSelection: Codable, Sendable, Equatable {
    /// 项所在的仓库：`cleanup-scan` 结果里的 `repositories[].path`（或别名、仓库里的子目录）；缺省用请求的 `repository`。
    var repository: String?
    /// 扫描时的基准（`repositories[].base`）：`token` 里含基准的 sha，复核要用同一个基准。缺省同扫描的默认规则。
    var base: String?
    var id: String
    var token: String
}

nonisolated struct ControlCleanupResult: Codable, Sendable, Equatable {
    var repository: String
    var id: String
    var kind: String
    var name: String
    /// `deleted` / `restored` / `stale` / `missing` / `refused` / `unsupported` / `failed` / `skipped`。
    var status: String
    var message: String?
    var sha: String?
    /// 归档目录（工作树）或 bundle 文件（孤儿分支）。
    var archive: String?
    /// 清理记录 id：`cleanup undo <id>` 恢复分支。
    var logEntry: String?
}

nonisolated struct ControlCleanupApplyResult: Codable, Sendable, Equatable {
    /// `applied`（执行了，逐项看 `results`）/ `rejected` / `withdrawn`（超时或断开）/ `nothing`（复核后没有能清的项）。
    var decision: String
    /// 经过了审阅面板；`false` = 全是「可清理」项且设置里允许免确认。
    var reviewed: Bool
    var results: [ControlCleanupResult]
}

nonisolated struct ControlCleanupLogEntry: Codable, Sendable, Equatable {
    var id: String
    var date: String
    var repository: String
    var repositoryTitle: String
    var kind: String
    var name: String
    var sha: String?
    var branch: String?
    var verdict: String
    var reasons: [String]
    var archive: String?
    var restoredAt: String?
}

extension ControlHandler {
    /// 已管理的仓库，且不是只读。
    private func writableRepository(_ reference: String?, _ dependencies: Dependencies) throws(ControlFailure) -> ManagedRepositoryResolver.Candidate {
        let candidates = dependencies.library.items.map {
            ManagedRepositoryResolver.Candidate(path: $0.path, name: $0.name, alias: $0.alias)
        }
        let repository = try ManagedRepositoryResolver.resolve(reference, in: candidates)
        if dependencies.access.isReadOnly(repository.path) {
            throw ControlFailure(code: ControlProtocol.repositoryReadOnlyCode,
                                 message: "\(repository.path) 处于只读模式：请在 uGit 助手面板中关闭「只读」后重试")
        }
        return repository
    }

    private func cleanupInUse(_ request: ControlRequest, _ dependencies: Dependencies) -> [String] {
        var inUse = dependencies.openRepositories()
        if let cwd = request.cwd, cwd.hasPrefix("/") { inUse.append(cwd) }
        return inUse
    }

    // MARK: - cleanup-apply

    private struct ApplyGroup {
        var target: CleanupScanService.Target
        var base: String?
        var selections: [CleanupExecutor.Selection] = []
        var report: CleanupScanService.Report?
        var actionable: [CleanupExecutor.Planned] = []
    }

    func cleanupApply(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> ControlResponse {
        guard let selections = request.cleanupItems, !selections.isEmpty else {
            throw ControlFailure(code: ControlFailureCode.invalidRequest,
                                 message: "缺少要清理的项：cleanup apply <id>@<token>，或 --from <cleanup scan 的 JSON 结果>")
        }
        if let pending = dependencies.cleanups?.pending, !pending.isEmpty {
            throw ControlFailure(code: "cleanup_pending", message: "已有一个等待用户确认的清理审阅，请等待其结束")
        }

        // 按仓库分组（同一仓库的工作树合成一组，从主工作树扫）。
        var groups: [ApplyGroup] = []
        for selection in selections {
            let repository = try writableRepository(selection.repository ?? request.repository, dependencies)
            guard let target = CleanupScanService.targets(forManagedPath: repository.path, in: dependencies.library.items).first else { continue }
            let index = groups.firstIndex { RepositoryAccess.normalized($0.target.path) == RepositoryAccess.normalized(target.path) }
                ?? { groups.append(ApplyGroup(target: target, base: selection.base ?? request.base)); return groups.count - 1 }()
            groups[index].selections.append(CleanupExecutor.Selection(id: selection.id, token: selection.token))
        }

        let client = dependencies.environment.client
        let inUse = cleanupInUse(request, dependencies)
        var results: [ControlCleanupResult] = []
        // 这次请求里两次复核共用的落地结论缓存（等用户确认之后再扫一次，没动过的分支不再跑 cherry / merge-tree）。
        let cache = GitCleanupScanCache()

        // 复核：重扫，对不上 token 的、保留的、找不到的直接给结果。
        for index in groups.indices {
            let group = groups[index]
            let includeRemote = group.selections.contains { $0.id.hasPrefix("branch:refs/remotes/") }
            var options = CleanupScanService.Options(base: group.base, includeRemoteBranches: includeRemote, inUsePaths: inUse)
            options.baseOverrides = CleanupBaseChoices.shared.all
            options.cache = cache
            let report = await CleanupScanService.scan(group.target, options: options, client: client, fetch: CleanupScanService.noFetch,
                                                       progress: { ControlActivity.touch() })
            groups[index].report = report
            // 执行前的那次复核用这次实际用的基准（没带 base 时是自动定的 / 窗口里选的），不再各自重新定。
            if let base = report.scan?.base { groups[index].base = base }
            guard let scan = report.scan else {
                results += group.selections.map {
                    ControlCleanupResult(repository: group.target.path, id: $0.id, kind: "unknown", name: $0.id, status: "failed",
                                         message: report.failure)
                }
                continue
            }
            let plan = CleanupExecutor.plan(group.selections, scan: scan)
            groups[index].actionable = plan.actionable
            results += plan.results.map { Self.wire($0, repository: group.target.path) }
        }

        let actionable = groups.flatMap { group in group.actionable.map { (group, $0) } }
        guard !actionable.isEmpty else {
            var response = ControlResponse.success(id: request.id, message: "复核后没有能清理的项", code: "nothing")
            response.cleanupApply = ControlCleanupApplyResult(decision: "nothing", reviewed: false, results: results)
            return response
        }

        // 审阅：全是「可清理」且设置允许、调用方也没要求审阅时免确认，否则在 uGit 里等用户勾选。
        var approved: Set<String>?
        var reviewed = false
        /// 经过面板时它的 id：执行进度与结果显示在同一个面板里。
        var reviewPanel: UUID?
        let allSafe = actionable.allSatisfy { $0.1.verdict == .safe }
        if request.requireReview == true || !(allSafe && dependencies.cleanupAutoApplySafe()) {
            guard let center = dependencies.cleanups else {
                throw ControlFailure(code: "cleanup_unavailable", message: "uGit 现在无法显示清理审阅")
            }
            let items = actionable.map { group, planned in
                CleanupCenter.Item(repositoryPath: group.target.path, repositoryTitle: group.target.title,
                                   item: Self.panelItem(planned, subjects: group.report?.subjects ?? [:]))
            }
            let seconds = min(max(request.timeout ?? 900, 1), 3600)
            let panelRequest = CleanupCenter.Request(id: UUID(), items: items, createdAt: Date())
            let outcome = await center.submit(panelRequest, timeout: .seconds(seconds))
            reviewed = true
            switch outcome {
            case .approved(let keys):
                approved = keys
                reviewPanel = panelRequest.id
            case .rejected, .withdrawn:
                let message = outcome == .rejected ? "用户取消了清理" : "用户未在 \(seconds) 秒内确认"
                results += actionable.map { group, planned in
                    Self.wire(CleanupExecutor.result(for: planned, status: .skipped, message: message), repository: group.target.path)
                }
                let decision = outcome == .rejected ? "rejected" : "withdrawn"
                var response = ControlResponse.failure(
                    id: request.id, code: outcome == .rejected ? "cleanup_rejected" : "cleanup_timeout",
                    message: "\(message)，没有删除任何内容")
                response.cleanupApply = ControlCleanupApplyResult(decision: decision, reviewed: true, results: results)
                return response
            }
        }

        // 执行：每个仓库执行前再重扫复核一次（等用户确认的这段时间里可能又变了）。几个仓库同时执行（同窗口，
        // `CleanupExecutor.applyAll`）；客户端断开（Ctrl-C）时请求的 Task 被取消，执行停在下一个安全点，没开始的记 `cancelled`。
        var skipped: [[ControlCleanupResult]] = []
        var jobs: [CleanupExecutor.Job] = []
        var jobGroups: [Int] = []
        for (index, group) in groups.enumerated() {
            let chosen = group.actionable.filter { planned in
                approved.map { $0.contains(CleanupCenter.Item.key(repository: group.target.path, item: planned.id)) } ?? true
            }
            skipped.append(group.actionable.filter { !chosen.contains($0) }.map {
                Self.wire(CleanupExecutor.result(for: $0, status: .skipped, message: "审阅时没有勾选"), repository: group.target.path)
            })
            guard !chosen.isEmpty else { continue }
            jobs.append(CleanupExecutor.Job(selections: chosen.map { CleanupExecutor.Selection(id: $0.id, token: $0.token) },
                                            target: group.target, base: group.base))
            jobGroups.append(index)
        }
        let center = dependencies.cleanups
        let cancellation = CleanupExecutor.Cancellation()
        let registration = center?.register(cancellation)
        defer { if let registration { center?.unregister(registration) } }
        let paths = jobs.map(\.target.path)
        let targets = jobs.map(\.target)
        let panel = reviewPanel
        if let panel { center?.beginApplying(panel, total: jobs.reduce(0) { $0 + $1.selections.count }, cancellation: cancellation) }
        let library = dependencies.library
        let executed = await CleanupExecutor.applyAll(
            jobs, inUsePaths: cleanupInUse(request, dependencies), client: client, store: dependencies.cleanupStore,
            network: .credentials(dependencies.credentials, client: client), cache: cache, cancellation: cancellation,
            progress: { job, event in
                ControlActivity.touch()
                if let panel { await center?.record(panel, repository: targets[job], event: event) }
            },
            run: { job, title, work in
                if let center { return try await center.run(repositoryPath: paths[job], title: title, work) }
                return await work()
            },
            finished: { job, results in
                library.forgetDeletedWorktrees(results)
                if let panel { center?.repositoryDone(panel, repository: targets[job]) }
            }
        )
        // 面板里列出的项（勾选的执行结果 + 没勾选的），汇总给面板的「已完成」。
        var panelResults: [ControlCleanupResult] = []
        for (index, group) in groups.enumerated() {
            var groupResults = skipped[index]
            if let job = jobGroups.firstIndex(of: index) {
                groupResults += executed[job].map { Self.wire($0, repository: group.target.path) }
            }
            results += groupResults
            panelResults += groupResults
        }
        if let panel { center?.complete(panel, results: panelResults) }

        let deleted = results.filter { $0.status == "deleted" }
        let branches = deleted.filter { $0.kind == "branch" }.count
        var message = "已清理 \(deleted.count) 项（分支 \(branches)、工作树 \(deleted.count - branches)）"
        let others = results.count - deleted.count
        if others > 0 { message += "，\(others) 项未清理（见 results）" }
        var response = ControlResponse.success(id: request.id, message: message, code: "applied")
        response.cleanupApply = ControlCleanupApplyResult(decision: "applied", reviewed: reviewed, results: results)
        return response
    }

    /// 面板里显示的一项：与 `cleanup-scan` 返回的同一份结构。
    private static func panelItem(_ planned: CleanupExecutor.Planned, subjects: [String: String]) -> ControlCleanupItem {
        switch planned {
        case .branch(let item): ControlCleanup.snapshot(item, subjects: subjects)
        case .worktree(let item): ControlCleanup.snapshot(item, subjects: subjects)
        case .directory(let item): ControlCleanup.snapshot(item)
        }
    }

    private static func wire(_ result: CleanupExecutor.Result, repository: String) -> ControlCleanupResult {
        ControlCleanupResult(repository: repository, id: result.id, kind: result.kind, name: result.name, status: result.status.rawValue,
                             message: result.message, sha: result.sha, archive: result.archive, logEntry: result.logEntry)
    }

    // MARK: - cleanup-log

    func cleanupLog(_ request: ControlRequest, _ dependencies: Dependencies) throws -> ControlResponse {
        guard let store = dependencies.cleanupStore else {
            throw ControlFailure(code: "cleanup_unavailable", message: "找不到清理记录的位置（Application Support）")
        }
        var entries = store.entries()
        if request.repository != nil {
            let candidates = dependencies.library.items.map {
                ManagedRepositoryResolver.Candidate(path: $0.path, name: $0.name, alias: $0.alias)
            }
            let repository = try ManagedRepositoryResolver.resolve(request.repository, in: candidates)
            let paths = Set(CleanupScanService.targets(forManagedPath: repository.path, in: dependencies.library.items).map { RepositoryAccess.normalized($0.path) })
            entries = entries.filter { paths.contains(RepositoryAccess.normalized($0.repository)) }
        }
        let limit = max(request.limit ?? 50, 1)
        let formatter = ISO8601DateFormatter()
        var response = ControlResponse.success(id: request.id, message: "共 \(entries.count) 条清理记录")
        response.cleanupLog = entries.prefix(limit).map {
            ControlCleanupLogEntry(id: $0.id, date: formatter.string(from: $0.date), repository: $0.repository,
                                   repositoryTitle: $0.repositoryTitle, kind: $0.kind, name: $0.name, sha: $0.sha, branch: $0.branch,
                                   verdict: $0.verdict, reasons: $0.reasons, archive: $0.archive,
                                   restoredAt: $0.restoredAt.map { formatter.string(from: $0) })
        }
        return response
    }

    // MARK: - cleanup-undo

    func cleanupUndo(_ request: ControlRequest, _ dependencies: Dependencies) async throws -> ControlResponse {
        guard let ids = request.entries, !ids.isEmpty else {
            throw ControlFailure(code: ControlFailureCode.invalidRequest, message: "缺少清理记录 id：cleanup undo <id>（见 cleanup log）")
        }
        guard let store = dependencies.cleanupStore else {
            throw ControlFailure(code: "cleanup_unavailable", message: "找不到清理记录的位置（Application Support）")
        }
        let entries = Dictionary(store.entries().map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let client = dependencies.environment.client
        var results: [ControlCleanupResult] = []
        for id in ids {
            guard let entry = entries[id] else {
                results.append(ControlCleanupResult(repository: "", id: id, kind: "unknown", name: id, status: "missing",
                                                    message: "没有这条清理记录"))
                continue
            }
            var result = ControlCleanupResult(repository: entry.repository, id: id, kind: entry.kind, name: entry.name,
                                              status: "refused", sha: entry.sha, archive: entry.archive, logEntry: id)
            if entry.kind == "branch" || entry.kind == "remote_branch" {
                do {
                    _ = try writableRepository(entry.repository, dependencies)
                } catch {
                    result.message = error.message
                    results.append(result)
                    continue
                }
            }
            let outcome = await CleanupExecutor.restore(entry, client: client, store: store,
                                                        network: .credentials(dependencies.credentials, client: client)) { title, work in
                if let center = dependencies.cleanups {
                    try await center.run(repositoryPath: entry.repository, title: title, work)
                } else {
                    try await work()
                }
            }
            result.status = outcome.status
            result.message = outcome.message
            results.append(result)
        }
        let restored = results.filter { $0.status == "restored" }.count
        var response = ControlResponse.success(id: request.id, message: "已恢复 \(restored) / \(results.count) 项")
        response.cleanupApply = ControlCleanupApplyResult(decision: "applied", reviewed: false, results: results)
        return response
    }
}
