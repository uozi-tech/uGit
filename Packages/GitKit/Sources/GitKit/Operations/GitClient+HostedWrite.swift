import Foundation

/// 提交已经建好，只是没能更新暂存区；不能当成提交失败。
public struct GitIndexRefreshFailed: Error {
    public var underlying: any Error
}

/// 给 ugit-core 的提交与推送：逐条照 tolo 原来的做法，和 App 里的（`commit` / `push`，跑 hook、用托管账号）不同。
extension GitClient {
    static let noHooks = ["-c", "core.hooksPath=/dev/null"]

    /// 不跑 hook 地提交，返回 git 的输出。
    ///
    /// `paths` 为 `nil` 时提交暂存区；否则只提交这些路径在工作区里的内容：在临时 index 上从 HEAD 起步、加入它们再提交，
    /// 别的已暂存改动不进这次提交，也原样留在暂存区。改名要把新旧两个路径都传进来。
    /// 调用方知道当前提交时用 `head` 给出，省一次查询；还没有提交时给空字符串。
    public func commitWithoutHooks(message: String, paths: [String]?, head known: String? = nil, in repository: URL) async throws -> String {
        // 说明从标准输入给；不指定 --cleanup，和 `commit -m` 一样听用户的 commit.cleanup。
        let commit = Self.noHooks + ["commit", "-F", "-"]
        guard let paths else {
            return try await combinedOutput(commit, input: Data(message.utf8), in: repository)
        }
        let directory = try SystemFiles.temporaryDirectory("ugit-index")
        defer { try? FileManager.default.removeItem(at: directory) }
        let index = ["GIT_INDEX_FILE": directory.appendingPathComponent("index").path]
        var head = known
        if head == nil {
            head = try await runner.run(["rev-parse", "--verify", "--quiet", "HEAD^{commit}"], in: repository,
                                        options: GitRunOptions(optionalLocks: false, acceptedExitCodes: [0, 1])).trimmedStdout
        }
        let pathspecs = Data(paths.map { $0 + "\0" }.joined().utf8)
        _ = try await combinedOutput(["read-tree", head.flatMap { $0.isEmpty ? nil : $0 } ?? "--empty"], environment: index, in: repository)
        _ = try await combinedOutput(["--literal-pathspecs", "add", "--all", "--pathspec-from-file=-", "--pathspec-file-nul"],
                                     environment: index, input: pathspecs, in: repository)
        let output = try await combinedOutput(commit, environment: index, input: Data(message.utf8), in: repository)
        do {
            _ = try await combinedOutput(["--literal-pathspecs", "reset", "--quiet", "--pathspec-from-file=-", "--pathspec-file-nul", "HEAD"],
                                         input: pathspecs, in: repository)
        } catch {
            throw GitIndexRefreshFailed(underlying: error)
        }
        return output
    }

    /// 把当前分支推到远端的同名分支并设为上游，返回 git 的输出。凭据只用用户自己的 git 配置和 ssh，pre-push hook 照跑。
    public func pushSettingUpstream(remote: String, branch: String, forceWithLease: Bool, in repository: URL) async throws -> String {
        try await combinedOutput(
            ["push"] + (forceWithLease ? ["--force-with-lease"] : []) + ["--set-upstream", "--", remote, "HEAD:refs/heads/\(branch)"],
            in: repository
        )
    }

    /// 两路输出按先后合在一起，失败时也放进错误里：「nothing to commit」这类原因 git 写在标准输出。
    @discardableResult
    func combinedOutput(_ arguments: [String], environment: [String: String] = [:], input: Data? = nil, timeout: Duration? = nil, in repository: URL) async throws -> String {
        var options = GitRunOptions(environment: environment, standardInput: input, timeout: timeout, acceptedExitCodes: Set(0...255))
        options.mergesErrorOutput = true
        let output = try await runner.run(arguments, in: repository, options: options)
        guard output.exitCode == 0 else {
            throw GitError.commandFailed(GitCommandFailure(arguments: arguments, exitCode: output.exitCode, stderr: output.stdoutString))
        }
        return output.stdoutString
    }
}
