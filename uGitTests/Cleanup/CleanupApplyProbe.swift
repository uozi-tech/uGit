import Foundation
import GitKit
import Synchronization
import XCTest
@testable import uGit

/// 执行清理（`CleanupExecutor`）的成本读数（先量后改，docs/branch-cleanup.md §3.1）。默认跳过：设了
/// `UGIT_CLEANUP_APPLY_PERF=1`（`xcodebuild` 传 `TEST_RUNNER_UGIT_CLEANUP_APPLY_PERF=1`）才跑。
///
/// 夹具照用户的真实情形：`UGIT_CLEANUP_APPLY_REPOS` 个仓库（默认 6），每个仓库有
/// `…_LOCAL` 个已合并的本地分支（默认 40）、`…_REMOTE` 个已合并的远端分支（默认 25，远端是本地裸仓库，推送是真的、不联网）、
/// `…_WORKTREES` 个工作树（默认 3，各带一个 `node_modules/` 忽略目录，`…_FILES` 个小文件，默认 2000）。
/// 全部勾上（可清理）后执行；每种配置在新建的同一份夹具上跑：
///
/// - 改前：逐项删、逐个仓库、复核不带落地结论缓存（`Tuning.serial`）；
/// - 批量：本地分支一批一条 `branch -D`、远端分支 20 个一条 `push`，仍逐个仓库；
/// - 批量 + 并行 + 缓存：再加仓库并行（同扫描）与复核用扫描时的缓存（`Tuning.standard`，窗口现在的写法）。
///
/// 远端的「网络」：`…_LATENCY`（秒，逗号分隔，默认 `0,0.3`）让远端每次推送先等这么久（`remote.origin.receivepack`
/// 前加 `sleep`），近似一次 SSH / HTTPS 握手。读数：墙钟、每个阶段的累计时间（按进度事件切：复核 / 工作树 / prune /
/// 本地分支 / 远端分支）、git 子进程数（经记时刻的包装脚本另跑一遍，只看次数）。最后用窗口的模型（`CleanupModel.apply`）
/// 跑一遍，读进度合并上屏的次数。输出打印在测试日志里（`[cleanup-apply]` 开头）。
nonisolated final class CleanupApplyProbe: XCTestCase {
    private struct Shape {
        var repositories: Int
        var local: Int
        var remote: Int
        var worktrees: Int
        var files: Int
        var latencies: [Double]

        static func fromEnvironment() -> Shape {
            let environment = ProcessInfo.processInfo.environment
            func value(_ key: String, _ fallback: Int) -> Int { Int(environment["UGIT_CLEANUP_APPLY_\(key)"] ?? "") ?? fallback }
            let latencies = (environment["UGIT_CLEANUP_APPLY_LATENCY"] ?? "0,0.3").split(separator: ",").compactMap { Double($0) }
            return Shape(repositories: value("REPOS", 6), local: value("LOCAL", 40), remote: value("REMOTE", 25),
                         worktrees: value("WORKTREES", 3), files: value("FILES", 2000), latencies: latencies)
        }
    }

    private struct Configuration {
        var label: String
        var tuning: CleanupExecutor.Tuning
        var cache: Bool
    }

    private static let configurations = [
        Configuration(label: "改前（逐项、逐个仓库）", tuning: .serial, cache: false),
        Configuration(label: "批量", tuning: CleanupExecutor.Tuning(repositoryConcurrency: 1), cache: false),
        Configuration(label: "批量 + 并行 + 缓存", tuning: .standard, cache: true),
    ]

    @MainActor
    private func makeFixture(_ fixture: UIFixture, shape: Shape, latency: Double, cache: GitCleanupScanCache) async throws -> [CleanupExecutor.Job] {
        var repositories: [URL] = []
        for index in 0..<shape.repositories {
            let name = String(format: "repo-%02d", index)
            let repo = try await fixture.makeRepository(name)
            try await fixture.commit(["README.md": "\(name)\n", ".gitignore": "node_modules/\n"], message: "init", in: repo)
            let bare = fixture.scratch.appendingPathComponent("\(name)-origin.git", isDirectory: true)
            try await fixture.git("init", "--quiet", "--bare", "--initial-branch=main", bare.path, in: repo)
            try await fixture.git("remote", "add", "origin", bare.path, in: repo)
            // 远端分支：一条 push 建全部（都指向 main，都是「已合并」）。
            let refspecs = ["main:refs/heads/main"] + (0..<shape.remote).map { String(format: "main:refs/heads/remote/topic-%03d", $0) }
            _ = try await fixture.environment.runner.run(["push", "--quiet", "origin"] + refspecs, in: repo)
            try await fixture.git("fetch", "--quiet", "origin", in: repo)
            try await fixture.git("remote", "set-head", "origin", "main", in: repo)
            if latency > 0 {
                try await fixture.git("config", "remote.origin.receivepack", "sleep \(latency); git-receive-pack", in: repo)
            }
            // 本地分支：一条 update-ref --stdin 建全部。
            let head = try await fixture.git("rev-parse", "HEAD", in: repo)
            let stdin = (0..<shape.local).map { String(format: "create refs/heads/local/topic-%03d \(head)\n", $0) }.joined()
            _ = try await fixture.environment.runner.run(["update-ref", "--stdin"], in: repo,
                                                         options: GitRunOptions(standardInput: Data(stdin.utf8)))
            for worktree in 0..<shape.worktrees {
                let path = fixture.scratch.appendingPathComponent("\(name)-wt-\(worktree)", isDirectory: true)
                try await fixture.git("worktree", "add", "--quiet", "-b", "wt/\(worktree)", path.path, "main", in: repo)
                let modules = path.appendingPathComponent("node_modules", isDirectory: true)
                for file in 0..<shape.files {
                    let directory = modules.appendingPathComponent("pkg-\(file / 50)", isDirectory: true)
                    if file % 50 == 0 { try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true) }
                    try Data("module.exports = \(file)\n".utf8).write(to: directory.appendingPathComponent("index-\(file).js"))
                }
            }
            repositories.append(repo)
        }
        _ = await fixture.library.add(repositories)

        // 同窗口：扫描（含远端分支），可清理的默认勾上。扫描用的缓存交给执行前的复核（「缓存」那一档）。
        var jobs: [CleanupExecutor.Job] = []
        var options = CleanupScanService.Options(includeRemoteBranches: true)
        options.cache = cache
        for target in CleanupScanService.targets(for: fixture.library.items) {
            let report = await CleanupScanService.scan(target, options: options, client: fixture.environment.client,
                                                       fetch: CleanupScanService.noFetch)
            let snapshot = ControlCleanup.snapshot(report)
            let safe = snapshot.items.filter { $0.verdict == "safe" }
            jobs.append(CleanupExecutor.Job(selections: safe.map { .init(id: $0.id, token: $0.token) }, target: target, base: snapshot.base))
        }
        return jobs
    }

    /// 记时刻的 git：每次调用一行「开始 结束 子命令」。
    private static func makeTracingGit(real: String, script: URL, log: URL) throws {
        let text = """
        #!/bin/zsh
        zmodload zsh/datetime
        start=$EPOCHREALTIME
        '\(real)' "$@"
        code=$?
        print -r -- "$start $EPOCHREALTIME $1" >> '\(log.path)'
        exit $code

        """
        try text.write(to: script, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: script.path)
    }

    private static func summarizeTrace(_ log: URL) -> String {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return "（没有记录）" }
        var count: [String: Int] = [:]
        for line in text.split(separator: "\n") {
            let parts = line.split(separator: " ")
            guard parts.count >= 3 else { continue }
            count[String(parts[2]), default: 0] += 1
        }
        let total = count.values.reduce(0, +)
        let rows = count.keys.sorted { (count[$0] ?? 0) > (count[$1] ?? 0) }.map { "\($0) ×\(count[$0] ?? 0)" }
        return "git 子进程 \(total) 个：" + rows.joined(separator: "，")
    }

    /// 按进度事件把每个仓库的时间切到阶段上（各仓库并行时加起来会超过墙钟）。
    private final class PhaseClock: Sendable {
        private struct State {
            var last: [Int: (phase: String, at: ContinuousClock.Instant)] = [:]
            var totals: [String: Double] = [:]
        }
        private let state = Mutex(State())

        func record(_ job: Int, _ event: CleanupExecutor.Event) {
            let now = ContinuousClock.now
            let phase: String? = switch event {
            case .verifying: "复核"
            case .started(_, .worktree): "工作树"
            case .started(_, .directory): "目录"
            case .started(_, .branch): "本地分支"
            case .started(_, .remoteBranch): "远端分支"
            case .pruning: "prune"
            case .finished: nil
            }
            state.withLock { state in
                if let last = state.last[job] {
                    state.totals[last.phase, default: 0] += (now - last.at).seconds
                }
                state.last[job] = (phase ?? state.last[job]?.phase ?? "?", now)
            }
        }

        var summary: String {
            let totals = state.withLock { $0.totals }
            return ["复核", "工作树", "prune", "本地分支", "远端分支"].compactMap { key in
                totals[key].map { String(format: "%@ %.2fs", key, $0) }
            }.joined(separator: "，")
        }
    }

    @MainActor
    private func run(_ configuration: Configuration, shape: Shape, latency: Double, traced: Bool) async throws -> Double {
        let fixture = try UIFixture()
        let cache = GitCleanupScanCache()
        let jobs = try await makeFixture(fixture, shape: shape, latency: latency, cache: cache)
        let items = jobs.map(\.selections.count).reduce(0, +)
        let store = CleanupStore(directory: fixture.scratch.appendingPathComponent("cleanup-store", isDirectory: true),
                                 trashDirectory: fixture.scratch.appendingPathComponent("Trash", isDirectory: true))
        var client = fixture.environment.client
        let log = fixture.scratch.appendingPathComponent("trace.log")
        if traced {
            let script = fixture.scratch.appendingPathComponent("tracing-git")
            try Self.makeTracingGit(real: fixture.environment.customExecutablePath ?? "/usr/bin/git", script: script, log: log)
            client = GitClient(runner: GitRunner(executableURL: script, environment: client.runner.environment))
        }
        let phases = PhaseClock()
        let start = ContinuousClock.now
        let results = await CleanupExecutor.applyAll(
            jobs, inUsePaths: [], client: client, store: store, network: .direct,
            baseChoices: CleanupBaseChoices(defaults: UserDefaults(suiteName: "uGitTests.\(UUID().uuidString)")!),
            cache: configuration.cache ? cache : nil, tuning: configuration.tuning,
            progress: { job, event in phases.record(job, event) },
            run: { _, _, work in await work() }
        ).flatMap { $0 }
        let wall = (ContinuousClock.now - start).seconds
        let deleted = results.filter { $0.status == .deleted }.count
        print(String(format: "[cleanup-apply] %@%@ · 远端延迟 %.1fs：%d 个仓库 %d 项 %.2f s，删了 %d 项 | %@",
                     configuration.label, traced ? "（记时刻）" : "", latency, jobs.count, items, wall, deleted, phases.summary))
        if traced { print("[cleanup-apply]   \(Self.summarizeTrace(log))") }
        let problems = results.filter { $0.status != .deleted }.prefix(5).map { "\($0.name): \($0.status.rawValue) \($0.message ?? "")" }
        XCTAssertEqual(deleted, items, "\(problems)")
        return wall
    }

    @MainActor func testApplyCost() async throws {
        guard ProcessInfo.processInfo.environment["UGIT_CLEANUP_APPLY_PERF"] == "1" else {
            throw XCTSkip("设 UGIT_CLEANUP_APPLY_PERF=1 才跑（xcodebuild 传 TEST_RUNNER_UGIT_CLEANUP_APPLY_PERF=1）")
        }
        let shape = Shape.fromEnvironment()
        for latency in shape.latencies {
            var walls: [Double] = []
            for configuration in Self.configurations {
                walls.append(try await run(configuration, shape: shape, latency: latency, traced: false))
            }
            print(String(format: "[cleanup-apply] 远端延迟 %.1fs：改前 %.2f s → 批量 %.2f s → 批量 + 并行 + 缓存 %.2f s（%.0f%%）",
                         latency, walls[0], walls[1], walls[2], (walls[2] / max(walls[0], 0.001) - 1) * 100))
        }
        // 子进程数（只看次数；包装脚本每次多几毫秒）。
        for configuration in [Self.configurations[0], Self.configurations[2]] {
            _ = try await run(configuration, shape: shape, latency: 0, traced: true)
        }
        try await modelRun(shape: shape)
    }

    /// 窗口的路径：`CleanupModel.apply`（含登记、合并上屏、执行完重扫动过的仓库）。
    @MainActor
    private func modelRun(shape: Shape) async throws {
        let fixture = try UIFixture()
        _ = try await makeFixture(fixture, shape: shape, latency: 0, cache: GitCleanupScanCache())
        let store = CleanupStore(directory: fixture.scratch.appendingPathComponent("cleanup-store", isDirectory: true),
                                 trashDirectory: fixture.scratch.appendingPathComponent("Trash", isDirectory: true))
        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil, store: store,
                                 center: CleanupCenter(),
                                 baseChoices: CleanupBaseChoices(defaults: UserDefaults(suiteName: "uGitTests.\(UUID().uuidString)")!))
        model.includeRemote = true
        model.present(scope: .all)
        _ = await UIProbe.waitUntil(timeout: .seconds(120)) { model.hasScanned && !model.isScanning }
        let selected = model.selectionSummary.count
        let start = ContinuousClock.now
        model.apply()
        _ = await UIProbe.waitUntil(timeout: .seconds(300)) { model.lastRun != nil }
        let applied = (ContinuousClock.now - start).seconds
        _ = await UIProbe.waitUntil(timeout: .seconds(120)) { !model.isScanning }
        let rescanned = (ContinuousClock.now - start).seconds
        print(String(format: "[cleanup-apply] 窗口：%d 项，执行 %.2f s，加上执行完重扫动过的仓库 %.2f s；进度上屏 %d 次；删了 %d 项",
                     selected, applied, rescanned, model.progressFlushes, model.lastRun?.deleted ?? 0))
    }
}

private extension Duration {
    nonisolated var seconds: Double { Double(components.seconds) + Double(components.attoseconds) / 1e18 }
}
