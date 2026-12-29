import Foundation
import GitKit
import XCTest
@testable import uGit

/// 清理扫描在**真实仓库库**上的读数（先量后改，docs/branch-cleanup.md §2.4）。默认跳过：设了
/// `UGIT_CLEANUP_PERF_REPOS=<列表文件>`（每行一个仓库路径，`xcodebuild` 传 `TEST_RUNNER_UGIT_CLEANUP_PERF_REPOS`）才跑。
///
/// 走窗口的同一条路径：`CleanupScanService.targets(for:)` 去重 → `scanAll`（默认选项：不 fetch、不含远端分支、
/// 不查托管平台）→ 每个仓库到了建分区（`CleanupModel.section`）并在后台量占用（`CleanupSizes.measure`，同窗口）。
/// 只读：不 fetch、不改引用 / index / 工作区（`merge-tree` 照常往对象库写不可达对象，同真实扫描）。
///
/// 输出（`UGIT_CLEANUP_PERF_OUT`，默认临时目录）：
/// - `runs.json`：每一轮的墙钟、第一个仓库到达的时间、每个仓库的排队 / 开始 / 结束时刻、子进程 CPU；
/// - `results-<标签>.json`：每个仓库的 `ControlCleanup.snapshot` + 完整扫描结果的描述 + 占用（前后对比结果一致用）；
/// - `trace-*.log`：经计数 git 跑的那两轮，每个 git 子进程的开始 / 结束时刻、目录、参数（分析脚本按仓库、按阶段汇总）。
///
/// 其余环境变量：`UGIT_CLEANUP_PERF_RUNS`（冷 / 热各几轮，默认 3）、`UGIT_CLEANUP_PERF_CONCURRENCY`（逗号分隔的仓库并行数，
/// 每种各跑一组冷 / 热）、`UGIT_CLEANUP_PERF_GIT`（默认同 App：Homebrew git
/// 优先）、`UGIT_CLEANUP_PERF_LABEL`（结果文件的标签，默认 `run`）、`UGIT_CLEANUP_PERF_TRACE=0` 不跑计数那两轮。
nonisolated final class CleanupLibraryScanProbe: XCTestCase {
    private struct RepositoryTiming: Codable {
        var title: String
        var path: String
        var started: Double
        var finished: Double
        var items: Int
        var branches: Int
        var worktrees: Int
        var failure: String?
    }

    private struct RunRecord: Codable {
        var kind: String
        var wall: Double
        var firstResult: Double
        var sizesDone: Double?
        var sizeCount: Int?
        var childUser: Double
        var childSystem: Double
        var selfUser: Double
        var selfSystem: Double
        var cacheHits: Int?
        var cacheMisses: Int?
        var epochStart: Double
        var repositories: [RepositoryTiming]
    }

    private struct ResultRecord: Codable {
        var path: String
        var snapshot: ControlCleanupRepository
        var detail: String
        var sizes: [String: Int64]
    }

    /// 线程安全的小记录器（事件回调在主线程，占用在后台）。
    private final class Recorder: @unchecked Sendable {
        private let lock = NSLock()
        private var started: [Int: Double] = [:]
        private var finished: [Int: Double] = [:]
        private var reports: [Int: CleanupScanService.Report] = [:]
        private var sizes: [String: Int64] = [:]
        private var sizeTasks: [Task<Void, Never>] = []
        private var sizeCount = 0
        private var lastSize: Double = 0
        let origin: ContinuousClock.Instant

        init(origin: ContinuousClock.Instant) { self.origin = origin }

        func now() -> Double { (ContinuousClock.now - origin).seconds }

        func start(_ index: Int) { lock.withLock { started[index] = now() } }
        func finish(_ index: Int, _ report: CleanupScanService.Report) {
            lock.withLock {
                finished[index] = now()
                reports[index] = report
            }
        }
        func addSizeTask(_ task: Task<Void, Never>, count: Int) { lock.withLock { sizeTasks.append(task); sizeCount += count } }
        func size(_ path: String, _ value: Int64?) {
            lock.withLock {
                if let value { sizes[path] = value }
                lastSize = now()
            }
        }
        var snapshot: (started: [Int: Double], finished: [Int: Double], reports: [Int: CleanupScanService.Report]) {
            lock.withLock { (started, finished, reports) }
        }
        var sizeState: (tasks: [Task<Void, Never>], count: Int, values: [String: Int64], last: Double) {
            lock.withLock { (sizeTasks, sizeCount, sizes, lastSize) }
        }
    }

    private static func rusage(_ who: Int32) -> (user: Double, system: Double) {
        var usage = Darwin.rusage()
        getrusage(who, &usage)
        func seconds(_ time: timeval) -> Double { Double(time.tv_sec) + Double(time.tv_usec) / 1_000_000 }
        return (seconds(usage.ru_utime), seconds(usage.ru_stime))
    }

    /// 包一层 git：每个子进程记开始 / 结束时刻（epoch 秒）、所在目录（解析过符号链接）、参数。
    private static func makeTracingGit(real: String, script: URL, log: URL) throws {
        let body = """
            #!/bin/zsh -f
            zmodload zsh/datetime
            here=${${:-.}:A}
            t0=$EPOCHREALTIME
            '\(real)' "$@"
            code=$?
            printf 'C\\t%s\\t%s\\t%s\\t%s\\t%s\\t%s\\n' $$ $t0 $EPOCHREALTIME $code "$here" "$*" >> '\(log.path)'
            exit $code
            """
        try Data(body.utf8).write(to: script)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
        try Data().write(to: log)
    }

    func testRealLibraryScan() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let listPath = environment["UGIT_CLEANUP_PERF_REPOS"], !listPath.isEmpty else {
            throw XCTSkip("设 TEST_RUNNER_UGIT_CLEANUP_PERF_REPOS=<仓库列表文件> 才跑（只读，不 fetch）")
        }
        let output = URL(fileURLWithPath: environment["UGIT_CLEANUP_PERF_OUT"] ?? NSTemporaryDirectory(), isDirectory: true)
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
        let runs = Int(environment["UGIT_CLEANUP_PERF_RUNS"] ?? "") ?? 3
        let label = environment["UGIT_CLEANUP_PERF_LABEL"] ?? "run"
        let tracing = environment["UGIT_CLEANUP_PERF_TRACE"] != "0"
        let gitPath = environment["UGIT_CLEANUP_PERF_GIT"]
            ?? GitExecutableLocator.homebrewLocations.first { FileManager.default.isExecutableFile(atPath: $0) }
            ?? GitExecutableLocator.systemGit
        var runnerEnvironment: [String: String] = [:]
        if let shellPath = environment["UGIT_CLEANUP_PERF_PATH"] { runnerEnvironment["PATH"] = shellPath }
        let client = GitClient(runner: GitRunner(executableURL: URL(fileURLWithPath: gitPath), environment: runnerEnvironment))

        // 仓库列表 → 已管理条目（同 RepositoryLibrary 的检查）→ 扫描对象（按公共 git 目录去重）。
        let paths = try String(contentsOfFile: listPath, encoding: .utf8)
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        var items: [RepositoryListItem] = []
        for (index, path) in paths.enumerated() {
            let layout = try? await client.layout(of: URL(fileURLWithPath: path, isDirectory: true))
            items.append(RepositoryListItem(
                path: path, alias: nil, lastOpenedAt: nil, sortOrder: index, remoteURL: nil,
                gitDirectory: layout?.gitDirectory.path, commonDirectory: layout?.commonDirectory.path
            ))
        }
        let targets = CleanupScanService.targets(for: items)
        print("[cleanup-library] \(paths.count) 个条目 → \(targets.count) 个扫描对象；git \(gitPath)；核数 \(ProcessInfo.processInfo.activeProcessorCount)，"
              + "仓库并行 \(CleanupScanService.concurrency)，仓库内并行 \(GitKit.GitCleanupScanner.defaultConcurrency)")

        // 没有 `<remote>/HEAD`、有 remote 的仓库：窗口里会去托管平台查默认分支（联网，这里不查，只数）。
        var hostingLookups: [String] = []
        for target in targets {
            let root = URL(fileURLWithPath: target.path, isDirectory: true)
            guard let remotes = try? await client.remotes(in: root), let remote = CleanupScanService.preferredRemote(remotes) else { continue }
            if (try? await client.remoteDefaultBranch(remote: remote.name, in: root)) == nil { hostingLookups.append(target.title) }
        }
        print("[cleanup-library] 会查托管平台默认分支的仓库（没有 <remote>/HEAD）：\(hostingLookups.count) 个 \(hostingLookups)")

        var records: [RunRecord] = []

        @Sendable func scanRound(_ kind: String, client: GitClient, cache: GitCleanupScanCache?, sizes: Bool,
                                 concurrency: Int = CleanupScanService.concurrency) async -> (RunRecord, Recorder) {
            let options = CleanupScanService.Options(fetch: false, includeRemoteBranches: false, inUsePaths: [], cache: cache)
            let childBefore = Self.rusage(RUSAGE_CHILDREN)
            let selfBefore = Self.rusage(RUSAGE_SELF)
            let epochStart = Date().timeIntervalSince1970
            let recorder = Recorder(origin: .now)
            _ = await CleanupScanService.scanAll(targets, options: options, client: client, fetch: CleanupScanService.noFetch,
                                                 concurrency: concurrency, onEvent: { event in
                switch event {
                case .started(let index):
                    recorder.start(index)
                case .finished(let index, let report):
                    recorder.finish(index, report)
                    guard sizes else { return }
                    // 同窗口的 `measureSizes`：能清的工作树 / 目录，到了就在后台量（每个仓库 2 路）。
                    let measurable = await MainActor.run {
                        CleanupModel.section(for: report, chosenBase: nil).rows.filter(CleanupModel.isMeasurable).compactMap(\.item.path)
                    }
                    guard !measurable.isEmpty else { return }
                    let task = Task.detached {
                        await CleanupSizes.measure(measurable) { path, size in recorder.size(path, size) }
                    }
                    recorder.addSizeTask(task, count: measurable.count)
                }
            })
            let wall = recorder.now()
            var sizesDone: Double?
            var sizeCount: Int?
            if sizes {
                let state = recorder.sizeState
                for task in state.tasks { await task.value }
                sizeCount = state.count
                sizesDone = recorder.sizeState.last
            }
            let childAfter = Self.rusage(RUSAGE_CHILDREN)
            let selfAfter = Self.rusage(RUSAGE_SELF)
            let state = recorder.snapshot
            let repositories = targets.indices.map { index in
                let report = state.reports[index]
                return RepositoryTiming(
                    title: targets[index].title, path: targets[index].path,
                    started: state.started[index] ?? -1, finished: state.finished[index] ?? -1,
                    items: report.map { ControlCleanup.snapshot($0).items.count } ?? 0,
                    branches: report?.scan?.branches.count ?? 0, worktrees: report?.scan?.worktrees.count ?? 0,
                    failure: report?.failure
                )
            }
            let record = RunRecord(
                kind: kind, wall: wall, firstResult: state.finished.values.min() ?? wall,
                sizesDone: sizesDone, sizeCount: sizeCount,
                childUser: childAfter.user - childBefore.user, childSystem: childAfter.system - childBefore.system,
                selfUser: selfAfter.user - selfBefore.user, selfSystem: selfAfter.system - selfBefore.system,
                cacheHits: cache?.statistics.hits, cacheMisses: cache?.statistics.misses,
                epochStart: epochStart, repositories: repositories
            )
            print(String(format: "[cleanup-library] %@：墙钟 %.2f s，第一个仓库 %.2f s，子进程 CPU %.2f s（用户 %.2f + 系统 %.2f），本进程 CPU %.2f s%@",
                         kind, wall, record.firstResult, record.childUser + record.childSystem, record.childUser, record.childSystem,
                         record.selfUser + record.selfSystem,
                         sizesDone.map { String(format: "，占用量完 %.2f s（%d 个目录）", $0, sizeCount ?? 0) } ?? ""))
            return (record, recorder)
        }

        // 1. 窗口那样的首次扫描（冷缓存 + 到达即量占用），结果存下来做前后对比。
        let firstCache = GitCleanupScanCache()
        let (first, firstRecorder) = await scanRound("window-cold", client: client, cache: firstCache, sizes: true)
        records.append(first)
        let state = firstRecorder.snapshot
        let sizeValues = firstRecorder.sizeState.values
        var results: [ResultRecord] = []
        for index in targets.indices {
            guard let report = state.reports[index] else { continue }
            let snapshot = ControlCleanup.snapshot(report)
            let paths = Set(snapshot.items.compactMap(\.path))
            results.append(ResultRecord(
                path: targets[index].path, snapshot: snapshot,
                detail: String(describing: report.scan) + "\n" + String(describing: report.subjects.sorted { $0.key < $1.key }),
                sizes: sizeValues.filter { paths.contains($0.key) }
            ))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(results).write(to: output.appendingPathComponent("results-\(label).json"))
        records.append((await scanRound("window-warm", client: client, cache: firstCache, sizes: false)).0)

        // 2. 冷 / 热各 `runs` 轮（不量占用，只看扫描本身）；`UGIT_CLEANUP_PERF_CONCURRENCY=4,8` 时每种仓库并行数各跑一组
        //    （默认只跑 `CleanupScanService.concurrency`，轮次名不带后缀）。
        let sweep = (environment["UGIT_CLEANUP_PERF_CONCURRENCY"] ?? "").split(separator: ",").compactMap { Int($0) }
        //    几种并行数轮流跑（不是一种跑完再跑下一种），机器负载变化时各组受的影响差不多。
        for round in 1...max(1, runs) {
            for value in sweep.isEmpty ? [CleanupScanService.concurrency] : sweep {
                let suffix = sweep.isEmpty ? "" : "-c\(value)"
                let cache = GitCleanupScanCache()
                records.append((await scanRound("cold\(suffix)-\(round)", client: client, cache: cache, sizes: false, concurrency: value)).0)
                records.append((await scanRound("warm\(suffix)-\(round)", client: client, cache: cache, sizes: false, concurrency: value)).0)
            }
        }

        // 3. 只量占用（不和扫描抢）：窗口里要量的那些目录单独量一遍的墙钟。
        let measurable = results.flatMap { result in
            result.snapshot.items.filter { ($0.kind == "worktree" || $0.kind == "directory") && $0.verdict != "keep" && $0.path != nil }.compactMap(\.path)
        }
        let sizeClock = ContinuousClock.now
        _ = await CleanupSizes.measure(measurable)
        print(String(format: "[cleanup-library] 单独量占用：%d 个目录 %.2f s", measurable.count, (ContinuousClock.now - sizeClock).seconds))

        // 4. 计数 git 的冷 / 热两轮（子进程逐个记时刻与参数；包一层 zsh 有固定开销，只看次数与占比）。
        if tracing {
            let script = output.appendingPathComponent("tracing-git")
            let coldLog = output.appendingPathComponent("trace-\(label)-cold.log")
            try Self.makeTracingGit(real: gitPath, script: script, log: coldLog)
            let traced = GitClient(runner: GitRunner(executableURL: script, environment: runnerEnvironment))
            let cache = GitCleanupScanCache()
            records.append((await scanRound("traced-cold", client: traced, cache: cache, sizes: false)).0)
            let warmLog = output.appendingPathComponent("trace-\(label)-warm.log")
            try Self.makeTracingGit(real: gitPath, script: script, log: warmLog)
            records.append((await scanRound("traced-warm", client: traced, cache: cache, sizes: false)).0)
        }

        try encoder.encode(records).write(to: output.appendingPathComponent("runs-\(label).json"))
        print("[cleanup-library] 输出在 \(output.path)")
    }
}

private extension Duration {
    nonisolated var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
