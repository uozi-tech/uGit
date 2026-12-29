import Foundation
import GitKit
import Testing
@testable import uGit

@Suite("文件监听归类")
struct RepositoryWatchFilterTests {
    private let filter = RepositoryWatchFilter(
        root: URL(fileURLWithPath: "/w/repo"),
        gitDirectory: URL(fileURLWithPath: "/w/repo/.git"),
        commonDirectory: URL(fileURLWithPath: "/w/repo/.git")
    )

    @Test("工作区文件 → status；git 内部按文件区分；无关路径忽略", arguments: [
        ("/w/repo/src/a.swift", RefreshScope.status as RefreshScope?),
        ("/w/repo", .status),
        ("/w/repo/.git/index", .status),
        ("/w/repo/.git/index.lock", nil),
        ("/w/repo/.git/HEAD", .all),
        ("/w/repo/.git/refs/heads/main", .all),
        ("/w/repo/.git/packed-refs", .all),
        ("/w/repo/.git/MERGE_HEAD", .status),
        ("/w/repo/.git/rebase-merge/done", .status),
        ("/w/repo/.git/objects/ab/cdef", nil),
        ("/w/repo/.git/logs/HEAD", nil),
        ("/w/repo/.git/config", nil),
        ("/w/elsewhere/file", nil),
        ("/private/w/repo/x", nil),
    ])
    func classify(path: String, expected: RefreshScope?) {
        #expect(filter.scope(forPath: path) == expected)
    }

    @Test("linked worktree：自己的 git 目录与公共目录都监听；其他 worktree 的私有状态忽略")
    func linkedWorktree() {
        let linked = RepositoryWatchFilter(
            root: URL(fileURLWithPath: "/w/repo-feature"),
            gitDirectory: URL(fileURLWithPath: "/w/repo/.git/worktrees/repo-feature"),
            commonDirectory: URL(fileURLWithPath: "/w/repo/.git")
        )
        #expect(linked.watchedPaths == ["/w/repo-feature", "/w/repo/.git/worktrees/repo-feature", "/w/repo/.git"])
        #expect(linked.scope(forPath: "/w/repo/.git/worktrees/repo-feature/HEAD") == .all)
        #expect(linked.scope(forPath: "/w/repo/.git/worktrees/repo-feature/index") == .status)
        #expect(linked.scope(forPath: "/w/repo/.git/worktrees/other/HEAD") == nil)
        #expect(linked.scope(forPath: "/w/repo/.git/refs/heads/x") == .all)
    }

    @Test("/private 前缀与末尾斜杠归一")
    func normalize() {
        let temp = RepositoryWatchFilter(root: URL(fileURLWithPath: "/var/folders/x/repo"), gitDirectory: nil, commonDirectory: nil)
        #expect(temp.scope(forPath: "/private/var/folders/x/repo/a.txt") == .status)
        #expect(temp.scope(forPath: "/private/var/folders/x/repo/.git/HEAD") == .all)
    }
}

@Suite("刷新调度")
@MainActor
struct RefreshSchedulerTests {
    final class Recorder {
        var calls: [RefreshScope] = []
        var cancelled = 0
    }

    /// 等条件成立（最多 60 秒，成立就返回）。不用固定的 sleep：整套测试并行跑时主线程可能被别的套件占住
    /// 好几秒，固定时长的判据会偶发失败。
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(60)
        while !condition() {
            guard ContinuousClock.now < deadline else { return }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("去抖：时间窗内的多次请求合并成一次，范围取并集")
    func debounce() async throws {
        let recorder = Recorder()
        let scheduler = RefreshScheduler(debounce: .milliseconds(80)) { scope in recorder.calls.append(scope) }
        scheduler.schedule(.status)
        scheduler.schedule(.status)
        scheduler.schedule(.refs)
        try await waitUntil { !recorder.calls.isEmpty && !scheduler.isRunning }
        // 触发之后再等几个去抖窗口：不会再来第二次。
        try await Task.sleep(for: .milliseconds(240))
        #expect(recorder.calls == [.all])
        #expect(!scheduler.isRunning)
    }

    @Test("后来者优先：新的刷新取消进行中的那次，并继承它的范围")
    func latestWins() async throws {
        let recorder = Recorder()
        // 第一次刷新只能被取消才结束（等 60 秒），之后的刷新立即返回：整套并行跑时主线程可能被占住
        // 几百毫秒，若第一次只睡固定的短时长，它可能在 `now(.status)` 之前自己跑完，取消就没发生。
        let scheduler = RefreshScheduler(debounce: .milliseconds(20)) { scope in
            recorder.calls.append(scope)
            guard recorder.calls.count == 1 else { return }
            do {
                try await Task.sleep(for: .seconds(60))
            } catch {
                recorder.cancelled += 1
            }
        }
        scheduler.now(.refs)
        try await waitUntil { recorder.calls == [.refs] }
        #expect(scheduler.isRunning)
        scheduler.now(.status)
        try await waitUntil { recorder.calls.count == 2 && !scheduler.isRunning }
        #expect(recorder.calls == [.refs, .all])
        #expect(recorder.cancelled == 1)
        #expect(!scheduler.isRunning)
    }

    @Test("cancelAll 丢弃待执行的请求")
    func cancelAll() async throws {
        let recorder = Recorder()
        let scheduler = RefreshScheduler(debounce: .milliseconds(50)) { scope in recorder.calls.append(scope) }
        scheduler.schedule(.status)
        scheduler.cancelAll()
        try await Task.sleep(for: .milliseconds(150))
        #expect(recorder.calls.isEmpty)
    }
}

@Suite("git 环境")
struct GitEnvironmentTests {
    @Test("从 shell 输出里截出 PATH（忽略启动文件的杂音）")
    func extract() {
        let output = "Welcome!\n\(LoginShellPath.startMarker)/opt/homebrew/bin:/usr/bin\(LoginShellPath.endMarker)"
        #expect(LoginShellPath.extract(from: output) == "/opt/homebrew/bin:/usr/bin")
        #expect(LoginShellPath.extract(from: "no markers") == nil)
        #expect(LoginShellPath.extract(from: LoginShellPath.startMarker + LoginShellPath.endMarker) == nil)
    }

    @Test("PATH 合并：登录 shell 在前、去重保序")
    func merge() {
        #expect(LoginShellPath.merge("/opt/homebrew/bin:/usr/bin", "/usr/bin:/bin") == "/opt/homebrew/bin:/usr/bin:/bin")
        #expect(LoginShellPath.merge("/a::/b", nil) == "/a:/b")
    }

    @Test("git 候选：登录 PATH 里的优先，其次 Homebrew，最后 /usr/bin/git；去重")
    func candidates() {
        let list = GitExecutableLocator.candidates(shellPath: "/opt/homebrew/bin:/usr/bin:/custom")
        #expect(list == ["/opt/homebrew/bin/git", "/usr/bin/git", "/custom/git", "/usr/local/bin/git"])
        #expect(GitExecutableLocator.firstExecutable(in: list) { $0 == "/custom/git" } == "/custom/git")
        #expect(GitExecutableLocator.candidates(shellPath: nil) == ["/opt/homebrew/bin/git", "/usr/local/bin/git", "/usr/bin/git"])
    }

    @Test("垫片背后的 git：不是 /usr/bin/git 自己，版本与垫片一致；只读命令用它，用户另选 git 时不用")
    func developerToolsGit() async throws {
        let environment = GitEnvironment(defaults: try #require(UserDefaults(suiteName: "uGit.tests.\(UUID().uuidString)")))
        environment.customExecutablePath = GitExecutableLocator.systemGit
        await environment.validate()
        #expect(environment.isReady)
        let direct = try #require(environment.runner.readOnlyExecutableURL)
        #expect(direct.path != GitExecutableLocator.systemGit)
        #expect(environment.runner.executableURL.path == GitExecutableLocator.systemGit)
        let version = try await GitClient(runner: GitRunner(executableURL: direct)).version()
        #expect(environment.health == .ready(version: version))

        environment.customExecutablePath = "/opt/homebrew/bin/git"
        #expect(environment.runner.readOnlyExecutableURL == nil)
    }

    @Test("真实读取登录 shell 的 PATH")
    func resolve() async {
        let path = await Task.detached { LoginShellPath.resolve() }.value
        #expect(path?.contains("/usr/bin") == true)
    }
}
