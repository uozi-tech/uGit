import Foundation
import GitKit

/// `read` 从标准输入读：一次一种，见 docs/ugit-core.md。
struct ReadInput: Decodable {
    var operation: String
    /// 提交；`files`、`patch` 里是要看的提交，或比较的起点。
    var commit: String?
    /// 有它时比较 `commit...to`。
    var to: String?
    /// `commit` 是起点，另一头是工作区。
    var workingTree: Bool?
    var path: String?
    var context: Int?
    var fullContext: Bool?
    var limit: Int?
    var untrackedOnly: Bool?
    /// 只列匹配这些通配模式的、被忽略的文件。
    var ignored: [String]?
    var paths: [String]?
    var skipEquivalent: Bool?
    var questions: [GitQuestion]?
    var base: String?
    var current: String?
    var intended: String?

    private func comparison() throws -> GitHostedComparison {
        let commit = try revision(commit)
        if let to { return .sinceMergeBase(from: commit, to: try revision(to)) }
        return workingTree == true ? .workingTree(since: commit) : .commit(commit)
    }

    private func revision(_ name: String?) throws -> String {
        guard let name, !name.isEmpty, !name.hasPrefix("-"), !name.contains(where: \.isNewline) else {
            throw Failure(code: "invalid_arguments", message: "Invalid commit")
        }
        return name
    }

    static func run(client: GitClient, in directory: URL) async throws {
        let input = try readInput(ReadInput.self)
        let limit = input.limit ?? 0
        switch input.operation {
        case "ask": try finish(await client.answers(input.questions ?? [], in: directory))
        case "commits": try finish(await client.hostedCommits(limit: limit, in: directory))
        case "commit": try finish(await client.hostedCommits(limit: 1, only: input.revision(input.commit), in: directory))
        case "files": try finish(await client.hostedFiles(input.comparison(), in: directory))
        case "patch":
            try finish(await client.hostedPatch(input.comparison(), path: input.path, context: input.context, fullContext: input.fullContext ?? false,
                                                outputLimit: FileDiffReport.byteLimit, in: directory))
        case "content":
            guard let path = input.path, !path.isEmpty else { throw Failure(code: "invalid_arguments", message: "content needs a path") }
            try finish(await client.hostedContent(of: path, at: input.commit == nil ? nil : input.revision(input.commit), limit: limit, in: directory))
        case "stashes": try finish(await client.hostedStashes(in: directory))
        case "file-list": try finish(await client.hostedFileList(
            input.ignored.map { .ignored(globs: $0) } ?? (input.untrackedOnly == true ? .untracked : .notIgnored), limit: limit, in: directory
        ))
        case "messages":
            try finish(await client.hostedMessages(since: input.revision(input.commit), to: input.revision(input.to), limit: limit,
                                                   skippingEquivalent: input.skipEquivalent ?? false, in: directory))
        case "first-text":
            try finish(["found": await client.firstHostedText(of: input.paths ?? [], at: input.revision(input.commit), limit: limit, in: directory)])
        case "branches": try finish(await BranchesReport.read(client: client, directory: directory))
        case "merge-text":
            try finish(["merged": await client.mergeText(base: input.base ?? "", current: input.current ?? "", intended: input.intended ?? "")])
        default: throw Failure(code: "unknown_command", message: "Unknown read operation")
        }
    }

    private static func finish(_ result: some Encodable) throws { try emit(Envelope(ok: true, result: result)) }
}

/// 本地分支，连同判断默认分支要的事实；怎么判断由 tolo 决定。
struct BranchesReport: Encodable {
    struct Branch: Encodable {
        var name: String
        var sha: String
        /// 签出它的工作树。
        var worktree: String
    }

    var root: String
    var current: String
    var branches: [Branch]
    var remotes: String
    var branchRemote: String?
    var references: [PanelReport.Reference]

    static func read(client: GitClient, directory: URL) async throws -> BranchesReport {
        let answers = try await client.answers([.root, .currentBranch], in: directory)
        guard let root = answers[0].value?.trimmingCharacters(in: .newlines) else { throw Failure(code: "git_failed", message: answers[0].failure ?? "") }
        let branch = answers[1].value?.trimmingCharacters(in: .newlines)
        async let facts = PanelReport.remoteFacts(client: client, directory: directory, branch: branch)
        let listed = try await client.runner.run(
            ["for-each-ref", "--format=%(refname:short)%00%(objectname)%00%(worktreepath)", "refs/heads/"], in: directory, options: .readOnly
        ).stdoutString.split(separator: "\n").compactMap { line -> Branch? in
            let fields = line.split(separator: "\0", omittingEmptySubsequences: false).map(String.init)
            return fields.count == 3 ? Branch(name: fields[0], sha: fields[1], worktree: fields[2]) : nil
        }
        let (remotes, branchRemote, references) = try await facts
        return BranchesReport(root: root, current: branch ?? "", branches: listed, remotes: remotes, branchRemote: branchRemote, references: references)
    }
}
