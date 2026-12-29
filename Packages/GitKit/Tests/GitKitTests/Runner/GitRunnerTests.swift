import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

@Suite("GitRunner")
struct GitRunnerTests {
    // MARK: 环境

    @Test("环境：固定 C locale、禁止终端提示、剔除重定向变量、按层覆盖")
    func environmentLayering() {
        let runner = GitRunner(environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "LANG": "en_US.UTF-8"])
        let env = runner.resolvedEnvironment(
            for: GitRunOptions(environment: ["GIT_ASKPASS": "/tmp/askpass"], optionalLocks: false),
            inherited: ["PATH": "/usr/bin", "GIT_DIR": "/elsewhere/.git", "LC_ALL": "zh_CN.UTF-8", "LANGUAGE": "zh"]
        )
        #expect(env["PATH"] == "/usr/bin")
        #expect(env["GIT_DIR"] == nil)
        #expect(env["LC_ALL"] == "C")
        #expect(env["LANGUAGE"] == nil)
        #expect(env["GIT_TERMINAL_PROMPT"] == "0")
        #expect(env["GIT_OPTIONAL_LOCKS"] == "0")
        #expect(env["GIT_CONFIG_GLOBAL"] == "/dev/null")
        // runner 级覆盖可以改掉固定项（调用方明确要求时）。
        #expect(env["LANG"] == "en_US.UTF-8")
        #expect(env["GIT_ASKPASS"] == "/tmp/askpass")
    }

    @Test("默认不设 GIT_OPTIONAL_LOCKS")
    func optionalLocksDefault() {
        let env = GitRunner().resolvedEnvironment(for: GitRunOptions(), inherited: [:])
        #expect(env["GIT_OPTIONAL_LOCKS"] == nil)
    }

    @Test("只读命令直接跑 readOnlyExecutableURL；写命令、没设、文件不在时用 executableURL", .enabled(if: !TestPlatform.isWindows, "/usr/bin/git"))
    func readOnlyExecutable() {
        let shim = URL(fileURLWithPath: "/usr/bin/git")
        var runner = GitRunner(executableURL: shim)
        #expect(runner.executable(for: .readOnly) == shim)
        let direct = URL(fileURLWithPath: "/bin/ls")
        runner.readOnlyExecutableURL = direct
        #expect(runner.executable(for: .readOnly) == direct)
        #expect(runner.executable(for: GitRunOptions()) == shim)
        runner.readOnlyExecutableURL = URL(fileURLWithPath: "/nonexistent/git")
        #expect(runner.executable(for: .readOnly) == shim)
    }

    // MARK: 行切分

    @Test("stderr 行切分：\\n 与 \\r（进度刷新）都算行尾，跨块拼接")
    func lineSplitting() {
        var pending = Data()
        #expect(GitExecution.splitLines(appending: Data("Counting: 10%\rCounting: 5".utf8), to: &pending) == ["Counting: 10%"])
        #expect(GitExecution.splitLines(appending: Data("0%\r\ndone\nrest".utf8), to: &pending) == ["Counting: 50%", "done"])
        #expect(GitExecution.flushLine(&pending) == ["rest"])
        #expect(pending.isEmpty)
    }

    // MARK: 错误分类

    @Test("错误分类", arguments: [
        ("fatal: not a git repository (or any of the parent directories): .git", GitFailureReason.notARepository),
        ("fatal: bad revision 'nope'", .badRevision),
        ("fatal: ambiguous argument 'nope': unknown revision or path not in the working tree.", .badRevision),
        ("fatal: your current branch 'main' does not have any commits yet", .noCommitsYet),
        ("fatal: Unable to create '/r/.git/index.lock': File exists.\n\nAnother git process seems to be running", .lockFileExists),
        ("fatal: Authentication failed for 'https://example.com/r.git/'", .authenticationFailed),
        ("fatal: could not read Username for 'https://example.com': terminal prompts disabled", .authenticationFailed),
        ("git@example.com: Permission denied (publickey).", .authenticationFailed),
        ("xcrun: error: invalid active developer path (/Library/Developer/CommandLineTools), missing xcrun at: /Library/Developer/CommandLineTools/usr/bin/xcrun", .developerToolsMissing),
        ("error: pathspec 'x' did not match any file(s) known to git", .generic),
    ])
    func classify(stderr: String, expected: GitFailureReason) {
        #expect(GitFailureReason(classifying: stderr) == expected)
    }

    // MARK: 真实进程

    @Test("找不到可执行文件")
    func missingExecutable() async {
        let runner = GitRunner(executableURL: URL(fileURLWithPath: "/nonexistent/git"))
        await #expect(throws: GitError.executableNotFound(URL(fileURLWithPath: "/nonexistent/git"))) {
            try await runner.run(["--version"])
        }
    }

    @Test("非零退出：带退出码、stderr 与分类")
    func commandFailure() async throws {
        let repo = try await TemporaryRepository.make()
        let error = await #expect(throws: GitError.self) {
            try await repo.runner.run(["rev-parse", "--verify", "does-not-exist^{commit}"], in: repo.url)
        }
        guard case .commandFailed(let failure) = error else {
            Issue.record("unexpected \(String(describing: error))")
            return
        }
        #expect(failure.exitCode == 128)
        #expect(failure.reason == .badRevision)
        #expect(failure.arguments.first == "rev-parse")
    }

    @Test("不在仓库里")
    func notARepository() async throws {
        let repo = try await TemporaryRepository.make()
        let outside = repo.root.appendingPathComponent("home")
        let error = await #expect(throws: GitError.self) {
            try await repo.runner.run(["status"], in: outside)
        }
        #expect(error?.reason == .notARepository)
    }

    @Test("标准输入")
    func standardInput() async throws {
        let repo = try await TemporaryRepository.make()
        let output = try await repo.runner.run(
            ["hash-object", "--stdin"],
            in: repo.url,
            options: GitRunOptions(standardInput: Data("hello\n".utf8))
        )
        #expect(output.trimmedStdout == "ce013625030ba8dba906f756967f9e9ca394464a")
    }

    @Test("stdout 与 stderr 同时大量输出不会死锁")
    func largeOutputOnBothPipes() async throws {
        let repo = try await TemporaryRepository.make()
        // 先往 stderr 写 512KB（远超 64KB 管道缓冲）再写 stdout；只读一条管道的实现会卡死。
        let script = "!f() { yes e | head -c 524288 1>&2; yes o | head -c 524288; }; f"
        let output = try await repo.runner.run(["-c", "alias.flood=\(script)", "flood"], in: repo.url, options: GitRunOptions(timeout: .seconds(30)))
        #expect(output.stdout.count == 524_288)
        #expect(output.stderr.count == 524_288)
    }

    @Test("stderrLines 按行推送")
    func stderrLines() async throws {
        let repo = try await TemporaryRepository.make()
        let script = "!printf 'Receiving: 10%%\\rReceiving: 100%%\\ndone\\n' 1>&2"
        let execution = try repo.runner.start(["-c", "alias.progress=\(script)", "progress"], in: repo.url)
        var lines: [String] = []
        for await line in execution.stderrLines {
            lines.append(line)
        }
        _ = try await execution.output()
        #expect(lines == ["Receiving: 10%", "Receiving: 100%", "done"])
    }

    @Test("取消 Task 会终止进程并抛出 CancellationError")
    func cancellation() async throws {
        let repo = try await TemporaryRepository.make()
        let runner = repo.runner
        let url = repo.url
        let started = ContinuousClock.now
        let task = Task {
            try await runner.run(["-c", "alias.slow=!sleep 30", "slow"], in: url)
        }
        try await Task.sleep(for: .milliseconds(300))
        task.cancel()
        await #expect(throws: CancellationError.self) {
            try await task.value
        }
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test("取消时 git 起的孙进程一起停，不会留下来把事做完")
    func cancellationStopsDescendants() async throws {
        let repo = try await TemporaryRepository.make()
        let (runner, url) = (repo.runner, repo.url)
        // alias 经 sh 起一个后台子进程，两秒后留下记号。
        let task = Task { try await runner.run(["-c", "alias.spawn=!(sleep 2; echo x > finished) & echo x > started; wait", "spawn"], in: url) }
        for _ in 0..<200 where !FileManager.default.fileExists(atPath: repo.fileURL("started").path) { try await Task.sleep(for: .milliseconds(50)) }
        #expect(FileManager.default.fileExists(atPath: repo.fileURL("started").path))
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        try await Task.sleep(for: .milliseconds(2500))
        #expect(!FileManager.default.fileExists(atPath: repo.fileURL("finished").path))
    }

    #if !os(Windows)
    @Test("取消时整个进程组一起终止：hook / alias 起的孙进程不会留下")
    func cancellationKillsProcessGroup() async throws {
        let repo = try await TemporaryRepository.make()
        let pidFile = repo.root.appendingPathComponent("child.pid")
        // alias 经 sh 起一个后台 sleep（git 的孙进程），把它的 pid 写到文件，然后等它。
        let script = "!sleep 60 & echo $! > '\(pidFile.path)'; wait"
        let runner = repo.runner
        let url = repo.url
        let task = Task {
            try await runner.run(["-c", "alias.spawn=\(script)", "spawn"], in: url)
        }
        var childPID: pid_t?
        for _ in 0..<100 {
            if let text = try? String(contentsOf: pidFile, encoding: .utf8),
               let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) {
                childPID = pid
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        let pid = try #require(childPID)
        #expect(kill(pid, 0) == 0)

        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }

        var alive = true
        for _ in 0..<100 {
            if kill(pid, 0) != 0 {
                alive = false
                break
            }
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(!alive, "孙进程 \(pid) 在取消后仍在运行")
        if alive { kill(pid, SIGKILL) }
    }

    @Test("waitpid 状态 → 退出码")
    func waitStatus() {
        #expect(GitExecution.exitCode(fromWaitStatus: 0) == 0)
        #expect(GitExecution.exitCode(fromWaitStatus: 3 << 8) == 3)
        #expect(GitExecution.exitCode(fromWaitStatus: SIGTERM) == 128 + SIGTERM)
    }
    #endif

    @Test("子进程看到的工作目录与环境", .enabled(if: !TestPlatform.isWindows, "git 自带的 sh 用自己的路径写法"))
    func directoryAndEnvironment() async throws {
        let repo = try await TemporaryRepository.make()
        let output = try await repo.runner.run(
            ["-c", "alias.where=!pwd; printf '%s' \"$UGIT_PROBE\"", "where"],
            in: repo.url,
            options: GitRunOptions(environment: ["UGIT_PROBE": "hello"])
        )
        let lines = output.stdoutString.split(separator: "\n").map(String.init)
        #expect(lines.first.map { URL(fileURLWithPath: $0).resolvingSymlinksInPath().path } == repo.url.resolvingSymlinksInPath().path)
        #expect(lines.last == "hello")
    }

    @Test("超时")
    func timeout() async throws {
        let repo = try await TemporaryRepository.make()
        let started = ContinuousClock.now
        let error = await #expect(throws: GitError.self) {
            try await repo.runner.run(
                ["-c", "alias.slow=!sleep 30", "slow"],
                in: repo.url,
                options: GitRunOptions(timeout: .milliseconds(300))
            )
        }
        guard case .timedOut(_, let after) = error else {
            Issue.record("unexpected \(String(describing: error))")
            return
        }
        #expect(after == .milliseconds(300))
        #expect(ContinuousClock.now - started < .seconds(10))
    }

    @Test("跑完的 git 马上还回管道：短命令一批跑完，本进程打开的文件描述符不跟着涨")
    func pipesReleasedAfterCompletion() async throws {
        // 进程退出事件常常先于管道读到 EOF 到达；以前这时排一个 2 秒后的收尾（强引用着执行对象），每个跑完的 git
        // 都占着两个读端 2 秒——清理扫描一秒起上千个 git，App 的软上限 256 很快用完（「Too many open files」）。
        let repo = try await TemporaryRepository.make()
        func openDescriptors() -> Int { (try? FileManager.default.contentsOfDirectory(atPath: "/dev/fd").count) ?? 0 }
        let runner = repo.runner
        let url = repo.url
        let before = openDescriptors()
        try await withThrowingTaskGroup(of: Void.self) { group in
            for _ in 0..<8 {
                group.addTask {
                    for _ in 0..<40 { try await runner.run(["rev-parse", "--git-dir"], in: url, options: .readOnly) }
                }
            }
            try await group.waitForAll()
        }
        let after = openDescriptors()
        print("[runner-fd] 320 个 git 跑完：文件描述符 \(before) → \(after)")
        // 没归还时是 320 × 2 = 640 个；同一进程里并行跑的别的测试也开着几十个（Linux 上测到过 64），留出余量。
        #expect(after - before < 200)
    }

    @Test("acceptedExitCodes")
    func acceptedExitCodes() async throws {
        let repo = try await TemporaryRepository.make()
        let output = try await repo.runner.run(
            ["-c", "alias.fail=!exit 3", "fail"],
            in: repo.url,
            options: GitRunOptions(acceptedExitCodes: [0, 3])
        )
        #expect(output.exitCode == 3)
    }
}
