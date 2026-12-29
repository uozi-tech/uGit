import Foundation

/// `git reset` 的模式。
public enum GitResetMode: String, Sendable, CaseIterable {
    /// 只移动分支指针，暂存区与工作区都不动（被撤掉的提交的改动留在暂存区）。
    case soft
    /// 移动指针并重置暂存区，工作区不动（改动变成未暂存）。
    case mixed
    /// 指针、暂存区、工作区全部回到目标提交：未提交的改动会丢失。
    case hard
    /// 同 hard，但工作区里与目标有冲突的本地改动会让它拒绝执行（撤销改写历史用）。
    case keep
}

/// 历史页的写操作：reset、多提交拣选、改写历史（reorder / squash / reword，非交互 `rebase -i`）、
/// 改写前的安全检查（是否已推送）与备份（`stash create` 快照）。
extension GitClient {
    // MARK: - 解析

    /// 解析成完整提交 sha；解析不到（不存在 / 不是提交）返回 `nil`。
    public func resolveCommit(_ revision: String, in repository: URL) async throws -> String? {
        guard !revision.hasPrefix("-") else { return nil }
        let output = try await runner.run(
            ["rev-parse", "--verify", "--quiet", "\(revision)^{commit}"], in: repository,
            options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1])
        )
        let sha = output.trimmedStdout
        return output.exitCode == 0 && !sha.isEmpty ? sha : nil
    }

    /// HEAD 的 sha；还没有提交时为 `nil`。
    public func headSHA(in repository: URL) async throws -> String? {
        try await resolveCommit("HEAD", in: repository)
    }

    /// `ancestor` 是否是 `descendant` 的祖先（或同一个提交）。
    public func isAncestor(_ ancestor: String, of descendant: String, in repository: URL) async throws -> Bool {
        let output = try await runner.run(
            ["merge-base", "--is-ancestor", ancestor, descendant], in: repository,
            options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1])
        )
        return output.exitCode == 0
    }

    /// 两个修订的合并基础（`git merge-base <a> <b>`，多个时取 git 给的第一个）；没有共同祖先时为 `nil`。
    /// 三点比较（`a...b`）的旧侧就是它。
    public func mergeBase(_ first: String, _ second: String, in repository: URL) async throws -> String? {
        guard !first.hasPrefix("-"), !second.hasPrefix("-") else { return nil }
        let output = try await runner.run(
            ["merge-base", first, second], in: repository,
            options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1])
        )
        let sha = output.trimmedStdout
        return output.exitCode == 0 && !sha.isEmpty ? sha : nil
    }

    /// 空树的 id（与根提交比较、根提交的「父提交」）。随仓库的对象格式（SHA-1 / SHA-256）变化。
    public func emptyTreeSHA(in repository: URL) async throws -> String {
        try await runner.run(["hash-object", "-t", "tree", "/dev/null"], in: repository, options: .readOnly).trimmedStdout
    }

    /// 这个提交是否已经在某个远端跟踪分支上（`refs/remotes/*` 包含它）——已推送的提交改写后要强推。
    ///
    /// 只看本地记录的远端分支（上次 fetch 的结果），不联网。
    public func isPublished(_ sha: String, in repository: URL) async throws -> Bool {
        let output = try await runner.run(
            ["for-each-ref", "--contains", sha, "--count=1", "--format=%(refname)", "refs/remotes"],
            in: repository, options: .readOnly
        )
        return !output.trimmedStdout.isEmpty
    }

    /// 当前分支还没推送的提交（History 列表的「未推送」标识，同 GitHub Desktop）。
    ///
    /// - 有上游：`@{upstream}..HEAD`，与推送按钮的 ↑N 同一口径；
    /// - 没有上游（新分支、分离 HEAD、上游已删）：不在任何远端跟踪分支上的 HEAD 历史（`HEAD --not --remotes`）；
    ///   仓库一个远端跟踪分支都没有时返回空——那时整条历史都「没推送」，逐行标出来只是噪音。
    ///
    /// 只看本地记录的远端分支（上次 fetch 的结果），不联网。最多取 `limit` 个（从新到旧）；还没有提交时返回空。
    public func unpushedCommitSHAs(in repository: URL, limit: Int = 5000) async throws -> Set<String> {
        guard try await headSHA(in: repository) != nil else { return [] }
        let upstream = try await runner.run(
            ["rev-parse", "--verify", "--quiet", "--symbolic-full-name", "@{upstream}"], in: repository,
            options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1])
        ).trimmedStdout
        var arguments = ["rev-list", "--max-count=\(limit)"]
        if upstream.hasPrefix("refs/") {
            arguments.append("\(upstream)..HEAD")
        } else {
            let anyRemote = try await runner.run(
                ["for-each-ref", "--count=1", "--format=%(refname)", "refs/remotes"], in: repository, options: .readOnly
            ).trimmedStdout
            guard !anyRemote.isEmpty else { return [] }
            arguments += ["HEAD", "--not", "--remotes"]
        }
        let output = try await runner.run(arguments + ["--"], in: repository, options: .readOnly)
        return Set(output.trimmedStdout.split(separator: "\n").map(String.init))
    }

    // MARK: - reset

    /// `git reset --<mode> <revision>`。`hard` 会丢掉未提交的改动，调用方先 `snapshotWorkingTree` 备份。
    public func reset(to revision: String, mode: GitResetMode, in repository: URL) async throws {
        try await runner.run(["reset", "--quiet", "--\(mode.rawValue)", revision, "--"], in: repository)
    }

    /// 把工作区与暂存区里已跟踪文件的改动存成一条储藏（`stash create` + `stash store`），**不改**工作区。
    /// 没有改动时返回 `nil`。`reset --hard` 前用它备份，用户在「储藏」页能找回。
    @discardableResult
    public func snapshotWorkingTree(message: String, in repository: URL) async throws -> String? {
        let created = try await runner.run(["stash", "create", message], in: repository).trimmedStdout
        guard !created.isEmpty else { return nil }
        try await runner.run(["stash", "store", "--quiet", "--message", message, created], in: repository)
        return created
    }

    // MARK: - 拣选多个提交

    /// `git cherry-pick <sha>…`，按传入顺序（调用方给从旧到新）。冲突时返回 `.conflicts`（停在进行中）。
    public func cherryPick(_ shas: [String], in repository: URL) async throws -> GitMergeOutcome {
        guard !shas.isEmpty else { return .completed }
        return try await runAllowingConflicts(["cherry-pick"] + shas, in: repository, environment: Self.nonInteractiveEditor)
    }

    // MARK: - 改写历史

    /// 改写范围：最旧那个受影响提交的父提交（`nil` = 根提交，用 `--root`），以及 `base..HEAD` 的提交（从旧到新）。
    public struct RewriteRange: Sendable, Equatable {
        public var base: String?
        public var commits: [GitCommit]
    }

    /// 给定这次会动到的提交，求改写范围。都必须在 HEAD 的历史上，范围里不能有合并提交。
    public func rewriteRange(touching shas: Set<String>, in repository: URL) async throws -> RewriteRange {
        guard !shas.isEmpty else { throw GitHistoryRewriteError.nothingToRewrite }
        var oldest: (sha: String, distance: Int)?
        for sha in shas {
            guard try await isAncestor(sha, of: "HEAD", in: repository) else {
                throw GitHistoryRewriteError.notInCurrentHistory(sha)
            }
            let distance = Int(try await runner.run(["rev-list", "--count", "\(sha)..HEAD"], in: repository, options: .readOnly).trimmedStdout) ?? 0
            if oldest == nil || distance > oldest!.distance { oldest = (sha, distance) }
        }
        let base = try await resolveCommit("\(oldest!.sha)^", in: repository)
        var arguments = GitLogParser.arguments + ["--topo-order"]
        arguments.append(base.map { "\($0)..HEAD" } ?? "HEAD")
        arguments.append("--")
        let output = try await runner.run(arguments, in: repository, options: .readOnly)
        let commits = Array(try GitLogParser.parse(output.stdout).reversed())
        if let merge = commits.first(where: \.isMerge) {
            throw GitHistoryRewriteError.containsMergeCommits(merge.sha)
        }
        return RewriteRange(base: base, commits: commits)
    }

    /// 把 `moving` 挪到 `before` 之前（更旧的一侧）；`before == nil` 挪到最新。
    public func reorderCommits(_ moving: [String], before: String?, in repository: URL) async throws -> GitMergeOutcome {
        let touched = Set(moving).union(before.map { [$0] } ?? [])
        let range = try await rewriteRange(touching: touched, in: repository)
        let todo = try GitRewritePlanner.reorder(commits: range.commits, moving: Set(moving), before: before)
        return try await runRebase(todo, base: range.base, message: nil, in: repository)
    }

    /// 把 `squashing` 并进 `onto`，合成后的提交用 `message` 作说明。
    public func squashCommits(_ squashing: [String], onto: String, message: String, in repository: URL) async throws -> GitMergeOutcome {
        let range = try await rewriteRange(touching: Set(squashing).union([onto]), in: repository)
        let todo = try GitRewritePlanner.squash(commits: range.commits, squashing: Set(squashing), onto: onto)
        return try await runRebase(todo, base: range.base, message: message, in: repository)
    }

    /// 改一个提交的说明（之后的提交照原样重放）。
    public func rewordCommit(_ sha: String, message: String, in repository: URL) async throws -> GitMergeOutcome {
        let range = try await rewriteRange(touching: [sha], in: repository)
        let todo = try GitRewritePlanner.reword(commits: range.commits, target: sha)
        return try await runRebase(todo, base: range.base, message: message, in: repository)
    }

    /// 非交互地跑 `git rebase -i`：todo 与说明写进临时文件，经编辑器变量 `cat '<文件>' >` 换进去（同 Desktop）。
    ///
    /// - `GIT_SEQUENCE_EDITOR`：换掉 git 生成的 todo（环境变量优先于用户的 `sequence.editor`）；
    /// - `GIT_EDITOR`：squash / reword 时写入新说明，否则 `true`（保留原说明）；
    /// - `-c commit.cleanup=whitespace`：新说明里以 `#` 开头的行（如 `#123`）不被当成注释删掉（只这一次进程；
    ///   冲突后「继续」走默认清理，squash 的说明退回 git 拼好的那份）；
    /// - `-c rebase.updateRefs=false`：不顺带移动其他分支（覆盖用户配置）；
    /// - `--autostash`：工作区有改动时先储藏、结束后放回（放回冲突时 git 把它留在储藏里）。
    ///
    /// 冲突时返回 `.conflicts`，rebase 停在进行中，由「继续 / 跳过 / 中止」状态条接手。
    func runRebase(_ todo: GitRebaseTodo, base: String?, message: String?, in repository: URL) async throws -> GitMergeOutcome {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ugit-rebase-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let todoURL = directory.appendingPathComponent("todo")
        try Data(todo.text.utf8).write(to: todoURL)
        var environment = ["GIT_SEQUENCE_EDITOR": "cat \(Self.shellQuoted(todoURL.path)) >", "GIT_EDITOR": "true", "GIT_MERGE_AUTOEDIT": "no"]
        var arguments = ["-c", "rebase.updateRefs=false"]
        if let message {
            let messageURL = directory.appendingPathComponent("message")
            try Data(message.utf8).write(to: messageURL)
            environment["GIT_EDITOR"] = "cat \(Self.shellQuoted(messageURL.path)) >"
            arguments += ["-c", "commit.cleanup=whitespace"]
        }
        arguments += ["rebase", "-i", "--autostash", base ?? "--root"]
        return try await runAllowingConflicts(arguments, in: repository, environment: environment)
    }

    /// 单引号包起来给 sh（编辑器变量经 `sh -c` 执行）。
    static func shellQuoted(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}
