import Foundation

/// 执行 git 命令的入口：`Foundation.Process` 的异步封装。
///
/// 每次 `run` / `start` 起一个独立的 git 进程。环境变量按下面的顺序叠加（后者覆盖前者）：
/// 1. 当前进程环境（保留 PATH、SSH_AUTH_SOCK 等，hooks / LFS / credential helper 依赖它们），
///    但去掉 `GIT_DIR` / `GIT_WORK_TREE` / `GIT_INDEX_FILE` 这类会把命令重定向到别处的变量；
/// 2. 固定项：`LC_ALL=C`、`LANG=C`（git 的提示与错误信息不翻译，解析器和错误分类才稳定）、
///    `GIT_TERMINAL_PROMPT=0`（没有终端可交互，凭据缺失时直接失败而不是挂住）；
/// 3. `GitRunner.environment`（整个 runner 共享，如测试隔离用的 `GIT_CONFIG_GLOBAL` / `HOME`，
///    以后的 `GIT_ASKPASS`）；
/// 4. `GitRunOptions.environment`（单次调用）。
///
/// 读命令应把 `GitRunOptions.optionalLocks` 设为 `false`（即 `GIT_OPTIONAL_LOCKS=0`），
/// 避免后台刷新 `status` 时抢 `index.lock`，跟用户在终端里的写操作打架。
public struct GitRunner: Sendable {
    /// 默认用系统 git。设置里可以改成 Homebrew 等其他路径（见计划 D2）。
    ///
    /// macOS 固定用系统的（界面里另有检测与设置）；别的平台从 `PATH` 里找，找不到时仍给出惯用路径，由启动时报错。
    #if canImport(Darwin)
    public static let defaultExecutableURL = URL(fileURLWithPath: "/usr/bin/git")
    #else
    public static let defaultExecutableURL = executableURL(searching: searchPath)
    #endif

    /// `PATH` 里的第一个 git。ugit-core 用它：调用方原来跑的就是 `PATH` 里的 git，换一个的话系统级配置
    /// （credential helper 等）会跟着变。
    public static func executableURL(searching path: String?) -> URL {
        #if os(Windows)
        let separator: Character = ";", program = "git.exe", usual = #"C:\Program Files\Git\cmd"#
        #else
        let separator: Character = ":", program = "git", usual = "/usr/local/bin:/usr/bin:/bin"
        #endif
        for directory in (path ?? usual).split(separator: separator) where SystemFiles.isAbsolute(String(directory)) {
            let candidate = "\(directory)/\(program)"
            if FileManager.default.isExecutableFile(atPath: candidate) { return URL(fileURLWithPath: candidate) }
        }
        #if os(Windows)
        return URL(fileURLWithPath: "\(usual)/\(program)")
        #else
        return URL(fileURLWithPath: "/usr/bin/git")
        #endif
    }

    /// 当前进程的 `PATH`；Windows 上变量名不分大小写，通常写成 `Path`。
    public static var searchPath: String? {
        let environment = ProcessInfo.processInfo.environment
        return environment["PATH"] ?? environment.first { $0.key.uppercased() == "PATH" }?.value
    }

    /// 从继承的环境里剔除的变量：它们会让 git 操作别的仓库或别的 index。
    static let strippedInheritedVariables: Set<String> = [
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES", "GIT_NAMESPACE", "GIT_PREFIX",
    ]

    public var executableURL: URL
    /// 只读命令（`GitRunOptions.optionalLocks == false`）直接运行的 git，`nil` 时同 `executableURL`。
    ///
    /// `/usr/bin/git` 是 xcrun 垫片，每次都要先找一遍开发者目录才 exec 真正的 git，一个进程多花约 6 ms
    /// （`git --version` 10 → 4 ms），而一次刷新要起近十个进程。垫片还会往环境里塞 `SDKROOT` / `CPATH` /
    /// `LIBRARY_PATH` / `MANPATH`，用户的 hooks 可能靠它们编译东西，所以写命令照旧走 `executableURL`。
    /// 文件不在了（换了 Xcode）就退回 `executableURL`。
    public var readOnlyExecutableURL: URL?
    /// 叠加在进程环境之上的变量，对这个 runner 发起的所有命令生效。
    public var environment: [String: String]
    /// `false` 时 git 留在本进程的进程组里：调用方终止这一组，git 和它起的 hook 也一起停，不会在报了超时之后还把活干完。
    /// ugit-core 用；此时取消只终止 git 自己。
    public var usesOwnProcessGroup = true

    public init(executableURL: URL = GitRunner.defaultExecutableURL, environment: [String: String] = [:]) {
        self.executableURL = executableURL
        self.environment = environment
    }

    /// 运行一条 git 命令并等它结束。
    ///
    /// 所在 Task 被取消时会终止 git 进程并抛出 `CancellationError`；
    /// 退出码不在 `acceptedExitCodes` 里时抛出 `GitError.commandFailed`。
    @discardableResult
    public func run(
        _ arguments: [String],
        in directory: URL? = nil,
        options: GitRunOptions = GitRunOptions()
    ) async throws -> GitOutput {
        try Task.checkCancellation()
        return try await start(arguments, in: directory, options: options).output()
    }

    /// 启动 git 进程但不等待，调用方可以边读 `stderrLines`（如 `--progress`）边等 `output()`。
    public func start(
        _ arguments: [String],
        in directory: URL? = nil,
        options: GitRunOptions = GitRunOptions()
    ) throws -> GitExecution {
        let executable = executable(for: options)
        guard FileManager.default.isExecutableFile(atPath: executable.path) else {
            throw GitError.executableNotFound(executable)
        }
        return try GitExecution(
            executableURL: executable,
            arguments: arguments,
            directory: directory,
            environment: resolvedEnvironment(for: options),
            ownProcessGroup: usesOwnProcessGroup,
            options: options
        )
    }

    /// 这次调用实际运行哪个 git（拆出来便于单测）。
    func executable(for options: GitRunOptions) -> URL {
        guard !options.optionalLocks, let direct = readOnlyExecutableURL,
              FileManager.default.isExecutableFile(atPath: direct.path)
        else { return executableURL }
        return direct
    }

    /// 最终传给子进程的环境（拆出来便于单测）。
    func resolvedEnvironment(
        for options: GitRunOptions,
        inherited: [String: String] = ProcessInfo.processInfo.environment
    ) -> [String: String] {
        var env = inherited.filter { !Self.strippedInheritedVariables.contains($0.key) }
        env["LC_ALL"] = "C"
        env["LANG"] = "C"
        env["LANGUAGE"] = nil
        env["GIT_TERMINAL_PROMPT"] = "0"
        if !options.optionalLocks {
            env["GIT_OPTIONAL_LOCKS"] = "0"
        }
        env.merge(environment) { $1 }
        env.merge(options.environment) { $1 }
        return env
    }
}

/// 单次调用的选项。
public struct GitRunOptions: Sendable {
    /// 只对这一次调用生效的额外环境变量。
    public var environment: [String: String]
    /// 写进 git 标准输入的数据；`nil` 时标准输入接 `/dev/null`。
    public var standardInput: Data?
    /// 超时后终止进程并抛出 `GitError.timedOut`；`nil` 表示不限时。
    public var timeout: Duration?
    /// `false` 时设置 `GIT_OPTIONAL_LOCKS=0`，读命令不去刷新 index。
    public var optionalLocks: Bool
    /// 视为成功的退出码。`git diff --no-index` 有差异时退出码是 1，就需要把 1 加进来。
    public var acceptedExitCodes: Set<Int32>
    /// 标准输出最多收多少字节，超出就终止进程并抛出 `GitError.outputTooLarge`；`nil` 表示不限。
    public var outputLimit: Int?
    /// 标准错误并进标准输出，按 git 写出的先后排（`stderr` 为空）。输出要原样给人看时用。
    public var mergesErrorOutput = false

    public init(
        environment: [String: String] = [:],
        standardInput: Data? = nil,
        timeout: Duration? = nil,
        optionalLocks: Bool = true,
        acceptedExitCodes: Set<Int32> = [0],
        outputLimit: Int? = nil
    ) {
        self.environment = environment
        self.standardInput = standardInput
        self.timeout = timeout
        self.optionalLocks = optionalLocks
        self.acceptedExitCodes = acceptedExitCodes
        self.outputLimit = outputLimit
    }

    /// 只读命令的默认选项：不抢可选锁。
    public static let readOnly = GitRunOptions(optionalLocks: false)
}

/// 一次 git 调用的完整输出。
public struct GitOutput: Sendable, Equatable {
    public let arguments: [String]
    public let exitCode: Int32
    public let stdout: Data
    public let stderr: Data

    public init(arguments: [String], exitCode: Int32, stdout: Data, stderr: Data) {
        self.arguments = arguments
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    /// 标准输出按 UTF-8 解码（非法字节替换为 U+FFFD）。
    public var stdoutString: String { String(decoding: stdout, as: UTF8.self) }
    public var stderrString: String { String(decoding: stderr, as: UTF8.self) }

    /// 去掉首尾空白的标准输出，适合 `rev-parse` 这类单值命令。
    public var trimmedStdout: String { stdoutString.trimmingCharacters(in: .whitespacesAndNewlines) }
}
