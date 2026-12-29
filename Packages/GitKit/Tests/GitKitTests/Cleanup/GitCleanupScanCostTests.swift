import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// 清理扫描的成本探针（先量后改，docs/branch-cleanup.md §2.4）：在一个有代表性的仓库上数 git 子进程、量同时在跑的
/// 子进程数和耗时。闸门只用结构判据（子进程数、是否并行、缓存是否命中）和同轮相对差，不写死毫秒；毫秒只打印。
@Suite("清理扫描（成本）", .serialized)
struct GitCleanupScanCostTests {
    /// 夹具规模：普通合并、压缩合并、拣选、没合并的分支各若干，外加干净 / 改动已落地 / 改动未落地的 linked worktree。
    static let merged = 12
    static let squashed = 8
    static let picked = 4
    static let unmerged = 12
    static let worktrees = 6

    /// 包一层 git：每次调用记一行开始 / 结束时间（`zsh/datetime` 的 `EPOCHREALTIME`），再转给真的 git。
    struct CountingGit {
        let script: URL
        let log: URL

        init(in directory: URL) throws {
            script = directory.appendingPathComponent("counting-git")
            log = directory.appendingPathComponent("counting-git.log")
            // 时间戳：zsh 的 `EPOCHREALTIME` 不起子进程；Linux 镜像里没有 zsh，用 `date`。
            #if canImport(Darwin)
            let body = """
                #!/bin/zsh -f
                zmodload zsh/datetime
                print -r -- "S $$ $EPOCHREALTIME $1" >> '\(log.path)'
                /usr/bin/git "$@"
                code=$?
                print -r -- "E $$ $EPOCHREALTIME" >> '\(log.path)'
                exit $code
                """
            #else
            let body = """
                #!/bin/sh
                echo "S $$ $(date +%s.%N) $1" >> '\(log.path)'
                /usr/bin/git "$@"
                code=$?
                echo "E $$ $(date +%s.%N)" >> '\(log.path)'
                exit $code
                """
            #endif
            try TestScript.write(body, to: script)
            reset()
        }

        func reset() { try? Data().write(to: log) }

        /// 子进程数、按子命令的计数、最大同时在跑的个数。
        func read() -> (count: Int, commands: [String: Int], peak: Int) {
            let reading = readStarts()
            return (reading.count, reading.commands, reading.peak)
        }

        /// 同上，另给每个子命令的开始时刻（按时间排）。
        func readStarts() -> (count: Int, commands: [String: Int], peak: Int, starts: [String: [Double]]) {
            let lines = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n") ?? []
            var events: [(Double, Int)] = []
            var commands: [String: Int] = [:]
            var starts: [String: [Double]] = [:]
            var count = 0
            for line in lines {
                let fields = line.split(separator: " ")
                guard fields.count >= 3, let time = Double(fields[2]) else { continue }
                if fields[0] == "S" {
                    count += 1
                    events.append((time, 1))
                    commands[fields.count > 3 ? String(fields[3]) : "?", default: 0] += 1
                    starts[fields.count > 3 ? String(fields[3]) : "?", default: []].append(time)
                } else {
                    events.append((time, -1))
                }
            }
            var running = 0
            var peak = 0
            for event in events.sorted(by: { $0.0 == $1.0 ? $0.1 < $1.1 : $0.0 < $1.0 }) {
                running += event.1
                peak = max(peak, running)
            }
            return (count, commands, peak, starts.mapValues { $0.sorted() })
        }
    }

    static func makeFixture() async throws -> TemporaryRepository {
        let repo = try await TemporaryRepository.make()
        try repo.write("lines.txt", (1...40).map { "line \($0)" }.joined(separator: "\n") + "\n")
        let start = try await repo.commitAll("base")
        let env = { GitRunOptions(environment: repo.nextCommitDateEnvironment()) }

        for index in 0..<merged {
            try await repo.createBranch("merged/\(index)", checkout: true)
            try repo.write("merged-\(index).txt", "m\(index)\n")
            _ = try await repo.commitAll("merged \(index)")
            try await repo.checkout("main")
            try await repo.git(["merge", "--no-ff", "--no-edit", "merged/\(index)"], options: env())
        }
        for index in 0..<squashed {
            try await repo.createBranch("squashed/\(index)", checkout: true)
            try repo.write("squashed-\(index).txt", "a\n")
            _ = try await repo.commitAll("squashed \(index) a")
            try repo.write("squashed-\(index).txt", "a\nb\n")
            _ = try await repo.commitAll("squashed \(index) b")
            try await repo.checkout("main")
            try await repo.git("merge", "--squash", "squashed/\(index)")
            _ = try await repo.commit("squash \(index)")
        }
        for index in 0..<picked {
            try await repo.createBranch("picked/\(index)", checkout: true)
            try repo.write("picked-\(index).txt", "p\(index)\n")
            _ = try await repo.commitAll("picked \(index)")
            try await repo.checkout("main")
            try repo.write("main-\(index).txt", "main moves \(index)\n")
            _ = try await repo.commitAll("main \(index)")
            try await repo.git(["cherry-pick", "picked/\(index)"], options: env())
        }
        for index in 0..<unmerged {
            try await repo.createBranch("wip/\(index)", checkout: true)
            try repo.write("wip-\(index).txt", "w\(index)\n")
            _ = try await repo.commitAll("wip \(index)")
            try await repo.checkout("main")
        }
        // subtree split 式的孤儿历史。
        try await repo.git("switch", "--quiet", "--orphan", "_split_docs")
        try repo.write("docs.md", "docs\n")
        _ = try await repo.commitAll("split")
        try await repo.git("switch", "--quiet", "-f", "main")
        // main 最后改一行 lines.txt：从第一个提交分出的工作树里留着同样的改动 = 已落地。
        let landedLines = "LINE 1\n" + (2...40).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try repo.write("lines.txt", landedLines)
        _ = try await repo.commitAll("main edits line 1")
        // linked worktree（从第一个提交分出）：两个干净、两个改动已在 main、两个改动未落地。
        for index in 0..<worktrees {
            let url = repo.root.appendingPathComponent("wt-\(index)")
            try await repo.git("worktree", "add", "--quiet", "-b", "agent/\(index)", url.path, start)
            switch index % 3 {
            case 1:
                try Data(landedLines.utf8).write(to: url.appendingPathComponent("lines.txt"))
                try Data("main moves 0\n".utf8).write(to: url.appendingPathComponent("main-0.txt"))
            case 2:
                try Data("unlanded \(index)\n".utf8).write(to: url.appendingPathComponent("lines.txt"))
                try Data("note\n".utf8).write(to: url.appendingPathComponent("notes-\(index).md"))
            default:
                break
            }
        }
        // 分离头指针的工作树（没有引用，落地要单独查祖先）。
        try await repo.git("worktree", "add", "--quiet", "--detach", repo.root.appendingPathComponent("wt-detached").path, "wip/0")
        return repo
    }

    static func policy() -> GitCleanupPolicy {
        GitCleanupPolicy(base: "main", defaultBranch: "main", now: Date(timeIntervalSince1970: 1_900_000_000))
    }

    static let branchCount = 1 + merged + squashed + picked + unmerged + worktrees + 1
    static let worktreeCount = 1 + worktrees + 1

    static func counting(_ repo: TemporaryRepository) throws -> (CountingGit, GitClient) {
        let counter = try CountingGit(in: repo.root)
        return (counter, GitClient(runner: GitRunner(executableURL: counter.script, environment: repo.runner.environment)))
    }

    @Test("并行判定与串行逐项一致；结论符合每种合并方式；同一个仓库里真的并行，祖先 / 共同祖先整仓库一次查", .enabled(if: !TestPlatform.isWindows, "用脚本冒充 git"))
    func parallelMatchesSerial() async throws {
        let repo = try await Self.makeFixture()
        let (counter, client) = try Self.counting(repo)
        let clock = ContinuousClock()

        var start = clock.now
        let serial = try await client.cleanupScan(policy: Self.policy(), in: repo.url, concurrency: 1)
        let serialTime = clock.now - start
        let serialReading = counter.read()
        counter.reset()

        start = clock.now
        let parallel = try await client.cleanupScan(policy: Self.policy(), in: repo.url)
        let parallelTime = clock.now - start
        let timeline = counter.readStarts()
        let reading = (count: timeline.count, commands: timeline.commands, peak: timeline.peak)
        print("[cleanup-cost] 夹具：\(Self.branchCount) 个分支、\(Self.worktreeCount) 个工作树")
        print("[cleanup-cost] 串行：\(serialReading.count) 个子进程，峰值 \(serialReading.peak)，耗时 \(serialTime)")
        print("[cleanup-cost] 并行（\(GitCleanupScanner.defaultConcurrency)）：\(reading.count) 个子进程，峰值 \(reading.peak)，耗时 \(parallelTime)；\(reading.commands.sorted { $0.key < $1.key })")

        #expect(parallel == serial)
        #expect(parallel.branches.count == Self.branchCount)
        #expect(parallel.worktrees.count == Self.worktreeCount)
        func verdicts(_ prefix: String) -> Set<GitCleanupVerdict> {
            Set(parallel.branches.filter { $0.branch.name.hasPrefix(prefix) }.map(\.verdict))
        }
        func landings(_ prefix: String) -> Set<String> {
            Set(parallel.branches.filter { $0.branch.name.hasPrefix(prefix) }.map { "\($0.landing.reason)" })
        }
        #expect(verdicts("merged/") == [.safe])
        #expect(landings("merged/") == ["mergedAncestor"])
        #expect(landings("squashed/") == ["contentInBase"])
        #expect(landings("picked/") == ["patchEquivalent"])
        #expect(verdicts("wip/") == [.keep])
        #expect(parallel.branches.first { $0.branch.name == "_split_docs" }?.landing == .orphan)
        let worktreeLandings = parallel.worktrees.compactMap(\.files?.landing)
        #expect(worktreeLandings.filter { $0 == .landed }.count == 2)
        #expect(worktreeLandings.filter { $0 == .unlanded }.count == 2)

        // 结构判据：同时在跑的子进程不止一个；共同祖先不再逐个分支 merge-base（只剩分离头指针那个工作树要查）。
        if GitCleanupScanner.defaultConcurrency > 1 { #expect(reading.peak > 1) }
        #expect((reading.commands["merge-base"] ?? 0) <= 2)
        #expect(reading.count == serialReading.count)
        // 工作树的 status 和提交的判定在同一个池子里：第一个 status 在最后一个 cherry 之前就开始了（以前要等全部判完）。
        if GitCleanupScanner.defaultConcurrency > 1, let firstStatus = timeline.starts["status"]?.first, let lastCherry = timeline.starts["cherry"]?.last {
            #expect(firstStatus < lastCherry)
        }
        // 没有未跟踪目录的工作树不跑 traditional 的 status：每个检查的工作树一条 status（--ignored=no）+ 一条列忽略项的 ls-files，
        // 只有带未跟踪文件的那几个另跑一条（夹具里改动未落地的两个工作树有未跟踪的 notes-*.md，不是目录，所以没有）。
        #expect(reading.commands["status"] == Self.worktrees + 1)
    }

    @Test("缓存：重扫时 tip 没动的分支不再跑 cherry / merge-tree，结论不变；tip 动了的照常判", .enabled(if: !TestPlatform.isWindows, "用脚本冒充 git"))
    func cacheReuse() async throws {
        let repo = try await Self.makeFixture()
        let (counter, client) = try Self.counting(repo)
        let cache = GitCleanupScanCache()

        let cold = try await client.cleanupScan(policy: Self.policy(), in: repo.url, cache: cache)
        let coldReading = counter.read()
        counter.reset()
        let warm = try await client.cleanupScan(policy: Self.policy(), in: repo.url, cache: cache)
        let warmReading = counter.read()
        print("[cleanup-cost] 冷：\(coldReading.count) 个子进程；带缓存重扫：\(warmReading.count) 个，缓存 \(cache.statistics)")
        #expect(warm == cold)
        #expect(warmReading.commands["cherry"] == nil)
        #expect(warmReading.commands["merge-tree"] == nil)
        #expect(warmReading.count * 2 < coldReading.count)

        // wip/1 往前走一步：只有它重新判。
        try await repo.git("switch", "--quiet", "wip/1")
        try repo.write("wip-1-more.txt", "more\n")
        _ = try await repo.commitAll("wip 1 more")
        try await repo.git("switch", "--quiet", "main")
        counter.reset()
        let moved = try await client.cleanupScan(policy: Self.policy(), in: repo.url, cache: cache)
        #expect(counter.read().commands["cherry"] == 1)
        if case .unique(_, let count)? = moved.branches.first(where: { $0.branch.name == "wip/1" })?.landing {
            #expect(count == 2)
        } else {
            Issue.record("wip/1 应该有独有提交")
        }

        // 没有缓存的同一次扫描结果一样。
        #expect(try await repo.client.cleanupScan(policy: Self.policy(), in: repo.url) == moved)
    }

    @Test("取消：扫描中途取消时抛 CancellationError，比扫完快得多")
    func cancellation() async throws {
        let repo = try await Self.makeFixture()
        let clock = ContinuousClock()
        var start = clock.now
        _ = try await repo.client.cleanupScan(policy: Self.policy(), in: repo.url, concurrency: 1)
        let full = clock.now - start

        let client = repo.client
        let task = Task { try await client.cleanupScan(policy: Self.policy(), in: repo.url, concurrency: 1) }
        try await Task.sleep(for: full / 5)
        start = clock.now
        task.cancel()
        let result = await task.result
        let afterCancel = clock.now - start
        print("[cleanup-cost] 完整扫描 \(full)；取消后 \(afterCancel) 返回")
        #expect(throws: CancellationError.self) { try result.get() }
        #expect(afterCancel < full / 2)
    }
}
