import Foundation

/// ⌘K 搜索的索引读取：轻量提交列表、跟踪的文件。
extension GitClient {
    /// 当前分支（HEAD）上最近的 `limit` 个提交的摘要，顺序同历史页。仓库还没有提交时返回空数组。
    public func commitSummaries(in repository: URL, limit: Int) async throws -> [GitCommitSummary] {
        var arguments = GitCommitSummaryParser.arguments
        arguments.append("--max-count=\(limit)")
        arguments.append("--")
        do {
            let output = try await runner.run(arguments, in: repository, options: .readOnly)
            return try GitCommitSummaryParser.parse(output.stdout)
        } catch let error as GitError where error.reason == .noCommitsYet {
            return []
        }
    }

    /// 暂存区里的全部文件路径（相对仓库根，`git ls-files` 的顺序）。
    public func trackedFiles(in repository: URL) async throws -> [String] {
        GitLsFilesParser.parse(try await runner.run(GitLsFilesParser.arguments, in: repository, options: .readOnly).stdout)
    }
}
