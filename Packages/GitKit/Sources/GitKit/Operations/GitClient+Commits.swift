import Foundation

/// Git Graph 读取，以及针对单个提交的写操作（还原 / 拣选 / 打 tag）。
extension GitClient {
    /// Git Graph 的一批提交（`GitLogParser.graphArguments`）。
    ///
    /// - Parameters:
    ///   - revisions: 只看这些修订（引用名或 sha）及其祖先；空数组为全部引用。
    ///   - limit / skip: 分批（默认每批 `GitLogParser.graphBatchSize`）。
    /// 仓库还没有任何提交时返回空数组。
    public func graphLog(
        in repository: URL,
        revisions: [String] = [],
        limit: Int = GitLogParser.graphBatchSize,
        skip: Int = 0,
        remoteNames: Set<String> = []
    ) async throws -> [GitCommit] {
        var arguments = GitLogParser.graphArguments(revisions: revisions)
        arguments.append("--max-count=\(limit)")
        if skip > 0 { arguments.append("--skip=\(skip)") }
        arguments.append("--")
        do {
            let output = try await runner.run(arguments, in: repository, options: .readOnly)
            return try GitLogParser.parse(output.stdout, remoteNames: remoteNames)
        } catch let error as GitError where error.reason == .noCommitsYet {
            return []
        }
    }

    /// `git revert --no-edit <sha>`：生成一个撤销该提交改动的新提交。合并提交相对第一个父提交还原（`-m 1`）。
    /// 冲突时返回 `.conflicts`（revert 停在进行中，状态条可以继续 / 中止）。
    public func revert(_ sha: String, isMerge: Bool = false, in repository: URL) async throws -> GitMergeOutcome {
        var arguments = ["revert", "--no-edit"]
        if isMerge { arguments += ["-m", "1"] }
        arguments.append(sha)
        return try await runAllowingConflicts(arguments, in: repository, environment: Self.nonInteractiveEditor)
    }

    /// `git cherry-pick <sha>`：把该提交的改动应用到当前分支。合并提交相对第一个父提交（`-m 1`）。
    /// 签名、hooks 按用户配置透传。冲突时返回 `.conflicts`。
    public func cherryPick(_ sha: String, isMerge: Bool = false, in repository: URL) async throws -> GitMergeOutcome {
        var arguments = ["cherry-pick"]
        if isMerge { arguments += ["-m", "1"] }
        arguments.append(sha)
        return try await runAllowingConflicts(arguments, in: repository, environment: Self.nonInteractiveEditor)
    }

    /// 打 tag。`message` 非空时建附注 tag（说明走标准输入），否则建轻量 tag。`tag.gpgsign` 按用户配置透传。
    public func createTag(_ name: String, at revision: String, message: String? = nil, in repository: URL) async throws {
        let message = message?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if message.isEmpty {
            try await runner.run(["tag", name, revision], in: repository)
        } else {
            try await runner.run(
                ["tag", "-a", "-F", "-", "--cleanup=whitespace", name, revision],
                in: repository,
                options: GitRunOptions(environment: Self.nonInteractiveEditor, standardInput: Data(message.utf8))
            )
        }
    }

    /// tag 名是否合法（`git check-ref-format refs/tags/<name>`）。
    public func isValidTagName(_ name: String, in repository: URL) async -> Bool {
        guard !name.isEmpty, !name.hasPrefix("-") else { return false }
        return (try? await runner.run(["check-ref-format", "refs/tags/\(name)"], in: repository, options: .readOnly)) != nil
    }
}
