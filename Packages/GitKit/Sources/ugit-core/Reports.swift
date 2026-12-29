import Foundation
import GitKit

/// tolo 的 Git 面板一次要用的原始事实。怎么选默认 remote、基线分支、托管平台由 tolo 决定。
struct PanelReport: Encodable {
    struct File: Encodable {
        var path: String
        var oldPath: String?
        /// porcelain v1 的 XY 两个字母（没改动是空格）。
        var status: String
        var additions: Int
        var deletions: Int
        var binary: Bool
    }

    struct Reference: Encodable {
        var name: String
        var sha: String
        var target: String?
    }

    var root: String
    var gitDir: String
    var branch: String?
    var head: String?
    /// 上游的名字；上游分支已经不在时为空。
    var upstream: String?
    var ahead: Int
    var behind: Int
    var stashes: Int
    var files: [File]
    /// `git remote -v` 原文：URL 已按 `insteadOf` 换过，推送地址也在里面。
    var remotes: String
    var branchRemote: String?
    /// 各 remote 的 HEAD、常见主干名，以及与当前分支同名的远端分支。
    var references: [Reference]
    /// 暂存区内容的指纹，变了就说明暂存区变了；只能和自己以前的值比。
    var index: String

    static let trunkNames = ["main", "master", "dev", "develop"]

    static func read(client: GitClient, directory: URL) async throws -> PanelReport {
        async let index = client.indexFingerprint(in: directory)
        async let remotes = client.runner.run(["remote", "-v"], in: directory, options: .readOnly).stdoutString
        let state = try await client.workingTreeState(at: directory)
        let branch = state.status.branch.branchName
        let (_, branchRemote, references) = try await remoteFacts(client: client, directory: directory, branch: branch, remotes: "")
        let tracking = state.status.branch.aheadBehind
        return PanelReport(
            root: state.root.path, gitDir: state.gitDirectory.path, branch: branch, head: state.status.branch.oid,
            upstream: tracking == nil ? nil : state.status.branch.upstream,
            ahead: tracking?.ahead ?? 0, behind: tracking?.behind ?? 0, stashes: state.status.stashCount,
            files: zip(state.status.entries, state.lineCounts).map(file),
            remotes: try await remotes, branchRemote: branchRemote, references: references, index: try await index
        )
    }

    /// 判断默认 remote 和主干要的事实。`remotes` 已经在读时传进来，不再读一次。
    static func remoteFacts(
        client: GitClient, directory: URL, branch: String?, remotes known: String? = nil
    ) async throws -> (remotes: String, branchRemote: String?, references: [Reference]) {
        async let remotes = known == nil ? client.runner.run(["remote", "-v"], in: directory, options: .readOnly).stdoutString : known!
        var configOptions = GitRunOptions.readOnly
        configOptions.acceptedExitCodes = [0, 1]
        async let branchRemote = branch == nil ? nil : client.runner.run(
            ["config", "--get", "branch.\(branch!).remote"], in: directory, options: configOptions
        ).trimmedStdout
        let patterns = trunkNames.map { "refs/heads/\($0)" } + (["HEAD"] + trunkNames + (branch.map { [$0] } ?? [])).map { "refs/remotes/*/\($0)" }
        let references = try await client.runner.run(
            ["for-each-ref", "--format=%(refname)%00%(objectname)%00%(symref)"] + patterns, in: directory, options: .readOnly
        ).stdoutString.split(separator: "\n").compactMap { line -> Reference? in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            guard fields.count == 3 else { return nil }
            return Reference(name: fields[0], sha: fields[1], target: fields[2].isEmpty ? nil : fields[2])
        }
        return (try await remotes, try await branchRemote, references)
    }

    private static func file(_ entry: GitStatusEntry, _ count: GitWorkingTreeState.LineCount) -> File {
        func letter(_ code: GitStatusCode) -> String { code == .unmodified ? " " : String(code.rawValue) }
        return File(path: entry.path, oldPath: entry.originalPath, status: letter(entry.index) + letter(entry.worktree),
                    additions: count.additions, deletions: count.deletions, binary: count.isBinary)
    }
}

struct FileDiffReport: Encodable {
    static let byteLimit = 4 * 1024 * 1024
    var found: Bool
    /// base64：补丁里可能有不是 UTF-8 的内容。
    var patch: Data?
    var fullContext: Bool
}

/// `commit` 从标准输入读：路径可能很多，参数放不下，说明也不该出现在进程列表里。
struct CommitInput: Decodable {
    var message: String
    /// 只提交这些路径；没有就提交暂存区。
    var paths: [String]?
    /// 当前提交，还没有提交时是空字符串；不给就自己查。
    var head: String?
}

/// 从标准输入读一个 JSON 对象。
func readInput<Input: Decodable>(_ type: Input.Type) throws -> Input {
    do {
        return try JSONDecoder().decode(type, from: Server.context?.input ?? FileHandle.standardInput.readToEnd() ?? Data())
    } catch {
        throw Failure(code: "invalid_arguments", message: "Standard input must be a JSON object: \(error)")
    }
}

/// `checkpoint` 从标准输入读。只认 tolo 自己的引用，不会改到分支和标签。
struct CheckpointInput: Decodable {
    var operation: String
    var ref: String
    /// `stats` 的另一端，或 `restore` 之前先存到哪里。
    var other: String?
    var limit: Int?
    var limitsFirst: Bool?

    static func run(client: GitClient, in directory: URL) async throws {
        let input = try readInput(CheckpointInput.self)
        for ref in [input.ref, input.other].compactMap({ $0 }) {
            guard ref.hasPrefix("refs/tolo/checkpoints/"), !ref.contains(".."), !ref.contains(where: { $0.isWhitespace || "~^:?*[\\".contains($0) }) else {
                throw Failure(code: "invalid_arguments", message: "Invalid checkpoint ref")
            }
        }
        let limit = input.limit ?? 0
        switch input.operation {
        case "save":
            try finish(["sha": await client.saveCheckpoint(input.ref, limit: limit, limitsFirst: input.limitsFirst ?? false, in: directory)])
        case "preview": try finish(await client.previewCheckpoint(input.ref, in: directory))
        case "stats":
            guard let other = input.other else { throw Failure(code: "invalid_arguments", message: "stats needs two refs") }
            try finish(await client.checkpointStats(from: input.ref, to: other, in: directory))
        case "restore": try finish(await client.restoreCheckpoint(input.ref, safety: input.other, limit: limit, in: directory))
        default: throw Failure(code: "unknown_command", message: "Unknown checkpoint operation")
        }
    }

    private static func finish(_ result: some Encodable) throws { try emit(Envelope(ok: true, result: result)) }
}

struct WriteOutput: Encodable {
    var output: String
}

struct BranchChange: Encodable {
    var branch: String
    var sha: String
}

struct CleanupReport: Encodable {
    struct Item: Encodable {
        var id: String
        var kind: String
        var name: String
        var path: String?
        var branch: String?
        var worktree: String?
        var sha: String?
        var lastCommitAt: Date?
        var verdict: String
        var reasons: [String]
        var uniqueCommitCount: Int?
        /// 工作树里没提交的文件数（不含忽略的）。
        var uncommittedCount: Int?
        var token: String
    }

    var base: String
    var baseSHA: String
    var items: [Item]

    /// 与 uGit 的 `CleanupScanService` 一致：这几个名字的分支不管基准是谁都保留。
    static let protectedBranches = ["main", "master", "dev", "develop"]

    static func scan(client: GitClient, repository: URL, base explicit: String?, inUse: [String]) async throws -> CleanupReport {
        let (policy, branches) = try await policy(client: client, repository: repository, base: explicit, inUse: inUse)
        let scan = try await client.cleanupScan(policy: policy, in: repository, branches: branches)
        return CleanupReport(base: scan.base, baseSHA: scan.baseSHA, items: scan.worktrees.map(Self.item)
            + scan.directories.map(Self.item) + scan.branches.map(Self.item))
    }

    static func policy(
        client: GitClient, repository: URL, base explicit: String?, inUse: [String]
    ) async throws -> (GitCleanupPolicy, [GitBranch]) {
        let remotes = try await client.remotes(in: repository)
        let remote = remotes.first { $0.name == "origin" } ?? remotes.first
        async let listedBranches = client.branches(in: repository, remoteNames: Set(remotes.map(\.name)))
        var remoteDefault: String?
        if let remote { remoteDefault = try await client.remoteDefaultBranch(remote: remote.name, in: repository) }
        let branches = try await listedBranches
        guard !branches.isEmpty else { throw Failure(code: "no_commits", message: "The repository has no branches yet") }
        let (base, defaultBranch) = try resolveBase(explicit, branches: branches, remote: remote?.name, remoteDefault: remoteDefault)
        return (GitCleanupPolicy(base: base, defaultBranch: defaultBranch,
                                 protectedBranchPatterns: protectedBranches, inUsePaths: inUse), branches)
    }

    /// 删掉的分支记在这里，直到恢复。tolo 建的引用，不会随 push / fetch 传出去。
    static func backupRef(_ name: String, _ sha: String) -> String { "refs/tolo/removed-branches/\(name)/\(sha)" }

    /// 顺序同 uGit（docs/branch-cleanup.md §2），只少了查托管平台那一步；定不下来就报候选，不猜。
    static func resolveBase(
        _ explicit: String?, branches: [GitBranch], remote: String?, remoteDefault: String?
    ) throws -> (base: String, defaultBranch: String) {
        func revision(_ name: String) -> String {
            guard let remote, branches.contains(where: { $0.refName == "refs/remotes/\(remote)/\(name)" }) else { return name }
            return "\(remote)/\(name)"
        }
        let names = Set(branches.map(\.name))
        let detected = [remoteDefault, "main", "master"].compactMap { $0 }.first(where: names.contains)
        if let explicit, !explicit.isEmpty { return (explicit, detected ?? explicit) }
        if let detected { return (revision(detected), detected) }
        let pool = branches.filter { remote == nil ? !$0.isRemote : $0.kind == .remote(remote!) }
        if pool.count == 1 { return (revision(pool[0].name), pool[0].name) }
        throw Failure(code: "base_unresolved", message: "Cannot tell which branch is the default; pass --base",
                      candidates: pool.map(\.displayName))
    }

    private static func uniqueCount(_ landing: GitCommitLanding?) -> Int? {
        guard case .unique(_, let count)? = landing else { return nil }
        return count
    }

    private static func item(_ item: GitBranchCleanupItem) -> Item {
        Item(id: "branch:\(item.branch.refName)", kind: "branch", name: item.branch.displayName, worktree: item.checkedOutWorktree,
             sha: item.branch.sha, lastCommitAt: item.branch.committerDate, verdict: item.verdict.rawValue,
             reasons: item.reasons.map(\.rawValue), uniqueCommitCount: uniqueCount(item.landing), token: item.token)
    }

    private static func item(_ item: GitWorktreeCleanupItem) -> Item {
        Item(id: "worktree:\(item.worktree.path)", kind: "worktree", name: item.worktree.path, path: item.worktree.path,
             branch: item.worktree.branchName, sha: item.worktree.head, verdict: item.verdict.rawValue,
             reasons: item.reasons.map(\.rawValue), uniqueCommitCount: uniqueCount(item.landing),
             uncommittedCount: item.files.map { $0.trackedChanges.count + $0.untracked.count }, token: item.token)
    }

    private static func item(_ item: GitDirectoryCleanupItem) -> Item {
        Item(id: "directory:\(item.path)", kind: "directory", name: item.path, path: item.path,
             verdict: item.verdict.rawValue, reasons: item.reasons.map(\.rawValue), token: item.token)
    }
}
