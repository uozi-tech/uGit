import Foundation

/// 工作树（`git worktree`）。
extension GitClient {
    /// 全部工作树，第一项是主工作树。
    public func worktrees(in repository: URL) async throws -> [GitWorktree] {
        let output = try await runner.run(GitWorktreeParser.arguments, in: repository, options: .readOnly)
        return GitWorktreeParser.parse(output.stdout)
    }

    /// 新建工作树。
    ///
    /// - `newBranch`：在 `startPoint`（默认当前 HEAD）上新建分支 `branch` 并检出（`-b`）；
    ///   否则检出已有的本地分支 `branch`（已在别的工作树检出时 git 会拒绝）。
    /// - `detach`：不建分支，分离检出 `startPoint`。
    /// - 不传 `--force`：目标目录非空、分支已被占用时让 git 报错，由 App 显示原始输出。
    public func addWorktree(path: String, branch: String?, newBranch: Bool, startPoint: String? = nil, detach: Bool = false, in repository: URL) async throws {
        var arguments = ["worktree", "add"]
        if detach {
            arguments += ["--detach", path]
            if let startPoint { arguments.append(startPoint) }
        } else if newBranch, let branch {
            arguments += ["-b", branch, path]
            if let startPoint { arguments.append(startPoint) }
        } else {
            arguments.append(path)
            if let branch { arguments.append(branch) }
        }
        try await runner.run(arguments, in: repository)
    }

    /// 删除工作树（连同目录）。`force` 时带未提交改动 / 未跟踪文件也删（`--force`），锁住的工作树要
    /// `--force --force`。
    public func removeWorktree(path: String, force: Bool, in repository: URL) async throws {
        var arguments = ["worktree", "remove"]
        if force { arguments += ["--force", "--force"] }
        arguments.append(path)
        try await runner.run(arguments, in: repository)
    }

    /// 锁住工作树（`git worktree lock`）：`prune` 不再清它，删除要 `--force` 两次。`reason` 为空时不写原因。
    public func lockWorktree(path: String, reason: String?, in repository: URL) async throws {
        var arguments = ["worktree", "lock"]
        if let reason = reason?.trimmingCharacters(in: .whitespacesAndNewlines), !reason.isEmpty {
            arguments += ["--reason", reason]
        }
        arguments += ["--", path]
        try await runner.run(arguments, in: repository)
    }

    public func unlockWorktree(path: String, in repository: URL) async throws {
        try await runner.run(["worktree", "unlock", "--", path], in: repository)
    }

    /// 把工作树挪到新目录（`git worktree move`）。不传 `--force`：锁住的、含子模块的、目标已存在的让 git 报错。
    /// 主工作树不能挪（git 会拒绝）。
    public func moveWorktree(path: String, to destination: String, in repository: URL) async throws {
        try await runner.run(["worktree", "move", "--", path, destination], in: repository)
    }

    /// 修复工作树与仓库之间的互相指向（`git worktree repair`）：目录被手动挪走、主仓库搬了家之后用。
    /// `paths` 给出挪走后的新目录，git 据此重新接上；空数组只修现有记录。
    public func repairWorktrees(paths: [String] = [], in repository: URL) async throws {
        var arguments = ["worktree", "repair"]
        if !paths.isEmpty { arguments += ["--"] + paths }
        try await runner.run(arguments, in: repository)
    }

    /// 清掉目录已经不在的工作树记录（`git worktree prune`）。
    public func pruneWorktrees(in repository: URL) async throws {
        try await runner.run(["worktree", "prune"], in: repository)
    }
}
