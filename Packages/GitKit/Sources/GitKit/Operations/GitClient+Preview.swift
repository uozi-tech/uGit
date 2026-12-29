import Foundation

// MARK: - 提交前的 diff（AI 提交信息、外部审阅）

extension GitClient {
    /// 暂存区相对某个基准的原始补丁：`base` 为 `nil` 时同 `rawDiff(.staged)`（相对 HEAD）；
    /// amend 时传 `HEAD^`，得到「改完之后这一个提交的全部内容」。
    ///
    /// 参数与 `rawDiff` 共用 `GitDiffParser.globalOptions` / `options`，用户的 `diff.*` 配置一样被覆盖。
    public func rawIndexDiff(against base: String?, contextLines: Int = 3, in repository: URL) async throws -> Data {
        var arguments = GitDiffParser.globalOptions + ["diff", "--cached"]
            + GitDiffParser.options + ["--unified=\(contextLines)"]
        if let base { arguments.append(base) }
        arguments.append("--")
        return try await runner.run(arguments, in: repository, options: .readOnly).stdout
    }

    /// 预览「先 `git add --all -- paths` 再提交」会提交什么，**不动真实的暂存区**。
    ///
    /// 做法：把当前 index 复制到临时文件，用 `GIT_INDEX_FILE` 指过去，在副本上 add，再对副本取
    /// `diff --cached`。`paths` 为空时就是当前暂存区的 diff。路径走 `--pathspec-from-file` +
    /// `--literal-pathspecs`（同 `stage(paths:)`）。
    public func rawCommitPreview(addingPaths paths: [String], contextLines: Int = 3, in repository: URL) async throws -> Data {
        guard !paths.isEmpty else {
            return try await rawIndexDiff(against: nil, contextLines: contextLines, in: repository)
        }
        let indexPath = try await runner.run(["rev-parse", "--path-format=absolute", "--git-path", "index"], in: repository, options: .readOnly).trimmedStdout
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("ugit-preview-index-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        if FileManager.default.fileExists(atPath: indexPath) {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: indexPath), to: temporary)
        }
        let environment = ["GIT_INDEX_FILE": temporary.path]
        var data = Data()
        for path in paths {
            data.append(contentsOf: path.utf8)
            data.append(0)
        }
        try await runner.run(
            ["--literal-pathspecs", "add", "--all", "--pathspec-from-file=-", "--pathspec-file-nul"],
            in: repository,
            options: GitRunOptions(environment: environment, standardInput: data)
        )
        var options = GitRunOptions.readOnly
        options.environment = environment
        let arguments = GitDiffParser.globalOptions + ["diff", "--cached"]
            + GitDiffParser.options + ["--unified=\(contextLines)", "--"]
        return try await runner.run(arguments, in: repository, options: options).stdout
    }
}
