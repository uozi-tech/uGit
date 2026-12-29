import Foundation

/// 写操作的结果：完成，或因冲突停下（merge / rebase / cherry-pick / stash pop）。
public enum GitMergeOutcome: Sendable, Equatable {
    case completed
    /// 有未解决的冲突，操作停在中途（merge / rebase 等待继续或中止；stash pop 冲突时 stash 保留）。
    case conflicts([String])
}

/// 解决冲突时选哪一边。
public enum GitConflictSide: Sendable {
    /// `--ours`：当前分支（rebase 时是**上游**那一边，git 的约定）。
    case ours
    /// `--theirs`：被合并进来的一边（rebase 时是正在重放的提交）。
    case theirs
}

/// 网络命令（fetch / pull / push / clone）的附加选项。所有网络命令都经 `GitClient.runNetwork` 这一个入口，
/// 这里的选项在那里统一变成参数和环境变量。
public struct GitNetworkOptions: Sendable {
    /// 叠加到这次调用的环境变量（`GIT_ASKPASS` 等，见 App 的凭据代理）。
    public var environment: [String: String]
    /// 进度回调（在后台线程调用）。
    public var progress: (@Sendable (GitProgress) -> Void)?
    /// 跳过用户配置的 credential helper：这次调用加 `-c credential.helper=`。
    ///
    /// git 先问 credential helper（如 osxkeychain），helper 给不出才走 `GIT_ASKPASS`。helper 里存着过期密码时，
    /// git 会先拿它失败一次（还会让 helper 把它删掉），根本轮不到 askpass。App 确认这次的 remote 有对应的
    /// 托管账号时打开它，让凭据只走 askpass → 账号。值为空的 `credential.helper` 会清空之前（系统 / 全局 /
    /// 仓库）配置的整个 helper 列表（git 2.9+），命令行 `-c` 又是最后读的，所以一定生效；
    /// 只影响这一次进程，不改任何配置文件。
    public var skipsCredentialHelpers: Bool

    public init(
        environment: [String: String] = [:],
        skipsCredentialHelpers: Bool = false,
        progress: (@Sendable (GitProgress) -> Void)? = nil
    ) {
        self.environment = environment
        self.skipsCredentialHelpers = skipsCredentialHelpers
        self.progress = progress
    }

    /// 放在子命令之前的全局参数。
    public var globalArguments: [String] {
        skipsCredentialHelpers ? ["-c", "credential.helper="] : []
    }
}

/// 写命令。都不带 `readOnly`（要正常拿锁）；会打开编辑器的命令统一设 `GIT_EDITOR=true`
/// （保留 git 准备好的说明，不阻塞）。
///
/// 路径参数一律走 `--pathspec-from-file=- --pathspec-file-nul` + 全局 `--literal-pathspecs`：
/// 文件名里的 `*`、`[`、`:` 不会被当成通配 / 魔法前缀，路径再多也不会超出参数长度上限。
extension GitClient {
    static let nonInteractiveEditor = ["GIT_EDITOR": "true", "GIT_SEQUENCE_EDITOR": "true", "GIT_MERGE_AUTOEDIT": "no"]

    private func pathspecOptions(_ paths: [String], environment: [String: String] = [:]) -> GitRunOptions {
        var data = Data()
        for path in paths {
            data.append(contentsOf: path.utf8)
            data.append(0)
        }
        return GitRunOptions(environment: environment, standardInput: data)
    }

    private static let literal = ["--literal-pathspecs"]
    private static let pathspecStdin = ["--pathspec-from-file=-", "--pathspec-file-nul"]

    // MARK: - 暂存

    /// 暂存整个文件（含删除）。
    public func stage(paths: [String], in repository: URL) async throws {
        guard !paths.isEmpty else { return }
        try await runner.run(Self.literal + ["add", "--all"] + Self.pathspecStdin, in: repository, options: pathspecOptions(paths))
    }

    /// 暂存全部改动（含未跟踪）。
    public func stageAll(in repository: URL) async throws {
        try await runner.run(["add", "--all"], in: repository)
    }

    /// 取消暂存。没有 HEAD（还没有提交）时改用 `git rm --cached`。
    public func unstage(paths: [String], in repository: URL) async throws {
        guard !paths.isEmpty else { return }
        if try await hasHead(in: repository) {
            try await runner.run(Self.literal + ["restore", "--staged"] + Self.pathspecStdin, in: repository, options: pathspecOptions(paths))
        } else {
            try await runner.run(Self.literal + ["rm", "--cached", "-r", "--quiet", "--ignore-unmatch"] + Self.pathspecStdin, in: repository, options: pathspecOptions(paths))
        }
    }

    public func unstageAll(in repository: URL) async throws {
        if try await hasHead(in: repository) {
            try await runner.run(["restore", "--staged", ":/"], in: repository)
        } else {
            try await runner.run(["rm", "--cached", "-r", "--quiet", "--ignore-unmatch", "."], in: repository)
        }
    }

    /// 应用补丁（`GitPatchBuilder` 生成）。
    ///
    /// - `toIndex`：`--cached`，只改暂存区（按行暂存 / 取消暂存）；`false` 时只改工作区（按行丢弃）。
    /// - `--whitespace=nowarn`：覆盖 `apply.whitespace=error`，否则带行尾空格的行会被拒绝。
    /// - `-c apply.ignoreWhitespace=no`：覆盖用户配置，空白差异必须精确匹配。
    public func applyPatch(_ patch: String, toIndex: Bool, reverse: Bool, in repository: URL) async throws {
        var arguments = ["-c", "apply.ignoreWhitespace=no", "apply", "--whitespace=nowarn"]
        if toIndex { arguments.append("--cached") }
        if reverse { arguments.append("--reverse") }
        arguments.append("-")
        try await runner.run(arguments, in: repository, options: GitRunOptions(standardInput: Data(patch.utf8)))
    }

    /// 丢弃工作区里已跟踪文件的改动（恢复成暂存区里的样子）。未跟踪文件由调用方移到废纸篓。
    public func discardWorkingTreeChanges(paths: [String], in repository: URL) async throws {
        guard !paths.isEmpty else { return }
        try await runner.run(Self.literal + ["restore", "--worktree"] + Self.pathspecStdin, in: repository, options: pathspecOptions(paths))
    }

    public func hasHead(in repository: URL) async throws -> Bool {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 1]
        let output = try await runner.run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: repository, options: options)
        return output.exitCode == 0
    }

    // MARK: - 提交

    /// 提交。说明走标准输入（`-F -`），不受 shell 转义与长度限制。
    ///
    /// - 默认不传 `--no-verify`：hooks 照常运行，失败时 `GitError.commandFailed` 里带着 hook 的输出；
    ///   只有用户在提交框选了「跳过提交钩子」（`noVerify`，仅这一次）才加，跳过 pre-commit / commit-msg；
    /// - 不传 `--no-gpg-sign` / `-S`：签名完全按用户配置（`commit.gpgsign`、`gpg.format` 等）透传；
    /// - `--cleanup=whitespace`：覆盖 `commit.cleanup`，保留以 `#` 开头的行（见 `GitCommitMessage`）。
    /// - Returns: 新提交的 sha。
    @discardableResult
    public func commit(message: String, amend: Bool = false, allowEmpty: Bool = false, signoff: Bool = false,
                       noVerify: Bool = false, environment: [String: String] = [:], in repository: URL) async throws -> String {
        var arguments = ["commit", "-F", "-", "--cleanup=whitespace"]
        if amend { arguments.append("--amend") }
        if allowEmpty { arguments.append("--allow-empty") }
        // `Signed-off-by: 提交者` 由 git 按提交者身份追加（已有同一行时不重复）。
        if signoff { arguments.append("--signoff") }
        if noVerify { arguments.append("--no-verify") }
        // 「nothing to commit」等提示 git 写在标准输出：失败时把两路输出拼起来，分类与展示都要用。
        let output = try await runner.run(arguments, in: repository, options: GitRunOptions(
            environment: environment, standardInput: Data(message.utf8), acceptedExitCodes: Set(0...255)
        ))
        if output.exitCode != 0 {
            let combined = [output.stderrString, output.stdoutString]
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: "\n")
            throw GitError.commandFailed(GitCommandFailure(arguments: arguments, exitCode: output.exitCode, stderr: combined))
        }
        return try await runner.run(["rev-parse", "HEAD"], in: repository, options: .readOnly).trimmedStdout
    }

    /// HEAD 的完整提交说明（amend 时回填编辑区），去掉末尾换行。
    public func headMessage(in repository: URL) async throws -> String {
        var message = try await runner.run(["log", "-1", "--format=%B", "--no-show-signature", "--no-color", "HEAD"], in: repository, options: .readOnly).stdoutString
        // `%B` 后 tformat 还会补一个换行。
        while message.last?.isNewline == true { message.removeLast() }
        return message
    }

    // MARK: - 分支与 tag

    public func tags(in repository: URL) async throws -> [GitTag] {
        try GitTagParser.parse(try await runner.run(GitTagParser.arguments, in: repository, options: .readOnly).stdout)
    }

    /// `git check-ref-format --branch`：分支名是否合法。
    public func isValidBranchName(_ name: String, in repository: URL) async -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-") else { return false }
        let output = try? await runner.run(["check-ref-format", "--branch", name], in: repository, options: .readOnly)
        return output != nil
    }

    /// 新建分支；`checkout` 时顺便切过去（`switch -c`）。
    public func createBranch(_ name: String, startPoint: String? = nil, checkout: Bool, in repository: URL) async throws {
        var arguments = checkout ? ["switch", "--quiet", "--no-guess", "-c", name] : ["branch", name]
        if let startPoint { arguments.append(startPoint) }
        try await runner.run(arguments, in: repository)
    }

    public func renameBranch(_ name: String, to newName: String, in repository: URL) async throws {
        try await runner.run(["branch", "-m", name, newName], in: repository)
    }

    /// 删除本地分支。`force == false` 时没合并的分支会失败（`GitFailureReason.branchNotFullyMerged`）。
    public func deleteBranch(_ name: String, force: Bool, in repository: URL) async throws {
        try await runner.run(["branch", force ? "-D" : "-d", name], in: repository)
    }

    /// 切到本地分支。`--no-guess`：不要因为同名远端分支而自动建分支（远端分支走 `switchToRemoteBranch`）。
    public func switchBranch(_ name: String, in repository: URL) async throws {
        try await runner.run(["switch", "--quiet", "--no-guess", name], in: repository)
    }

    /// 检出远端分支：已有同名本地分支就切过去，否则新建一个跟踪它的本地分支。
    public func switchToRemoteBranch(remote: String, branch: String, in repository: URL) async throws {
        let local = try await runner.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(branch)"], in: repository,
            options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1])
        )
        if local.exitCode == 0 {
            try await switchBranch(branch, in: repository)
        } else {
            try await runner.run(["switch", "--quiet", "--no-guess", "--track", "-c", branch, "\(remote)/\(branch)"], in: repository)
        }
    }

    /// 分离头指针检出某个提交。
    public func checkoutDetached(_ revision: String, in repository: URL) async throws {
        try await runner.run(["switch", "--quiet", "--detach", revision], in: repository)
    }

    // MARK: - 合并 / 变基

    /// `git merge --no-edit <branch>`。冲突时返回 `.conflicts`（合并停在进行中）。
    public func merge(_ branch: String, in repository: URL) async throws -> GitMergeOutcome {
        try await runAllowingConflicts(["merge", "--no-edit", branch], in: repository, environment: Self.nonInteractiveEditor)
    }

    /// `git merge --squash <branch>`：把改动放进暂存区但不提交，由用户写说明后提交。
    public func squashMerge(_ branch: String, in repository: URL) async throws -> GitMergeOutcome {
        try await runAllowingConflicts(["merge", "--squash", branch], in: repository, environment: Self.nonInteractiveEditor)
    }

    /// `git rebase <upstream>`。冲突时返回 `.conflicts`（rebase 停在进行中）。
    public func rebase(onto upstream: String, in repository: URL) async throws -> GitMergeOutcome {
        try await runAllowingConflicts(["rebase", upstream], in: repository, environment: Self.nonInteractiveEditor)
    }

    /// 继续进行中的操作。merge 等价于提交（用 `MERGE_MSG`）；rebase / cherry-pick / revert 走 `--continue`。
    public func continueOperation(_ kind: GitOperationState.Kind, in repository: URL) async throws -> GitMergeOutcome {
        let arguments: [String] = switch kind {
        case .merge: ["commit", "--no-edit", "--cleanup=strip"]
        case .rebase: ["rebase", "--continue"]
        case .cherryPick: ["cherry-pick", "--continue"]
        case .revert: ["revert", "--continue"]
        }
        return try await runAllowingConflicts(arguments, in: repository, environment: Self.nonInteractiveEditor)
    }

    public func abortOperation(_ kind: GitOperationState.Kind, in repository: URL) async throws {
        let arguments: [String] = switch kind {
        case .merge: ["merge", "--abort"]
        case .rebase: ["rebase", "--abort"]
        case .cherryPick: ["cherry-pick", "--abort"]
        case .revert: ["revert", "--abort"]
        }
        try await runner.run(arguments, in: repository)
    }

    /// rebase 时跳过当前提交。
    public func skipRebaseCommit(in repository: URL) async throws -> GitMergeOutcome {
        try await runAllowingConflicts(["rebase", "--skip"], in: repository, environment: Self.nonInteractiveEditor)
    }

    /// 未合并（冲突）的文件。
    public func conflictedPaths(in repository: URL) async throws -> [String] {
        let output = try await runner.run(
            ["-c", "core.quotePath=false", "diff", "--name-only", "-z", "--diff-filter=U"],
            in: repository, options: .readOnly
        )
        return output.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// 选一边解决冲突。被选的一边是「删除」时（如 `deleted by them` 选 theirs）删掉文件。
    public func resolveConflict(path: String, side: GitConflictSide, kind: GitConflictKind, in repository: URL) async throws {
        let deletedOnChosenSide: Bool = switch (side, kind) {
        case (.ours, .deletedByUs), (.theirs, .deletedByThem), (_, .bothDeleted): true
        case (.ours, .addedByThem), (.theirs, .addedByUs): true
        default: false
        }
        if deletedOnChosenSide {
            try await runner.run(Self.literal + ["rm", "--quiet", "--ignore-unmatch", "--"] + [path], in: repository)
        } else {
            try await runner.run(Self.literal + ["checkout", side == .ours ? "--ours" : "--theirs", "--", path], in: repository)
            try await stage(paths: [path], in: repository)
        }
    }

    /// 标记已解决：把工作区当前内容（或删除）加入暂存区。
    public func markResolved(paths: [String], in repository: URL) async throws {
        try await stage(paths: paths, in: repository)
    }

    /// 跑一条可能因冲突停下的命令：非零退出时若存在未合并文件则返回 `.conflicts`，否则抛原错误。
    func runAllowingConflicts(_ arguments: [String], in repository: URL, environment: [String: String]) async throws -> GitMergeOutcome {
        do {
            try await runner.run(arguments, in: repository, options: GitRunOptions(environment: environment))
            return .completed
        } catch let error as GitError {
            guard case .commandFailed = error else { throw error }
            let conflicts = (try? await conflictedPaths(in: repository)) ?? []
            if conflicts.isEmpty { throw error }
            return .conflicts(conflicts)
        }
    }

    // MARK: - Stash

    public func stashes(in repository: URL) async throws -> [GitStashEntry] {
        let output = try await runner.run(GitStashParser.arguments, in: repository, options: .readOnly)
        return try GitStashParser.parse(output.stdout)
    }

    /// 储藏当前改动（含未跟踪文件）。没有改动可储藏时返回 `nil`；否则返回新 stash 的 sha。
    ///
    /// - `paths` 非空时只储藏这些路径（更改页「储藏所选文件」），其余改动原样留在工作区和暂存区。
    /// - `keepIndex`（`--keep-index`）：已暂存的改动照样存进储藏，但仍留在暂存区和工作区（只收走未暂存的部分）。
    ///   **只在不带路径时生效**：`--keep-index` 加 pathspec、而 pathspec 里有未跟踪文件时，git 在「把暂存区放回去」
    ///   那一步报 `pathspec did not match`（Apple Git 2.54 实测），此时储藏已经建好、暂存区却被清空。
    ///   带路径时这里直接不传这个 flag。
    @discardableResult
    public func stashPush(message: String?, includeUntracked: Bool = true, keepIndex: Bool = false,
                          paths: [String] = [], in repository: URL) async throws -> String? {
        let before = try? await runner.run(["rev-parse", "--verify", "--quiet", "refs/stash"], in: repository,
                                           options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1]))
        let arguments = Self.stashPushArguments(message: message, includeUntracked: includeUntracked,
                                                keepIndex: keepIndex, limitedToPaths: !paths.isEmpty)
        if paths.isEmpty {
            try await runner.run(arguments, in: repository)
        } else {
            try await runner.run(Self.literal + arguments + Self.pathspecStdin, in: repository, options: pathspecOptions(paths))
        }
        let after = try await runner.run(["rev-parse", "--verify", "--quiet", "refs/stash"], in: repository,
                                         options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1]))
        let sha = after.trimmedStdout
        guard after.exitCode == 0, !sha.isEmpty, sha != before?.trimmedStdout else { return nil }
        return sha
    }

    /// `git stash push` 的参数（不含路径）。`--quiet`：成功时不往 stdout 写「Saved working directory…」。
    static func stashPushArguments(message: String?, includeUntracked: Bool, keepIndex: Bool, limitedToPaths: Bool) -> [String] {
        var arguments = ["stash", "push", "--quiet"]
        if includeUntracked { arguments.append("--include-untracked") }
        if keepIndex, !limitedToPaths { arguments.append("--keep-index") }
        if let message, !message.isEmpty { arguments += ["--message", message] }
        return arguments
    }

    /// stash 当前的位置（`stash@{n}` 的 n）。stash 栈是全仓库共享的，其他进程可能同时增删，
    /// 写操作前都按 sha 重新定位。找不到时抛 `badRevision`。
    public func stashIndex(of sha: String, in repository: URL) async throws -> Int {
        guard let entry = try await stashes(in: repository).first(where: { $0.sha == sha }) else {
            throw GitError.commandFailed(GitCommandFailure(arguments: ["stash", "list"], exitCode: 1, stderr: "fatal: bad revision '\(sha)': stash not found"))
        }
        return entry.index
    }

    /// 应用 stash（不删除）。冲突时返回 `.conflicts`。
    public func stashApply(sha: String, in repository: URL) async throws -> GitMergeOutcome {
        try await runAllowingConflicts(["stash", "apply", sha], in: repository, environment: [:])
    }

    /// 应用并删除 stash。冲突时 git 不删除 stash，返回 `.conflicts`。
    public func stashPop(sha: String, in repository: URL) async throws -> GitMergeOutcome {
        let index = try await stashIndex(of: sha, in: repository)
        return try await runAllowingConflicts(["stash", "pop", "stash@{\(index)}"], in: repository, environment: [:])
    }

    public func stashDrop(sha: String, in repository: URL) async throws {
        let index = try await stashIndex(of: sha, in: repository)
        try await runner.run(["stash", "drop", "--quiet", "stash@{\(index)}"], in: repository)
    }

    /// stash 的完整补丁：已跟踪部分（`<stash>^1..<stash>`）+ 未跟踪部分（`<stash>^3`，`-u` 时才有）。
    ///
    /// 不用 `git stash show --include-untracked`：它要 git 2.32+，而且实测 Apple Git 2.54 下
    /// 未跟踪部分不认 `--src-prefix` / `--dst-prefix`（输出没有前缀），解析不了。拆成两条普通 diff
    /// 走同一套 `GitDiffParser.options`。
    public func stashDiff(sha: String, in repository: URL) async throws -> [GitFileDiff] {
        let tracked = try await runner.run(
            GitDiffParser.globalOptions + ["diff"] + GitDiffParser.options + ["\(sha)^1", sha, "--"],
            in: repository, options: .readOnly
        )
        var files = try GitDiffParser.parse(tracked.stdout)
        let untrackedCommit = try await runner.run(
            ["rev-parse", "--verify", "--quiet", "\(sha)^3"], in: repository,
            options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1])
        )
        if untrackedCommit.exitCode == 0 {
            let untracked = try await runner.run(
                GitDiffParser.globalOptions + ["diff-tree", "-r", "-p", "--root", "--no-commit-id"]
                    + GitDiffParser.options + ["\(sha)^3", "--"],
                in: repository, options: .readOnly
            )
            files += try GitDiffParser.parse(untracked.stdout)
        }
        return files
    }

    // MARK: - 远端

    /// `git config --get <key>`；没设置时为 `nil`。
    public func configValue(_ key: String, in repository: URL) async throws -> String? {
        let output = try await runner.run(["config", "--get", key], in: repository,
                                          options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1]))
        return output.exitCode == 0 ? output.trimmedStdout : nil
    }

    /// `git fetch --progress --prune <remote>`；`remote == nil` 时 `--all`。
    public func fetch(remote: String?, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws {
        var arguments = ["fetch", "--progress", "--prune"]
        arguments.append(remote ?? "--all")
        try await runNetwork(arguments, in: repository, kind: .fetch, options: options)
    }

    /// `git fetch --progress <remote> <refspec>…`：取指定的 ref（如 PR 的 `refs/pull/<n>/head`），不 prune。
    public func fetch(remote: String, refspecs: [String], options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws {
        try await runNetwork(["fetch", "--progress", remote] + refspecs, in: repository, kind: .fetch, options: options)
    }

    /// `git pull --progress <remote> <branch>`。
    ///
    /// 用户没配置 `pull.rebase` 时显式传 `--no-rebase`（与 GitHub Desktop 一致；git 2.33+ 在分叉时
    /// 否则会直接报错要求选择方式）；配置了就尊重配置。冲突时返回 `.conflicts`。
    public func pull(remote: String, branch: String, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws -> GitMergeOutcome {
        var arguments = ["pull", "--progress"]
        if try await configValue("pull.rebase", in: repository) == nil {
            arguments.append("--no-rebase")
        }
        arguments += [remote, branch]
        var network = options
        network.environment.merge(Self.nonInteractiveEditor) { current, _ in current }
        do {
            try await runNetwork(arguments, in: repository, kind: .fetch, options: network)
            return .completed
        } catch let error as GitError {
            guard case .commandFailed = error else { throw error }
            let conflicts = (try? await conflictedPaths(in: repository)) ?? []
            if conflicts.isEmpty { throw error }
            return .conflicts(conflicts)
        }
    }

    /// `git push --progress <remote> refs/heads/<local>:refs/heads/<remoteBranch>`。
    ///
    /// - `setUpstream`：`--set-upstream`，没有上游的分支第一次推送时用；
    /// - `force`：`--force-with-lease`，只有远端仍是本地记录的样子时才覆盖。
    /// - `followTags`：`--follow-tags`，顺带推送指向这次推送的提交的**附注** tag（轻量 tag 不带，同 git 的规则）。
    public func push(
        remote: String,
        localBranch: String,
        remoteBranch: String? = nil,
        setUpstream: Bool = false,
        force: Bool = false,
        followTags: Bool = false,
        options: GitNetworkOptions = GitNetworkOptions(),
        in repository: URL
    ) async throws {
        var arguments = ["push", "--progress"]
        if setUpstream { arguments.append("--set-upstream") }
        if force { arguments.append("--force-with-lease") }
        if followTags { arguments.append("--follow-tags") }
        arguments += [remote, "refs/heads/\(localBranch):refs/heads/\(remoteBranch ?? localBranch)"]
        try await runNetwork(arguments, in: repository, kind: .push, options: options)
    }

    /// 删除远端分支（`git push <remote> --delete <branch>`）。
    public func deleteRemoteBranch(remote: String, branch: String, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws {
        try await runNetwork(["push", "--progress", remote, "--delete", "refs/heads/\(branch)"], in: repository, kind: .push, options: options)
    }

    /// `git clone --progress <url> <destination>`。目标目录必须不存在或为空。
    public func clone(url: String, to destination: URL, options: GitNetworkOptions = GitNetworkOptions()) async throws {
        try await runNetwork(["clone", "--progress", "--", url, destination.path], in: destination.deletingLastPathComponent(), kind: .clone, options: options)
    }

    /// 跑网络命令：边读 stderr 边汇报进度，结束后按退出码抛错。网络命令的唯一入口（`GitNetworkOptions` 在这里生效）。
    ///
    /// 要进度时另设 `GIT_LFS_PROGRESS`：git-lfs 在没有终端时不打进度条，改为把每个对象的进度写进这个文件，
    /// 这里边跑边读，并进同一个进度回调（阶段名「Downloading LFS objects」等，见 `GitLFSProgressLine`）。
    func runNetwork(_ arguments: [String], in directory: URL, kind: GitProgressAggregator.Kind, options: GitNetworkOptions) async throws {
        var environment = options.environment
        var lfsProgressURL: URL?
        if options.progress != nil {
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("ugit-lfs-progress-\(UUID().uuidString)")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            environment["GIT_LFS_PROGRESS"] = url.path
            lfsProgressURL = url
        }
        defer { if let lfsProgressURL { try? FileManager.default.removeItem(at: lfsProgressURL) } }
        let execution = try runner.start(options.globalArguments + arguments, in: directory, options: GitRunOptions(environment: environment))
        if let progress = options.progress {
            let lfsWatcher = lfsProgressURL.map { url in Task { await Self.watchLFSProgress(url, report: progress) } }
            defer { lfsWatcher?.cancel() }
            var aggregator = GitProgressAggregator(kind: kind)
            for await line in execution.stderrLines {
                if let update = aggregator.ingest(line) { progress(update) }
            }
        }
        _ = try await execution.output()
    }

    /// 同 `runNetwork`（同一套 `GitNetworkOptions`：凭据环境、跳过 credential helper），但不读进度、把输出交回调用方，
    /// 退出码在 `acceptedExitCodes` 里不算失败（`push --porcelain` 有被拒的项时退出码是 1，逐项结果在标准输出里）。
    func runNetworkOutput(_ arguments: [String], in directory: URL, acceptedExitCodes: Set<Int32>,
                          options: GitNetworkOptions) async throws -> GitOutput {
        try await runner.run(options.globalArguments + arguments, in: directory,
                             options: GitRunOptions(environment: options.environment, acceptedExitCodes: acceptedExitCodes))
    }

    /// 每 250ms 读一次 LFS 进度文件，有新的完整行就汇报最后一行。
    @concurrent
    static func watchLFSProgress(_ url: URL, report: @Sendable (GitProgress) -> Void) async {
        var offset: UInt64 = 0
        var pending = ""
        while !Task.isCancelled {
            if let handle = try? FileHandle(forReadingFrom: url) {
                try? handle.seek(toOffset: offset)
                if let data = try? handle.readToEnd(), !data.isEmpty {
                    offset += UInt64(data.count)
                    pending += String(decoding: data, as: UTF8.self)
                    var lines = pending.components(separatedBy: "\n")
                    pending = lines.removeLast()
                    if let last = lines.reversed().lazy.compactMap(GitLFSProgressLine.parse).first {
                        report(last.progress)
                    }
                }
                try? handle.close()
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
    }
}
