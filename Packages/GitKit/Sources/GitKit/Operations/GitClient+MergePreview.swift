import Foundation

// MARK: - 合并 / 变基前的预览、改写后是否该强推

extension GitClient {
    /// `ours` 与 `theirs` 各自独有的提交数（`ahead` = 只在 ours 上，`behind` = 只在 theirs 上）。
    public func aheadBehind(ours: String, theirs: String, in repository: URL) async throws -> GitBranchStatus.AheadBehind {
        guard !ours.hasPrefix("-"), !theirs.hasPrefix("-") else { throw GitError.commandFailed(.invalidRevision(ours, theirs)) }
        let output = try await runner.run(GitAheadBehindParser.arguments(ours: ours, theirs: theirs), in: repository, options: .readOnly)
        return try GitAheadBehindParser.parse(output.stdoutString)
    }

    /// 把 `theirs` 合并进 `ours` 能不能干净完成（`git merge-tree --write-tree`，见 `GitMergeTreeParser`）。
    /// 不抛错：git 太旧或命令失败时返回 `.unknown`，调用方只显示提交数。
    public func mergeability(ours: String, theirs: String, in repository: URL) async -> GitMergeability {
        guard !ours.hasPrefix("-"), !theirs.hasPrefix("-") else { return .unknown }
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 1]
        options.timeout = .seconds(30)
        do {
            let output = try await runner.run(GitMergeTreeParser.arguments(ours: ours, theirs: theirs), in: repository, options: options)
            return GitMergeTreeParser.parse(output.stdout, exitCode: output.exitCode)
        } catch let error as GitError {
            if case .commandFailed(let failure) = error, GitMergeTreeParser.isUnrelatedHistories(failure.stderr) {
                return .unrelatedHistories
            }
            return .unknown
        } catch {
            return .unknown
        }
    }

    /// 合并 / 压缩合并 / 变基前的预览：先数提交；`checkConflicts` 且真的要合并（两边都有独有提交）时再预判冲突。
    /// 已是最新（`behind == 0`）或可以快进（`ahead == 0`）时不跑 merge-tree，`mergeability` 分别为 `nil` / `.clean`。
    public func branchPreview(ours: String, theirs: String, checkConflicts: Bool, in repository: URL) async throws -> GitBranchPreview {
        let counts = try await aheadBehind(ours: ours, theirs: theirs, in: repository)
        var preview = GitBranchPreview(ahead: counts.ahead, behind: counts.behind)
        guard checkConflicts, counts.behind > 0 else { return preview }
        preview.mergeability = counts.ahead == 0 ? .clean : await mergeability(ours: ours, theirs: theirs, in: repository)
        return preview
    }

    /// `sha` 是否出现在 `ref` 的 reflog 里：当前分支曾经指向过（推送 / 拉取时）上游现在的提交，之后被本地改写掉了
    /// （变基、amend、reset），说明分叉是自己改写历史造成的、该强推，而不是别人往远端推了新提交。
    /// 没有 reflog（`core.logAllRefUpdates=false`）或分支还没有提交时为 `false`。
    public func reflogContains(_ sha: String, ref: String, in repository: URL) async throws -> Bool {
        guard !ref.hasPrefix("-"), !sha.isEmpty else { return false }
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 128]  // 128：引用没有提交 / 不存在
        let output = try await runner.run(GitReflogCommitsParser.arguments(ref: ref), in: repository, options: options)
        guard output.exitCode == 0 else { return false }
        let needle = sha.lowercased()
        return GitReflogCommitsParser.parse(output.stdoutString).contains { $0.lowercased() == needle }
    }
}

extension GitCommandFailure {
    /// 修订名以 `-` 开头（会被 git 当成选项）：不跑命令直接报错。
    static func invalidRevision(_ revisions: String...) -> GitCommandFailure {
        GitCommandFailure(arguments: revisions, exitCode: 128, stderr: "fatal: bad revision '\(revisions.joined(separator: "', '"))'")
    }
}
