import Foundation

// 给 ugit-core 的只读查询：tolo 的历史、和基线对比、图片对比、文件清单这些界面要的数据，逐条照它原来的口径。

public struct GitHostedCommit: Sendable, Equatable, Encodable {
    public var hash: String
    public var shortHash: String
    public var subject: String
    public var author: String
    public var authorDate: String
    /// 指向它的分支和标签，写法同 `%D`。
    public var refs: [String]
}

public struct GitHostedFile: Sendable, Equatable, Encodable {
    public var path: String
    public var oldPath: String?
    /// `git diff --name-status` 的字母。
    public var status: String
    public var additions: Int
    public var deletions: Int
    public var binary: Bool
}

public struct GitHostedPatch: Sendable, Equatable, Encodable {
    /// JSON 里是 base64：补丁里可能有不是 UTF-8 的内容。
    public var patch: Data
    public var fullContext: Bool
}

public struct GitHostedContent: Sendable, Equatable, Encodable {
    /// 那里没有这个文件时为 `nil`。
    public var content: Data?
    /// 太大，没有给内容。
    public var tooLarge: Bool
}

public struct GitHostedStash: Sendable, Equatable, Encodable {
    public var ref: String
    public var message: String
    public var date: String
}

public struct GitHostedFileList: Sendable, Equatable, Encodable {
    public var paths: [String]
    public var truncated: Bool
}

public enum GitHostedFileKind: Sendable, Equatable {
    /// 跟踪的和没跟踪的，不含被忽略的。
    case notIgnored
    case untracked
    case ignored(globs: [String])
}

public struct GitHostedMessage: Sendable, Equatable, Encodable {
    public var sha: String
    public var subject: String
    public var body: String
}

public struct GitHostedText: Sendable, Equatable, Encodable {
    public var path: String
    public var content: Data
}

/// 拿什么和什么比。
public enum GitHostedComparison: Sendable, Equatable {
    /// 这个提交自己的改动。
    case commit(String)
    /// 工作区（含暂存区）相对一个提交，不含未跟踪的文件。
    case workingTree(since: String)
    /// `to` 相对两者的共同祖先。
    case sinceMergeBase(from: String, to: String)
}

extension GitClient {
    private static let commitFormat = "--format=%H%x00%h%x00%s%x00%an%x00%aI%x00%D"

    /// 从 HEAD 往回的提交；还没有提交时是空的。给了 `revision` 就只读那一个。
    public func hostedCommits(limit: Int, only revision: String? = nil, in repository: URL) async throws -> [GitHostedCommit] {
        let scope = revision.map { ["show", "-s", $0] } ?? ["log", "-n", String(limit)]
        let output: GitOutput
        do {
            output = try await runner.run(
                GitWorkingTreeCounter.globalOptions + ["-c", "log.showSignature=false"] + [scope[0], Self.commitFormat] + scope.dropFirst() + ["--"],
                in: repository, options: .readOnly
            )
        } catch where revision == nil {
            guard try await answer(.commit("HEAD"), in: repository).value != nil else { return [] }
            throw error
        }
        return output.stdout.split(separator: UInt8(ascii: "\n")).compactMap { line in
            let fields = line.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard fields.count >= 6 else { return nil }
            let refs = fields[5].split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
            return GitHostedCommit(hash: fields[0], shortHash: fields[1], subject: fields[2], author: fields[3], authorDate: fields[4], refs: refs)
        }
    }

    private static func arguments(_ comparison: GitHostedComparison, _ format: [String]) -> [String] {
        let options = GitWorkingTreeCounter.globalOptions
        return switch comparison {
        case .commit(let sha): options + ["diff-tree", "--root", "--no-commit-id", "-r"] + format + ["--no-ext-diff", "--no-textconv", sha, "--"]
        case .workingTree(let base): options + ["diff"] + format + ["--no-ext-diff", "--no-textconv", base, "--"]
        case .sinceMergeBase(let from, let to): options + ["diff"] + format + ["--no-ext-diff", "--no-textconv", "\(from)...\(to)", "--"]
        }
    }

    /// 改了哪些文件，各增删多少行。
    public func hostedFiles(_ comparison: GitHostedComparison, in repository: URL) async throws -> [GitHostedFile] {
        let output = try await runner.run(Self.arguments(comparison, ["--raw", "--numstat", "-z"]), in: repository, options: .readOnly)
        return try Self.parseRawNumstat(output.stdout)
    }

    /// `--raw --numstat -z`：先是每个文件的 `:… <字母>` 和路径，再是每个文件的行数和路径；改名时路径都是新旧两个。
    static func parseRawNumstat(_ data: Data) throws -> [GitHostedFile] {
        var fields = data.split(separator: 0, omittingEmptySubsequences: false)[...]
        func text(_ field: Data) throws -> String {
            guard let text = String(data: field, encoding: .utf8) else { throw GitUnsupportedFileName() }
            return text
        }
        func next() throws -> String { try fields.popFirst().map(text) ?? "" }
        var files: [GitHostedFile] = []
        while let header = fields.first, header.first == UInt8(ascii: ":") {
            let letter = try next().split(separator: " ").last?.prefix(1) ?? ""
            let first = try next()
            let isPair = letter == "R" || letter == "C"
            files.append(GitHostedFile(path: isPair ? try next() : first, oldPath: isPair ? first : nil, status: String(letter),
                                       additions: 0, deletions: 0, binary: false))
        }
        var positions: [String: Int] = [:]
        for (index, file) in files.enumerated() { positions[file.path] = index }
        while let record = fields.popFirst(), !record.isEmpty {
            let parts = record.split(separator: UInt8(ascii: "\t"), maxSplits: 2, omittingEmptySubsequences: false)
            guard parts.count == 3 else { throw GitParseError(parser: "numstat", message: "expected three columns", record: String(decoding: record, as: UTF8.self)) }
            var path = try text(parts[2])
            if path.isEmpty {
                _ = try next()
                path = try next()
            }
            guard let index = positions[path] else { continue }
            let additions = Int(String(decoding: parts[0], as: UTF8.self)), deletions = Int(String(decoding: parts[1], as: UTF8.self))
            (files[index].additions, files[index].deletions, files[index].binary) = (additions ?? 0, deletions ?? 0, additions == nil)
        }
        return files
    }

    /// 补丁原文。`path` 为 `nil` 时是全部文件。`fullContext` 太长时退回普通补丁。
    public func hostedPatch(
        _ comparison: GitHostedComparison, path: String?, context: Int? = nil, fullContext: Bool, outputLimit: Int, in repository: URL
    ) async throws -> GitHostedPatch {
        var options = GitRunOptions.readOnly
        options.outputLimit = outputLimit
        func patch(_ context: Int?) async throws -> Data {
            let format = ["-p"] + (context.map { ["--unified=\($0)"] } ?? [])
            return try await runner.run(Self.arguments(comparison, format) + (path.map { [$0] } ?? []), in: repository, options: options).stdout
        }
        if fullContext {
            do {
                let full = try await patch(1_000_000)
                let lines = full.withUnsafeBytes { $0.reduce(into: 0) { $0 += $1 == UInt8(ascii: "\n") ? 1 : 0 } }
                if lines <= GitWorkingTreeCounter.fullContextLineLimit { return GitHostedPatch(patch: full, fullContext: true) }
            } catch let error as GitError {
                guard case .outputTooLarge = error else { throw error }
            }
        }
        return GitHostedPatch(patch: try await patch(context), fullContext: false)
    }

    /// 一个文件在某个提交（`revision`）或暂存区（`nil`）里的内容。
    public func hostedContent(of path: String, at revision: String?, limit: Int, in repository: URL) async throws -> GitHostedContent {
        var options = GitRunOptions.readOnly
        options.outputLimit = limit
        options.acceptedExitCodes = Set(0...255)
        do {
            // 冒号后面的路径从仓库根目录算；暂存区里有冲突时取自己这边的。
            let output = try await runner.run(["cat-file", "blob", "\(revision ?? ""):\(path)"], in: repository, options: options)
            return GitHostedContent(content: output.exitCode == 0 ? output.stdout : nil, tooLarge: false)
        } catch let error as GitError {
            guard case .outputTooLarge = error else { throw error }
            return GitHostedContent(content: nil, tooLarge: true)
        }
    }

    public func hostedStashes(in repository: URL) async throws -> [GitHostedStash] {
        let output = try await runner.run(["-c", "log.showSignature=false", "stash", "list", "--format=%gd%x00%gs%x00%ci"], in: repository, options: .readOnly)
        return output.stdout.split(separator: UInt8(ascii: "\n")).compactMap { line in
            let fields = line.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            return fields.count == 3 ? GitHostedStash(ref: fields[0], message: fields[1], date: fields[2]) : nil
        }
    }

    /// 文件清单，相对 `directory`。`ignored` 的每一项是 `**` 能跨目录的通配模式。
    public func hostedFileList(_ kind: GitHostedFileKind, limit: Int, in directory: URL) async throws -> GitHostedFileList {
        let arguments = switch kind {
        case .notIgnored: ["--cached", "--others", "--exclude-standard", "-z"]
        case .untracked: ["--others", "--exclude-standard", "-z"]
        case .ignored(let globs): ["--others", "--ignored", "--exclude-standard", "-z", "--"] + globs.map { ":(glob)\($0)" }
        }
        let output = try await runner.run(["ls-files"] + arguments, in: directory, options: .readOnly)
        let fields = output.stdout.split(separator: 0)
        let paths = try fields.prefix(limit).map {
            guard let path = String(data: $0, encoding: .utf8) else { throw GitUnsupportedFileName() }
            return path
        }
        return GitHostedFileList(paths: paths, truncated: fields.count > limit)
    }

    /// `base` 之后的提交说明，新的在前。`skippingEquivalent` 时去掉 `base` 那边已经有等价改动的。
    public func hostedMessages(since base: String, to head: String, limit: Int, skippingEquivalent: Bool, in repository: URL) async throws -> [GitHostedMessage] {
        let range = skippingEquivalent ? ["--cherry", "\(base)...\(head)"] : ["\(base)..\(head)"]
        let output = try await runner.run(
            ["-c", "log.showSignature=false", "log", "-z", "--format=%H%n%s%n%b"] + (limit > 0 ? ["--max-count=\(limit)"] : []) + range + ["--"],
            in: repository, options: .readOnly
        )
        return output.stdout.split(separator: 0).map { record in
            let parts = record.split(separator: UInt8(ascii: "\n"), maxSplits: 2, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            return GitHostedMessage(sha: parts[0], subject: parts.count > 1 ? parts[1] : "", body: parts.count > 2 ? parts[2] : "")
        }
    }

    /// 提交里这几个路径中，第一个不是空白的普通文件（不跟符号链接）；内容最多 `limit` 字节。
    public func firstHostedText(of paths: [String], at commit: String, limit: Int, in repository: URL) async throws -> GitHostedText? {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = Set(0...255) // 没有这个提交也只是没找到。
        let listed = try await runner.run(["--literal-pathspecs", "ls-tree", "-z", "--full-tree", commit, "--"] + paths, in: repository, options: options)
        var objects: [String: String] = [:]
        for record in listed.stdout.split(separator: 0).map({ String(decoding: $0, as: UTF8.self) }) {
            guard let tab = record.firstIndex(of: "\t") else { continue }
            let fields = record[..<tab].split(separator: " ")
            if fields.count == 3, fields[0] == "100644" || fields[0] == "100755" { objects[String(record[record.index(after: tab)...])] = String(fields[2]) }
        }
        for path in paths {
            guard let object = objects[path] else { continue }
            let content = try await runner.run(["cat-file", "blob", object], in: repository, options: .readOnly).stdout.prefix(limit)
            if content.contains(where: { !" \t\r\n\u{0B}\u{0C}".utf8.contains($0) }) { return GitHostedText(path: path, content: Data(content)) }
        }
        return nil
    }

    /// 三方合并一段文字；有冲突时为 `nil`。
    public func mergeText(base: String, current: String, intended: String) async throws -> String? {
        let directory = try SystemFiles.temporaryDirectory("ugit-merge")
        defer { try? FileManager.default.removeItem(at: directory) }
        for (name, text) in [("current", current), ("base", base), ("intended", intended)] {
            try Data(text.utf8).write(to: directory.appendingPathComponent(name))
        }
        var options = GitRunOptions.readOnly
        // 退出码是冲突的个数，最多 127。
        options.acceptedExitCodes = Set(0...127)
        let output = try await runner.run(["merge-file", "--stdout", "--quiet", "--", "current", "base", "intended"], in: directory, options: options)
        return output.exitCode == 0 ? output.stdoutString : nil
    }
}

// MARK: - 小问题

/// 一个只有一行答案的问题。固定成这几种，调用方不能借它跑任意 git 命令。
public enum GitQuestion: Sendable, Equatable {
    /// 引用或修订对应的提交。
    case commit(String)
    /// 引用在不在。
    case reference(String)
    /// 当前分支；游离时没有。
    case currentBranch
    /// 符号引用指向哪里，短名。
    case symbolicReference(String)
    case upstream
    case root
    case gitDirectory
    case commonDirectory
    case isInsideWorkingTree
    /// 路径相对仓库根目录的前缀。
    case prefix
    case config(String)
    case remotes
    case remoteURL(String)
    case mergeBase(String, String)
    /// 前一个是不是后一个的祖先（或同一个）。
    case isAncestor(String, of: String)
    /// `<左>...<右>` 各自独有的提交数，制表符分隔。
    case divergence(String, String)
    case commitCount(String)
    case isBranchName(String)
    case isReferenceName(String)
    case localBranches
    /// 匹配的引用名。
    case references(String)
    /// 含有这个提交的分支。
    case branchesContaining(String)
    /// 引用日志里 HEAD 最近到过的提交。
    case recentHeads(Int)
    case recentActions(Int)
    case objectType(String)
    case subject(String)
    /// 上游还没有的提交，`-` 开头的是上游已有等价改动的。
    case unpublished(upstream: String)
    case isIgnored(String)
    case trackedFiles(String)
    /// 未跟踪的文件逐个列，还是只列到目录。
    case status(allUntracked: Bool, ignored: Bool)
    case worktrees
    case diffStat(from: String, to: String)

    var arguments: [String] {
        switch self {
        case .commit(let name): ["rev-parse", "--verify", "\(name)^{commit}"]
        case .reference(let name): ["show-ref", "--verify", "--quiet", name]
        case .currentBranch: ["symbolic-ref", "--quiet", "--short", "HEAD"]
        case .symbolicReference(let name): ["symbolic-ref", "--quiet", "--short", name]
        case .upstream: ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{upstream}"]
        case .root: ["rev-parse", "--show-toplevel"]
        case .gitDirectory: ["rev-parse", "--path-format=absolute", "--git-dir"]
        case .commonDirectory: ["rev-parse", "--path-format=absolute", "--git-common-dir"]
        case .isInsideWorkingTree: ["rev-parse", "--is-inside-work-tree"]
        case .prefix: ["rev-parse", "--show-prefix"]
        case .config(let key): ["config", "--get", key]
        case .remotes: ["remote"]
        case .remoteURL(let name): ["remote", "get-url", name]
        case .mergeBase(let one, let other): ["merge-base", one, other]
        case .isAncestor(let one, let other): ["merge-base", "--is-ancestor", one, other]
        case .divergence(let left, let right): ["rev-list", "--left-right", "--count", "\(left)...\(right)", "--"]
        case .commitCount(let range): ["rev-list", "--count", range, "--"]
        case .isBranchName(let name): ["check-ref-format", "--branch", name]
        case .isReferenceName(let name): ["check-ref-format", name]
        case .localBranches: ["for-each-ref", "--format=%(refname:short)", "refs/heads/"]
        case .references(let pattern): ["for-each-ref", "--format=%(refname)", "--", pattern]
        case .branchesContaining(let commit): ["for-each-ref", "--contains", commit, "--format=%(refname)", "refs/heads", "refs/remotes"]
        case .recentHeads(let count): ["-c", "log.showSignature=false", "log", "-g", "--format=%H", "-n", String(count), "HEAD", "--"]
        case .recentActions(let count): ["-c", "log.showSignature=false", "log", "-g", "--format=%gs", "-n", String(count), "HEAD", "--"]
        case .objectType(let name): ["cat-file", "-t", name]
        case .subject(let commit): ["-c", "log.showSignature=false", "log", "-1", "--format=%s", commit, "--"]
        case .unpublished(let upstream): ["cherry", upstream, "HEAD"]
        case .isIgnored(let path): ["check-ignore", "--quiet", "--", path]
        case .trackedFiles(let path): ["ls-files", "--", path]
        case .status(let all, let ignored):
            ["status", "--porcelain=v1", "-z", "--untracked-files=\(all ? "all" : "normal")"] + (ignored ? ["--ignored"] : [])
        case .worktrees: ["worktree", "list", "--porcelain"]
        case .diffStat(let from, let to): ["diff", "--no-ext-diff", "--no-textconv", "--stat", "\(from)...\(to)", "--"]
        }
    }
}

public struct GitAnswer: Sendable, Equatable, Encodable {
    /// git 的输出；git 说「不是 / 没有」或出错时为 `nil`。
    public var value: String?
    /// `value` 为 `nil` 时 git 的原话，常常是空的。
    public var failure: String?
    public var exitCode: Int32
}

extension GitClient {
    public func answer(_ question: GitQuestion, in directory: URL) async throws -> GitAnswer {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = Set(0...255)
        options.timeout = .seconds(30)
        // check-ignore 不接受 --literal-pathspecs。
        let literal = if case .isIgnored = question { [String]() } else { ["--literal-pathspecs"] }
        let output = try await runner.run(literal + ["-c", "color.ui=false", "-c", "core.quotepath=false"] + question.arguments, in: directory, options: options)
        guard output.exitCode == 0 else {
            let said = output.stderrString.isEmpty ? output.stdoutString : output.stderrString
            return GitAnswer(failure: said.trimmingCharacters(in: .whitespacesAndNewlines), exitCode: output.exitCode)
        }
        guard let value = String(data: output.stdout, encoding: .utf8) else { throw GitUnsupportedFileName() }
        return GitAnswer(value: value, exitCode: 0)
    }

    /// 同时问几个，答案按顺序。
    public func answers(_ questions: [GitQuestion], in directory: URL) async throws -> [GitAnswer] {
        try await withThrowingTaskGroup(of: (Int, GitAnswer).self) { group in
            for (index, question) in questions.enumerated() { group.addTask { (index, try await answer(question, in: directory)) } }
            var answers = [GitAnswer?](repeating: nil, count: questions.count)
            for try await (index, answer) in group { answers[index] = answer }
            return answers.compactMap { $0 }
        }
    }
}

extension GitQuestion: Decodable {
    private enum Keys: CodingKey { case kind, name, other, count, all, ignored }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        // 名字不能像选项，也不能带换行。
        func text(_ key: Keys) throws -> String {
            let text = try values.decode(String.self, forKey: key)
            guard !text.isEmpty, !text.hasPrefix("-"), !text.contains(where: \.isNewline) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "Invalid \(key.stringValue)")
            }
            return text
        }
        func count() throws -> Int { try values.decode(Int.self, forKey: .count) }
        let kind = try values.decode(String.self, forKey: .kind)
        self = switch kind {
        case "commit": .commit(try text(.name))
        case "reference": .reference(try text(.name))
        case "current-branch": .currentBranch
        case "symbolic-reference": .symbolicReference(try text(.name))
        case "upstream": .upstream
        case "root": .root
        case "git-directory": .gitDirectory
        case "common-directory": .commonDirectory
        case "inside-working-tree": .isInsideWorkingTree
        case "prefix": .prefix
        case "config": .config(try text(.name))
        case "remotes": .remotes
        case "remote-url": .remoteURL(try text(.name))
        case "merge-base": .mergeBase(try text(.name), try text(.other))
        case "ancestor": .isAncestor(try text(.name), of: try text(.other))
        case "divergence": .divergence(try text(.name), try text(.other))
        case "commit-count": .commitCount(try text(.name))
        case "branch-name": .isBranchName(try text(.name))
        case "reference-name": .isReferenceName(try text(.name))
        case "local-branches": .localBranches
        case "references": .references(try text(.name))
        case "branches-containing": .branchesContaining(try text(.name))
        case "recent-heads": .recentHeads(try count())
        case "recent-actions": .recentActions(try count())
        case "object-type": .objectType(try text(.name))
        case "subject": .subject(try text(.name))
        case "unpublished": .unpublished(upstream: try text(.name))
        case "ignored": .isIgnored(try text(.name))
        case "tracked-files": .trackedFiles(try text(.name))
        case "status": .status(allUntracked: try values.decodeIfPresent(Bool.self, forKey: .all) ?? false,
                                ignored: try values.decodeIfPresent(Bool.self, forKey: .ignored) ?? false)
        case "worktrees": .worktrees
        case "diff-stat": .diffStat(from: try text(.name), to: try text(.other))
        default: throw DecodingError.dataCorruptedError(forKey: .kind, in: values, debugDescription: "Unknown question \(kind)")
        }
    }
}
