import Foundation

/// 清理的执行原语（docs/branch-cleanup.md §3）：归档 git 找不回的内容、删除、按记录恢复。
/// 判定在 `cleanupScan`，执行顺序、复核与记录在 App。
extension GitClient {
    /// 工作树相对 HEAD 的全部已跟踪改动（暂存 + 未暂存），`git apply` 能直接套回去（`--binary --full-index`）。
    /// 与判定「未提交已落地」用的是同一份参数（`GitCleanupScanner.uncommittedDiffArguments`）。没有改动时为空。
    public func uncommittedPatch(at worktree: URL) async throws -> Data {
        let output = try await runner.run(GitCleanupScanner.uncommittedDiffArguments, in: worktree, options: .readOnly)
        return output.stdout
    }

    /// 工作树里未跟踪、未忽略的文件（逐个文件，目录已展开），路径相对工作树根。
    public func untrackedFiles(at worktree: URL) async throws -> [String] {
        let output = try await runner.run(GitCleanupScanner.untrackedFilesArguments, in: worktree, options: .readOnly)
        return output.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    /// `git bundle create <file> <refs…>`：孤儿历史删前打包，`git fetch <file> <ref>:<ref>` 能取回。
    public func createBundle(at file: URL, refs: [String], in repository: URL) async throws {
        try await runner.run(["bundle", "create", file.path] + refs, in: repository)
    }

    /// 删工作树（连同目录），未提交改动与未跟踪 / 忽略的文件一起删（单个 `--force`）。
    /// 锁住的工作树 git 仍然拒绝（要两个 `--force`），清理从不删锁住的工作树。
    public func removeWorktreeForCleanup(path: String, in repository: URL) async throws {
        try await runner.run(["worktree", "remove", "--force", path], in: repository)
    }

    /// 删本地分支，但只在它仍指向 `sha` 时（判定之后又有提交就不删，抛 `GitCleanupStale`）。
    /// 用 `-D`：`-d` 只认上游或 HEAD，不认清理的基准；能不能删已经由 `cleanupScan` 判过。
    /// 分支正检出在某个工作树里时 git 会拒绝。
    public func deleteBranchForCleanup(_ name: String, expecting sha: String, in repository: URL) async throws {
        let current = try? await runner.run(
            ["rev-parse", "--verify", "--quiet", "refs/heads/\(name)"], in: repository, options: .readOnly).trimmedStdout
        guard current == sha else { throw GitCleanupStale(ref: "refs/heads/\(name)") }
        try await runner.run(["branch", "-D", "--", name], in: repository)
    }

    /// 删远端分支，但只在远端仍指向 `sha` 时（`--force-with-lease=<ref>:<sha>`，远端被别人推过就失败，不删）。
    /// 成功后 git 顺带删掉本地的远端跟踪分支；提交还在对象库里，`restoreRemoteBranch` 能推回去。
    public func deleteRemoteBranchForCleanup(
        remote: String, branch: String, expecting sha: String, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL
    ) async throws {
        guard !remote.hasPrefix("-") else { throw GitError.commandFailed(.invalidRevision(remote)) }
        try await runNetwork(
            ["push", "--progress", "--force-with-lease=refs/heads/\(branch):\(sha)", remote, ":refs/heads/\(branch)"],
            in: repository, kind: .push, options: options)
    }

    /// 按清理记录把远端分支推回 `sha`；远端已经有同名分支时拒绝（`--force-with-lease=<ref>:` 要求它不存在）。
    public func restoreRemoteBranch(
        remote: String, branch: String, at sha: String, options: GitNetworkOptions = GitNetworkOptions(), in repository: URL
    ) async throws {
        guard !remote.hasPrefix("-") else { throw GitError.commandFailed(.invalidRevision(remote)) }
        try await runner.run(["rev-parse", "--verify", "--quiet", "\(sha)^{commit}"], in: repository, options: .readOnly)
        try await runNetwork(
            ["push", "--progress", "--force-with-lease=refs/heads/\(branch):", remote, "\(sha):refs/heads/\(branch)"],
            in: repository, kind: .push, options: options)
    }

    /// 按清理记录恢复本地分支：`git branch <name> <sha>`。同名分支已存在时 git 拒绝（不覆盖）；
    /// 提交被 gc 回收后无法恢复（`rev-parse` 失败）。
    public func restoreBranch(_ name: String, at sha: String, in repository: URL) async throws {
        try await runner.run(["rev-parse", "--verify", "--quiet", "\(sha)^{commit}"], in: repository, options: .readOnly)
        try await runner.run(["branch", "--", name, sha], in: repository)
    }
}

extension GitClient {
    /// 复核后删一个本地分支，删之前把它的提交记到 `backupRef`，不会被 gc 回收，`restoreRemovedBranch` 能原样放回。
    ///
    /// 给不带界面的调用方（ugit-core）用：重扫一遍，`token` 对不上就抛 `GitCleanupStale`；结论是保留的、检出在工作树里的
    /// 抛 `GitCleanupRefused`。记备份与删除是同一个引用事务，分支在这期间又有新提交时整个失败，两样都不做。
    /// - Returns: 删掉的分支原来指向的提交。
    public func removeBranch(
        _ name: String, token: String, policy: GitCleanupPolicy, backupRef: @Sendable (_ sha: String) -> String, in repository: URL
    ) async throws -> String {
        let ref = "refs/heads/\(name)"
        let scan = try await cleanupScan(policy: policy, in: repository)
        guard let item = scan.branches.first(where: { $0.branch.refName == ref }), item.token == token else { throw GitCleanupStale(ref: ref) }
        guard item.verdict != .keep, item.checkedOutWorktree == nil else { throw GitCleanupRefused(ref: ref, reasons: item.reasons) }
        let sha = item.branch.sha
        try await updateReferences(["update \(backupRef(sha)) \(sha)", "delete \(ref) \(sha)"], stale: ref, in: repository)
        // `git branch -D` 顺带删的上游配置；没有这一节时 git 报错，不影响结果。
        _ = try? await runner.run(["config", "--local", "--remove-section", "branch.\(name)"], in: repository)
        return sha
    }

    /// 把 `removeBranch` 删掉的分支放回去并去掉备份。已有同名分支、备份不在了时失败，什么都不改。
    public func restoreRemovedBranch(_ name: String, at sha: String, backupRef: String, in repository: URL) async throws {
        try await updateReferences(["create refs/heads/\(name) \(sha)", "delete \(backupRef) \(sha)"], stale: backupRef, in: repository)
    }

    private func updateReferences(_ commands: [String], stale ref: String, in repository: URL) async throws {
        var options = GitRunOptions()
        options.standardInput = Data((["start"] + commands + ["prepare", "commit"]).joined(separator: "\n").appending("\n").utf8)
        do {
            try await runner.run(["update-ref", "--stdin"], in: repository, options: options)
        } catch GitError.commandFailed(let failure) where failure.stderr.contains("cannot lock ref") {
            throw GitCleanupStale(ref: ref)
        }
    }
}

/// 复核后的结论是不能删。
public struct GitCleanupRefused: Error, Sendable, Equatable {
    public var ref: String
    public var reasons: [GitCleanupReason]
}

/// 执行前复核发现引用已经变了。
public struct GitCleanupStale: Error, Sendable, Equatable {
    public var ref: String
}
