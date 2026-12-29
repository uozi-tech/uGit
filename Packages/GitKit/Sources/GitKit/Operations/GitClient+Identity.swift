import Foundation

/// 写 git 配置时落在哪一层。
public enum GitConfigScope: Sendable, Hashable {
    /// 用户级（`git config --global`，即 `~/.gitconfig` 或 `GIT_CONFIG_GLOBAL` 指向的文件）。
    case global
    /// 只对这个仓库（`git config --local`，`<公共 git 目录>/config`）。
    case repository
}

/// 提交署名用的 `user.name` / `user.email`。
public struct GitIdentity: Sendable, Equatable {
    public var name: String?
    public var email: String?

    public init(name: String? = nil, email: String? = nil) {
        self.name = name
        self.email = email
    }

    /// 两项都有非空白的值。
    public var isComplete: Bool {
        !(name ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !(email ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

/// 身份（`user.*`）、默认分支名与新建仓库：设置页的「Git 身份」、提交前的身份检查、新建仓库流程用。
extension GitClient {
    /// 一定不在任何仓库里的目录：不给仓库时在这里跑 `git config` / `git var`，读到的只有系统级 + 用户级配置，
    /// 不会因为 App 的工作目录碰巧在某个仓库里而混进那个仓库的本地配置。
    public static let neutralDirectory = URL(fileURLWithPath: "/", isDirectory: true)

    /// 读一项配置。
    ///
    /// - `scope == nil`：git 实际生效的值（系统 → 用户 → 仓库 → `include`，后者覆盖前者）；`repository == nil` 时只看系统与用户级。
    /// - `.global` / `.repository`：只读那一层的文件（设置页显示用户级里真正写了什么）。
    /// - Returns: 没设置时为 `nil`。
    public func configValue(_ key: String, scope: GitConfigScope?, in repository: URL?) async throws -> String? {
        var arguments = ["config"]
        if let scope { arguments.append(scope.flag) }
        arguments += ["--get", key]
        let output = try await runner.run(arguments, in: repository ?? Self.neutralDirectory,
                                          options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1]))
        return output.exitCode == 0 ? output.trimmedStdout : nil
    }

    /// 写一项配置；`value` 为 `nil` 或全空白时删掉这一项（本来就没有也不报错）。
    public func setConfigValue(_ key: String, _ value: String?, scope: GitConfigScope, in repository: URL?) async throws {
        let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let directory = repository ?? Self.neutralDirectory
        if trimmed.isEmpty {
            // `--unset` 在这一项不存在时以 5 退出。
            try await runner.run(["config", scope.flag, "--unset-all", key], in: directory,
                                 options: GitRunOptions(acceptedExitCodes: [0, 5]))
        } else {
            try await runner.run(["config", scope.flag, key, trimmed], in: directory)
        }
    }

    /// 配置里的 `user.name` / `user.email`（`git config --get`）。参数含义同 `configValue(_:scope:in:)`。
    public func configuredIdentity(scope: GitConfigScope? = nil, in repository: URL?) async throws -> GitIdentity {
        GitIdentity(
            name: try await configValue("user.name", scope: scope, in: repository),
            email: try await configValue("user.email", scope: scope, in: repository)
        )
    }

    /// 同时写 `user.name` 与 `user.email`（空值即删除该项）。
    public func setIdentity(_ identity: GitIdentity, scope: GitConfigScope, in repository: URL?) async throws {
        try await setConfigValue("user.name", identity.name, scope: scope, in: repository)
        try await setConfigValue("user.email", identity.email, scope: scope, in: repository)
    }

    /// 提交时 git 能不能拿到「明确给出的」作者与提交者身份（配置或 `GIT_AUTHOR_*` / `GIT_COMMITTER_*` 环境变量）。
    ///
    /// 只看 `git config --get user.*` 不够：git 在没配置时会拿系统用户名和主机名自己拼一个
    /// （`Jacky <jacky@MacBook.local>`）并照常提交，用户事后才发现署名不对。这里用
    /// `git -c user.useConfigOnly=true var GIT_AUTHOR_IDENT`（以及 COMMITTER）关掉猜测：缺了就以 128 退出、
    /// 报「Please tell me who you are」。环境变量给出的身份照样算数（测试与 CI 常这样设）。
    public func hasExplicitIdentity(in repository: URL?) async throws -> Bool {
        for variable in ["GIT_AUTHOR_IDENT", "GIT_COMMITTER_IDENT"] {
            let arguments = ["-c", "user.useConfigOnly=true", "var", variable]
            let output = try await runner.run(arguments, in: repository ?? Self.neutralDirectory,
                                              options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 128]))
            guard output.exitCode == 0 else {
                let failure = GitCommandFailure(arguments: arguments, exitCode: output.exitCode, stderr: output.stderrString)
                if failure.reason == .identityUnknown { return false }
                throw GitError.commandFailed(failure)
            }
        }
        return true
    }

    /// 新建仓库时默认的分支名：生效的 `init.defaultBranch`（系统 + 用户级），没配时为 `nil`。
    public func defaultInitialBranch() async throws -> String? {
        let value = try await configValue("init.defaultBranch", scope: nil, in: nil)
        return value?.isEmpty == false ? value : nil
    }

    /// `git check-ref-format --branch`，不需要仓库（新建仓库前校验分支名）。
    public func isValidBranchName(_ name: String) async -> Bool {
        await isValidBranchName(name, in: Self.neutralDirectory)
    }

    /// 在已存在的目录里 `git init --initial-branch=<分支>`。目录里已有的文件不动。
    public func initRepository(at directory: URL, initialBranch: String) async throws {
        try await runner.run(["init", "--quiet", "--initial-branch=\(initialBranch)"], in: directory)
    }
}

extension GitConfigScope {
    var flag: String {
        switch self {
        case .global: "--global"
        case .repository: "--local"
        }
    }
}
