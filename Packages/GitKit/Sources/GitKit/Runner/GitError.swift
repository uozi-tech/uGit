import Foundation

/// GitKit 抛出的错误。按「调用方能怎么处理」分组：
/// 找不到 git、起不来进程（配置问题）/ 超时（可重试）/ git 自己报错（看 `reason`）。
///
/// 这里不放面向用户的文案：GitKit 不做本地化，App 侧按 `GitFailureReason` 映射成中文提示。
public enum GitError: Error, Sendable, Equatable, CustomStringConvertible {
    /// 配置的 git 路径不存在或不可执行。
    case executableNotFound(URL)
    /// `Process.run()` 失败。
    case launchFailed(String)
    /// 超过 `GitRunOptions.timeout`，进程已被终止。
    case timedOut(arguments: [String], after: Duration)
    /// 标准输出超过 `GitRunOptions.outputLimit`，进程已被终止。
    case outputTooLarge(arguments: [String], limit: Int)
    /// git 以不被接受的退出码结束。
    case commandFailed(GitCommandFailure)

    /// git 报错时的分类；其他情形为 `nil`。
    public var reason: GitFailureReason? {
        if case .commandFailed(let failure) = self { return failure.reason }
        return nil
    }

    public var description: String {
        switch self {
        case .executableNotFound(let url):
            return "git executable not found at \(url.path)"
        case .launchFailed(let message):
            return "failed to launch git: \(message)"
        case .timedOut(let arguments, let duration):
            return "git \(arguments.joined(separator: " ")) timed out after \(duration)"
        case .outputTooLarge(let arguments, let limit):
            return "git \(arguments.joined(separator: " ")) printed more than \(limit) bytes"
        case .commandFailed(let failure):
            return failure.description
        }
    }
}

/// git 非零退出的细节。
public struct GitCommandFailure: Sendable, Equatable, CustomStringConvertible {
    public let arguments: [String]
    public let exitCode: Int32
    public let stderr: String
    public let reason: GitFailureReason

    public init(arguments: [String], exitCode: Int32, stderr: String) {
        self.arguments = arguments
        self.exitCode = exitCode
        self.stderr = stderr
        self.reason = GitFailureReason(classifying: stderr)
    }

    public var description: String {
        "git \(arguments.joined(separator: " ")) exited with \(exitCode): \(stderr.trimmingCharacters(in: .whitespacesAndNewlines))"
    }
}

/// 按 stderr 粗分 git 的失败原因。依赖 `LC_ALL=C`（`GitRunner` 固定设置），git 的提示才是英文原文。
public enum GitFailureReason: Sendable, Equatable {
    /// 目录不在 git 仓库里。
    case notARepository
    /// 引用 / 提交 / 路径解析失败。
    case badRevision
    /// 当前分支还没有任何提交（新建仓库）。
    case noCommitsYet
    /// 远端认证失败或需要交互输入凭据（`GIT_TERMINAL_PROMPT=0` 下直接失败）。
    case authenticationFailed
    /// `index.lock` 等锁文件已存在：另一个 git 进程在写，或上次异常退出留下了锁。
    case lockFileExists
    /// `/usr/bin/git` 是 xcrun 的垫片：没装 Xcode Command Line Tools 时它报
    /// `xcrun: error: invalid active developer path` 一类错误，而不是 git 自己的输出。
    case developerToolsMissing
    /// `git branch -d` 删除还没合并的分支（需要 `-D` 强制删除）。
    case branchNotFullyMerged
    /// 推送被拒绝：远端有本地没有的提交（non-fast-forward / fetch first），
    /// 或 `--force-with-lease` 发现远端已被别人改过（stale info）。
    case pushRejected
    /// 切分支 / 合并 / 应用 stash 会覆盖工作区里未提交的改动。
    case localChangesWouldBeOverwritten
    /// 没有可提交的内容。
    case nothingToCommit
    /// 没配 `user.name` / `user.email`，git 又不肯（或没法）自己猜：「Please tell me who you are」
    /// 「Author identity unknown」，以及 `user.useConfigOnly` 下的「no email was given」。
    case identityUnknown
    /// 其他。
    case generic

    public init(classifying stderr: String) {
        let text = stderr.lowercased()
        func has(_ needles: String...) -> Bool { needles.contains { text.contains($0) } }

        if has("xcrun: error", "invalid active developer path", "no developer tools were found", "xcode-select: note") {
            self = .developerToolsMissing
        } else if has("not a git repository") {
            self = .notARepository
        } else if has(
            "please tell me who you are",
            "author identity unknown",
            "committer identity unknown",
            "unable to auto-detect email address",
            "empty ident name",
            "was given and auto-detection is disabled"
        ) {
            self = .identityUnknown
        } else if has("does not have any commits yet") {
            self = .noCommitsYet
        } else if has(".lock': file exists", "another git process seems to be running") {
            self = .lockFileExists
        } else if has(
            "authentication failed",
            "could not read username",
            "could not read password",
            "terminal prompts disabled",
            "permission denied (publickey",
            "invalid username or password",
            "http basic: access denied"
        ) {
            self = .authenticationFailed
        } else if has("is not fully merged") {
            self = .branchNotFullyMerged
        } else if has("would be overwritten by", "your local changes would be overwritten") {
            self = .localChangesWouldBeOverwritten
        } else if has("[rejected]", "non-fast-forward", "stale info", "fetch first", "updates were rejected") {
            self = .pushRejected
        } else if has("nothing to commit", "no changes added to commit", "nothing added to commit") {
            self = .nothingToCommit
        } else if has(
            "bad revision",
            "unknown revision or path not in the working tree",
            "ambiguous argument",
            "bad object",
            "invalid object name",
            "needed a single revision",
            "not a valid object name"
        ) {
            self = .badRevision
        } else {
            self = .generic
        }
    }
}

/// 解析器遇到不认识的输出时抛出。正常 git 输出不该触发；出现说明 flag 与解析器不匹配或 git 版本行为变化。
public struct GitParseError: Error, Sendable, Equatable, CustomStringConvertible {
    public let parser: String
    public let message: String
    public let record: String

    public init(parser: String, message: String, record: String) {
        self.parser = parser
        self.message = message
        self.record = record
    }

    public var description: String { "\(parser): \(message) in record \(record.debugDescription)" }
}
