import Foundation
import GitKit
import Synchronization

/// 测试用的临时 git 仓库。
///
/// 每个实例在系统临时目录下建一个独立目录：
/// ```
/// <root>/home/   ← HOME / XDG_CONFIG_HOME，隔离用户的 ~/.gitconfig、~/.config/git
/// <root>/repo/   ← 工作区（`url`）
/// ```
/// runner 的环境同时设置 `GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`，
/// 用户和系统的 git 配置都不会影响测试。仓库本地配置固定为确定值（作者、默认分支、
/// 关闭签名、关闭 autocrlf），提交时间按调用顺序逐次递增，sha 在同一份 git 下可复现。
///
/// 对象释放时删除整个目录；也可以显式调用 `cleanup()`。
public final class TemporaryRepository: Sendable {
    /// 临时根目录（已解析符号链接，即 `/private/var/...`，便于和 `rev-parse --show-toplevel` 比较）。
    public let root: URL
    /// 工作区目录。
    public let url: URL
    /// 带隔离环境的 runner。
    public let runner: GitRunner
    public let client: GitClient

    /// 固定的提交时间起点：2026-01-01T00:00:00Z，时区 +08:00。
    public static let baseTimestamp = 1_767_225_600
    public static let timeZoneOffset = "+0800"
    public static let authorName = "uGit Tests"
    public static let authorEmail = "tests@ugit.invalid"

    private let commitCounter = Mutex(0)

    /// 新建并 `git init` 一个空仓库（默认分支 `main`）。
    public static func make(bare: Bool = false) async throws -> TemporaryRepository {
        let repository = try TemporaryRepository()
        try await repository.initialize(bare: bare)
        return repository
    }

    private init() throws {
        let base = FileManager.default.temporaryDirectory
            .appendingPathComponent("GitKitTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        root = base.resolvingSymlinksInPath()
        url = root.appendingPathComponent("repo", isDirectory: true)
        let home = root.appendingPathComponent("home", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)

        runner = GitRunner(environment: Self.isolatedEnvironment(home: home))
        client = GitClient(runner: runner)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    /// 与用户配置隔离的环境变量。
    public static func isolatedEnvironment(home: URL) -> [String: String] {
        [
            "HOME": home.path,
            "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path,
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
            "GIT_ATTR_NOSYSTEM": "1",
        ]
    }

    private func initialize(bare: Bool) async throws {
        try await git(bare ? ["init", "--bare", "--initial-branch=main"] : ["init", "--initial-branch=main"])
        let config: [(String, String)] = [
            ("user.name", Self.authorName),
            ("user.email", Self.authorEmail),
            ("init.defaultBranch", "main"),
            ("commit.gpgsign", "false"),
            ("tag.gpgsign", "false"),
            ("core.autocrlf", "false"),
            ("core.quotePath", "false"),
        ]
        for (key, value) in config {
            try await git(["config", key, value])
        }
    }

    /// 删除临时目录（幂等）。
    public func cleanup() {
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - 执行 git

    /// 在仓库里跑一条 git 命令，返回去掉首尾空白的标准输出。
    @discardableResult
    public func git(_ arguments: [String], options: GitRunOptions = GitRunOptions()) async throws -> String {
        try await runner.run(arguments, in: url, options: options).trimmedStdout
    }

    @discardableResult
    public func git(_ arguments: String...) async throws -> String {
        try await git(arguments)
    }

    // MARK: - 文件

    public func fileURL(_ path: String) -> URL {
        url.appendingPathComponent(path)
    }

    public func write(_ path: String, _ contents: String) throws {
        try write(path, data: Data(contents.utf8))
    }

    public func write(_ path: String, data: Data) throws {
        let file = fileURL(path)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: file)
    }

    public func read(_ path: String) throws -> String {
        try String(contentsOf: fileURL(path), encoding: .utf8)
    }

    public func remove(_ path: String) throws {
        try FileManager.default.removeItem(at: fileURL(path))
    }

    public func setExecutable(_ path: String, _ executable: Bool = true) throws {
        try FileManager.default.setAttributes([.posixPermissions: executable ? 0o755 : 0o644], ofItemAtPath: fileURL(path).path)
    }

    // MARK: - 提交与分支

    /// 暂存全部改动并提交，返回新提交的 sha。时间戳逐次递增 60 秒。
    @discardableResult
    public func commitAll(_ message: String, allowEmpty: Bool = false) async throws -> String {
        try await git("add", "--all")
        return try await commit(message, allowEmpty: allowEmpty)
    }

    /// 只提交已暂存的内容。
    @discardableResult
    public func commit(_ message: String, allowEmpty: Bool = false) async throws -> String {
        var arguments = ["commit", "--quiet", "--no-verify", "-m", message]
        if allowEmpty { arguments.append("--allow-empty") }
        try await git(arguments, options: GitRunOptions(environment: nextCommitDateEnvironment()))
        return try await git("rev-parse", "HEAD")
    }

    /// 下一次提交使用的作者 / 提交者时间。
    public func nextCommitDateEnvironment() -> [String: String] {
        let step = commitCounter.withLock { counter -> Int in
            counter += 1
            return counter
        }
        let stamp = "\(Self.baseTimestamp + step * 60) \(Self.timeZoneOffset)"
        return ["GIT_AUTHOR_DATE": stamp, "GIT_COMMITTER_DATE": stamp]
    }

    public func createBranch(_ name: String, checkout: Bool = false) async throws {
        if checkout {
            try await git("switch", "--quiet", "-c", name)
        } else {
            try await git("branch", name)
        }
    }

    public func checkout(_ revision: String) async throws {
        try await git("checkout", "--quiet", revision)
    }

    /// 让 `path` 进入「双方修改」冲突：在 `main` 与临时分支上各改一次，然后合并。
    ///
    /// 调用前仓库需要至少有一个提交且工作区干净，当前分支为 `base`。返回后处于合并进行中。
    public func createConflict(path: String, base: String = "main") async throws {
        try write(path, "base\n")
        try await commitAll("conflict base for \(path)")
        try await createBranch("conflict-theirs", checkout: true)
        try write(path, "theirs\n")
        try await commitAll("theirs change")
        try await checkout(base)
        try write(path, "ours\n")
        try await commitAll("ours change")
        // 合并必然冲突、退出码为 1。
        _ = try? await runner.run(
            ["merge", "--no-edit", "conflict-theirs"],
            in: url,
            options: GitRunOptions(environment: nextCommitDateEnvironment(), acceptedExitCodes: [0, 1])
        )
    }

    /// 新建一个裸仓库作为 `origin`，推送当前分支并设置上游。返回裸仓库（调用方持有以保持其目录存活）。
    public func addOriginAndPush(branch: String = "main") async throws -> TemporaryRepository {
        let remote = try await TemporaryRepository.make(bare: true)
        try await git("remote", "add", "origin", remote.url.path)
        try await git("push", "--quiet", "--set-upstream", "origin", branch)
        return remote
    }
}
