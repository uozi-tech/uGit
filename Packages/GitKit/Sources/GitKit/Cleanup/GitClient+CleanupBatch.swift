import Foundation

/// 清理执行的批量原语（docs/branch-cleanup.md §3.1）：一批本地分支一条 `branch -D`、同一个 remote 的一批远端分支一条
/// `push`，代替逐个起进程 / 逐个连远端。核对 sha、`--force-with-lease` 的条件与逐个删时一样；结果逐项给出，
/// 有一项不成就只有这一项不成（调用方再按逐个删的原语重试它，拿到和以前一样的结果与报错）。
extension GitClient {
    /// 一批本地分支：现在分别指向哪里（`for-each-ref` 一次）。不存在的不在结果里。
    public func branchHeads(_ names: [String], in repository: URL) async throws -> [String: String] {
        guard !names.isEmpty else { return [:] }
        let refs = names.map { "refs/heads/\($0)" }
        let output = try await runner.run(["for-each-ref", "--format=%(refname)%00%(objectname)", "--"] + refs,
                                          in: repository, options: .readOnly)
        // for-each-ref 的模式按路径前缀匹配（`refs/heads/a` 也会列出 `refs/heads/a/b`）：只收要的那几个。
        let wanted = Set(refs)
        var heads: [String: String] = [:]
        for line in output.stdoutString.split(separator: "\n") {
            let parts = line.split(separator: "\0", maxSplits: 1)
            guard parts.count == 2, wanted.contains(String(parts[0])) else { continue }
            heads[String(parts[0].dropFirst("refs/heads/".count))] = String(parts[1])
        }
        return heads
    }

    /// 一批本地分支的结果（`deleteBranchesForCleanup`）。
    public struct BranchBatchOutcome: Sendable, Equatable {
        /// 删掉的。
        public var deleted: Set<String> = []
        /// 不再指向扫描时的 sha（或已经不在了），没删。
        public var stale: Set<String> = []
        /// 这一批里没删成、原因要逐个删才知道的（调用方逐个重试）。
        public var retry: [String] = []

        public init(deleted: Set<String> = [], stale: Set<String> = [], retry: [String] = []) {
            self.deleted = deleted
            self.stale = stale
            self.retry = retry
        }
    }

    /// 删一批本地分支，只删仍指向 `sha` 的（同 `deleteBranchForCleanup`：先核对再 `branch -D`）。
    /// 一条 `for-each-ref` 核对全部、一条 `branch -D -- a b c` 删；`branch -D` 有一项失败（检出着、锁文件）时其余照删，
    /// 删完再核一次哪些还在，还在的放进 `retry`。
    public func deleteBranchesForCleanup(_ branches: [(name: String, sha: String)], in repository: URL) async throws -> BranchBatchOutcome {
        var outcome = BranchBatchOutcome()
        guard !branches.isEmpty else { return outcome }
        let heads = try await branchHeads(branches.map(\.name), in: repository)
        var matching: [String] = []
        for branch in branches {
            if heads[branch.name] == branch.sha { matching.append(branch.name) } else { outcome.stale.insert(branch.name) }
        }
        guard !matching.isEmpty else { return outcome }
        do {
            try await runner.run(["branch", "-D", "--"] + matching, in: repository)
            outcome.deleted = Set(matching)
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            let left = try await branchHeads(matching, in: repository)
            for name in matching {
                if left[name] == nil { outcome.deleted.insert(name) } else { outcome.retry.append(name) }
            }
        }
        return outcome
    }

    /// 一批远端分支的结果（`deleteRemoteBranchesForCleanup`）。
    public struct RemoteBatchOutcome: Sendable, Equatable {
        /// 远端确认删掉的（porcelain 里标 `-`）。
        public var deleted: Set<String> = []
        /// 远端拒绝的（`!`）或没报结果的：调用方逐个重试（逐个删时只有这一项受影响，比如 pre-receive 钩子
        /// 拒的是整条推送，换成逐个推，别的分支照样能删）。
        public var retry: [String] = []

        public init(deleted: Set<String> = [], retry: [String] = []) {
            self.deleted = deleted
            self.retry = retry
        }
    }

    /// 删同一个 remote 上的一批分支：一条 `push --porcelain`，每个分支各带自己的
    /// `--force-with-lease=refs/heads/<分支>:<sha>`（远端被别人推过的那一项被拒，其余照删）。不加 `--atomic`。
    ///
    /// 推送整体失败（连不上、认证失败，没有任何逐项结果）时抛错，调用方把这一批都记失败（逐个推只会每个都失败一次）。
    public func deleteRemoteBranchesForCleanup(
        remote: String, branches: [(name: String, sha: String)], options: GitNetworkOptions = GitNetworkOptions(), in repository: URL
    ) async throws -> RemoteBatchOutcome {
        guard !remote.hasPrefix("-") else { throw GitError.commandFailed(.invalidRevision(remote)) }
        guard !branches.isEmpty else { return RemoteBatchOutcome() }
        let leases = branches.map { "--force-with-lease=refs/heads/\($0.name):\($0.sha)" }
        let refspecs = branches.map { ":refs/heads/\($0.name)" }
        // 有被拒的项时 push 退出码是 1，逐项结果照样在标准输出里；其它退出码（128：连不上 / 认证失败）照常抛错。
        let output = try await runNetworkOutput(["push", "--porcelain"] + leases + [remote] + refspecs,
                                                in: repository, acceptedExitCodes: [0, 1], options: options)
        let lines = GitPushPorcelain.parse(output.stdoutString)
        if output.exitCode != 0, lines.isEmpty {
            throw GitError.commandFailed(GitCommandFailure(arguments: output.arguments, exitCode: output.exitCode,
                                                          stderr: output.stderrString))
        }
        let deleted = Set(lines.filter { $0.flag == "-" }.map(\.destination))
        var outcome = RemoteBatchOutcome()
        for branch in branches {
            if deleted.contains("refs/heads/\(branch.name)") { outcome.deleted.insert(branch.name) } else { outcome.retry.append(branch.name) }
        }
        return outcome
    }
}

/// `git push --porcelain` 的逐项结果行：`<flag>\t<from>:<to>\t<summary>`（`-` 删除、`!` 拒绝、`=` 不用推……）。
/// 「To <url>」「Done」等其余行忽略。
public enum GitPushPorcelain {
    public struct Line: Sendable, Equatable {
        public var flag: Character
        public var source: String
        public var destination: String
        public var summary: String
    }

    public static func parse(_ text: String) -> [Line] {
        text.split(separator: "\n").compactMap { raw in
            let fields = raw.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count >= 2, fields[0].count == 1, let flag = fields[0].first, "+-*!= ".contains(flag) else { return nil }
            let refs = fields[1].split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard refs.count == 2 else { return nil }
            return Line(flag: flag, source: String(refs[0]), destination: String(refs[1]),
                        summary: fields.count > 2 ? String(fields[2]) : "")
        }
    }
}
