import Foundation

// 工作区检查点，从 tolo（Apache-2.0，sourcecontrol/checkpoint.go）移植。
//
// 检查点是一个不在任何分支上的提交，内容是当时工作区里没被忽略的全部文件。保存时不碰用户的暂存区；
// 新对象先写进隔离目录，都没问题才搬进仓库，所以太大或失败的保存不留垃圾。

/// 检查点太大，没有保存，仓库没有变。
public struct GitCheckpointTooLarge: Error, Sendable, Equatable {
    public var bytes: Int
    public var limit: Int
}

/// 有不是 UTF-8 的文件名（Linux 上可能），用字符串传会变样；还没动工作区。
public struct GitUnsupportedFileName: Error, Sendable, Equatable {}

public struct GitCheckpointChange: Sendable, Equatable, Encodable {
    public var path: String
    public var oldPath: String?
    /// added / deleted / modified / renamed。
    public var status: String
    public var additions = 0
    public var deletions = 0
}

public struct GitCheckpointStats: Sendable, Equatable, Encodable {
    public var filesChanged = 0
    public var additions = 0
    public var deletions = 0
}

public struct GitCheckpointPreview: Sendable, Equatable, Encodable {
    public var hasUnsavedChanges: Bool
    public var stats: GitCheckpointStats
    /// 最多 500 个；`stats` 算全部。
    public var files: [GitCheckpointChange]
    public var truncated: Bool
}

extension GitClient {
    /// 超过这么多个文件就整棵树一起恢复，不逐个处理。
    static let checkpointTargetedLimit = 512
    static let checkpointPreviewLimit = 500

    private static let checkpointFlags = ["--literal-pathspecs", "-c", "color.ui=false", "-c", "core.quotepath=false", "-c", "core.fsmonitor=false"]
    private static let checkpointIdentity = [
        "GIT_AUTHOR_NAME": "Tolo", "GIT_AUTHOR_EMAIL": "tolo@users.noreply.local",
        "GIT_COMMITTER_NAME": "Tolo", "GIT_COMMITTER_EMAIL": "tolo@users.noreply.local",
    ]

    /// 隔离目录和仓库自己的对象目录。
    private struct Quarantine {
        var root: URL
        var directory: URL
        var objects: URL
        var environment: [String: String] {
            GitClient.checkpointIdentity.merging(["GIT_OBJECT_DIRECTORY": directory.path, "GIT_ALTERNATE_OBJECT_DIRECTORIES": objects.path]) { $1 }
        }
    }

    // MARK: 保存

    /// 把工作区现在的样子记到 `ref`，返回提交。`limit` 是新增对象的字节上限；这一组里还没有检查点时不设限，
    /// 除非 `limitsFirst`。
    @discardableResult
    public func saveCheckpoint(_ ref: String, limit: Int, limitsFirst: Bool = false, in directory: URL) async throws -> String {
        try await withQuarantine(in: directory) { quarantine in
            let tree = try await snapshot(quarantine)
            let commit = try await checkpointGit(["-c", "commit.gpgsign=false", "commit-tree", tree, "-m", "tolo checkpoint \(ref)"],
                                                 quarantine.environment, in: quarantine.root).trimmed
            if limit > 0 {
                var isLimited = limitsFirst
                if !isLimited {
                    // `…/checkpoints/<会话>/`：同一个会话之前有没有保存过。
                    let scope = ref.split(separator: "/", omittingEmptySubsequences: false).prefix(4).joined(separator: "/") + "/"
                    isLimited = try await !checkpointGit(["for-each-ref", "--count=1", "--format=%(refname)", scope], in: quarantine.root).trimmed.isEmpty
                }
                let bytes = isLimited ? try Self.size(of: quarantine.directory) : 0
                if bytes > limit { throw GitCheckpointTooLarge(bytes: bytes, limit: limit) }
            }
            try Self.promote(quarantine)
            _ = try await checkpointGit(["update-ref", ref, commit], in: quarantine.root)
            return commit
        }
    }

    private func withQuarantine<Result: Sendable>(in directory: URL, _ body: (Quarantine) async throws -> Result) async throws -> Result {
        let root = URL(fileURLWithPath: try await checkpointGit(["rev-parse", "--show-toplevel"], in: directory).trimmingCharacters(in: .newlines), isDirectory: true)
        let common = try await checkpointGit(["rev-parse", "--git-common-dir"], in: root).trimmingCharacters(in: .newlines)
        let temporary = try SystemFiles.temporaryDirectory("tolo-checkpoint")
        defer { try? FileManager.default.removeItem(at: temporary) }
        return try await body(Quarantine(
            root: root, directory: temporary,
            objects: URL(fileURLWithPath: common, isDirectory: true, relativeTo: root).absoluteURL.appendingPathComponent("objects", isDirectory: true)
        ))
    }

    /// 工作区的树对象，写在隔离目录里。用自己的 index，从 HEAD 起步。
    private func snapshot(_ quarantine: Quarantine) async throws -> String {
        let directory = try SystemFiles.temporaryDirectory("tolo-checkpoint-index")
        defer { try? FileManager.default.removeItem(at: directory) }
        var environment = quarantine.environment
        environment["GIT_INDEX_FILE"] = directory.appendingPathComponent("index").path
        if try await checkpointHasHead(in: quarantine.root) { _ = try await checkpointGit(["read-tree", "HEAD"], environment, in: quarantine.root) }
        _ = try await checkpointGit(["add", "-A"], environment, in: quarantine.root)
        return try await checkpointGit(["write-tree"], environment, in: quarantine.root).trimmed
    }

    private func checkpointHasHead(in root: URL) async throws -> Bool {
        try await runner.run(["rev-parse", "--verify", "--quiet", "HEAD"], in: root,
                             options: GitRunOptions(optionalLocks: false, acceptedExitCodes: Set(0...255))).exitCode == 0
    }

    /// 只要标准输出；失败时带上 git 的原话。
    private func checkpointGit(_ arguments: [String], _ environment: [String: String] = [:], input: Data? = nil, in root: URL) async throws -> String {
        let output = try await runner.run(Self.checkpointFlags + arguments, in: root, options: GitRunOptions(environment: environment, standardInput: input))
        return output.stdoutString
    }

    private static func size(of directory: URL) throws -> Int {
        var failure: (any Error)?
        let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.fileSizeKey, .isDirectoryKey]) { _, error in
            failure = error
            return false
        }
        var total = 0
        while let url = files?.nextObject() as? URL {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .isDirectoryKey])
            if values.isDirectory != true { total += values.fileSize ?? 0 }
        }
        if let failure { throw failure }
        return total
    }

    /// 把新对象搬进仓库。对象按内容命名，已经有同名的就是同一个，不覆盖。
    private static func promote(_ quarantine: Quarantine) throws {
        let files = FileManager.default
        for relative in try files.subpathsOfDirectory(atPath: quarantine.directory.path) {
            let source = quarantine.directory.appendingPathComponent(relative), target = quarantine.objects.appendingPathComponent(relative)
            var isDirectory: ObjCBool = false
            guard files.fileExists(atPath: source.path, isDirectory: &isDirectory), !isDirectory.boolValue, !files.fileExists(atPath: target.path) else { continue }
            try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            if SystemFiles.replace(target, with: source) == nil { continue }
            // 临时目录在另一个磁盘：先拷到旁边再改名，别人不会读到半个对象。
            let partial = target.deletingLastPathComponent().appendingPathComponent(".tolo-obj-\(UUID().uuidString)")
            defer { try? files.removeItem(at: partial) }
            try files.copyItem(at: source, to: partial)
            if let reason = SystemFiles.replace(target, with: partial), !files.fileExists(atPath: target.path) {
                throw GitError.launchFailed("Cannot store checkpoint objects: \(reason)")
            }
        }
    }

    // MARK: 比较

    /// 从 `from` 到 `to` 改了多少。
    public func checkpointStats(from: String, to: String, in directory: URL) async throws -> GitCheckpointStats {
        let trees = try await [checkpointTree(from, in: directory), checkpointTree(to, in: directory)]
        return Self.numstat(try await checkpointGit(["diff", "--numstat", "-z", "-M"] + trees, in: directory)).stats
    }

    private func checkpointTree(_ ref: String, in directory: URL) async throws -> String {
        try await checkpointGit(["rev-parse", "--verify", "\(ref)^{tree}"], in: directory).trimmed
    }

    /// 恢复到 `ref` 会改哪些文件。不在仓库里留下任何东西。
    public func previewCheckpoint(_ ref: String, in directory: URL) async throws -> GitCheckpointPreview {
        try await withQuarantine(in: directory) { quarantine in
            let target = try await checkpointTree(ref, in: quarantine.root)
            let live = try await snapshot(quarantine)
            async let status = checkpointGit(["status", "--porcelain"], in: quarantine.root)
            async let numbers = checkpointGit(["diff", "--numstat", "-z", "-M", live, target], quarantine.environment, in: quarantine.root)
            async let names = checkpointGit(["diff", "--name-status", "-z", "-M", live, target], quarantine.environment, in: quarantine.root)
            let (counts, stats) = Self.numstat(try await numbers)
            var files = Self.nameStatus(try await names)
            let truncated = files.count > Self.checkpointPreviewLimit
            if truncated { files.removeLast(files.count - Self.checkpointPreviewLimit) }
            for index in files.indices {
                if let count = counts[files[index].path] { (files[index].additions, files[index].deletions) = count }
            }
            let hasUnsaved = ((try? await status) ?? "").trimmed.isEmpty == false
            return GitCheckpointPreview(hasUnsavedChanges: hasUnsaved, stats: stats, files: files, truncated: truncated)
        }
    }

    private static func fields(_ raw: String) -> [String] { raw.split(separator: "\0", omittingEmptySubsequences: false).map(String.init) }

    static func numstat(_ raw: String) -> (counts: [String: (Int, Int)], stats: GitCheckpointStats) {
        var counts: [String: (Int, Int)] = [:]
        var stats = GitCheckpointStats()
        var parts = fields(raw)[...]
        while let part = parts.popFirst() {
            let columns = part.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard columns.count == 3 else { continue }
            var path = String(columns[2])
            // 改名写成「增 删 空」，后面两段是旧路径和新路径。二进制文件的数字是 `-`，算 0。
            if path.isEmpty {
                guard parts.popFirst() != nil, let new = parts.popFirst() else { break }
                path = new
            }
            let count = (Int(columns[0]) ?? 0, Int(columns[1]) ?? 0)
            counts[path] = count
            stats.filesChanged += 1
            stats.additions += count.0
            stats.deletions += count.1
        }
        return (counts, stats)
    }

    static func nameStatus(_ raw: String) -> [GitCheckpointChange] {
        var changes: [GitCheckpointChange] = []
        var parts = fields(raw)[...]
        while let code = parts.popFirst() {
            guard let kind = code.first, let path = parts.popFirst() else { continue }
            switch kind {
            case "R", "C":
                guard let new = parts.popFirst() else { break }
                changes.append(GitCheckpointChange(path: new, oldPath: path, status: "renamed"))
            case "A": changes.append(GitCheckpointChange(path: path, status: "added"))
            case "D": changes.append(GitCheckpointChange(path: path, status: "deleted"))
            default: changes.append(GitCheckpointChange(path: path, status: code == "T" ? "type" : "modified"))
            }
        }
        return changes
    }

    // MARK: 恢复

    /// 把工作区恢复成 `ref` 的样子，先把现在的样子存到 `safety`，存不下就不恢复。被忽略的文件不动；
    /// 暂存区重置到 HEAD，所以恢复出来的改动都是未暂存的。中途失败时停下，`safety` 还在。
    /// - Returns: 从恢复前到恢复后改了多少。
    public func restoreCheckpoint(_ ref: String, safety: String?, limit: Int, in directory: URL) async throws -> GitCheckpointStats {
        guard let target = try? await checkpointTree(ref, in: directory) else { throw GitHostedChangeRefused(message: "Checkpoint not found") }
        var stats = GitCheckpointStats()
        if let safety {
            try await saveCheckpoint(safety, limit: limit, in: directory)
            stats = (try? await checkpointStats(from: safety, to: ref, in: directory)) ?? stats
        }
        let (root, changes) = try await withQuarantine(in: directory) { quarantine in
            let live = try await snapshot(quarantine)
            let names = try await runner.run(Self.checkpointFlags + ["diff", "--name-status", "-z", "--no-renames", live, target], in: quarantine.root,
                                             options: GitRunOptions(environment: quarantine.environment))
            guard let text = String(data: names.stdout, encoding: .utf8) else { throw GitUnsupportedFileName() }
            return (quarantine.root, Self.nameStatus(text))
        }
        if changes.count > Self.checkpointTargetedLimit {
            // clean 不带 -x：被忽略的文件（.env、node_modules）留着。
            _ = try await checkpointGit(["read-tree", "--reset", "-u", target], in: root)
            _ = try await checkpointGit(["clean", "-fd"], in: root)
        } else if !changes.isEmpty {
            try await restore(changes, from: target, in: root)
        }
        if try await checkpointHasHead(in: root) {
            _ = try await checkpointGit(["reset", "--mixed", "HEAD"], in: root)
        } else {
            _ = try await checkpointGit(["read-tree", "--empty"], in: root)
        }
        return stats
    }

    private func restore(_ changes: [GitCheckpointChange], from tree: String, in root: URL) async throws {
        let ignored = try await ignoredPaths(changes.map(\.path), in: root)
        let changes = changes.filter { !ignored.contains($0.path) }
        // 先核对全部路径再动手。
        for change in changes { _ = try Self.containedURL(change.path, in: root) }
        for change in changes where change.status == "deleted" || change.status == "type" {
            try Self.removeItem(change.path, in: root)
            if change.status == "deleted" { try Self.removeEmptyParents(of: change.path, in: root) }
        }
        let restored = changes.filter { $0.status != "deleted" }.map(\.path)
        for path in restored {
            let url = try Self.containedURL(path, in: root)
            let type = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.type] as? FileAttributeType
            if type == .typeDirectory { try Self.removeItem(path, in: root) }
        }
        guard !restored.isEmpty else { return }
        let directory = try SystemFiles.temporaryDirectory("tolo-checkpoint-restore")
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = Self.checkpointIdentity.merging(["GIT_INDEX_FILE": directory.appendingPathComponent("index").path]) { $1 }
        _ = try await checkpointGit(["read-tree", tree], environment, in: root)
        _ = try await checkpointGit(["checkout-index", "-f", "--stdin", "-z"], environment, input: Self.pathspecs(restored), in: root)
    }

    private func ignoredPaths(_ paths: [String], in root: URL) async throws -> Set<String> {
        let output = try await runner.run(
            ["-c", "color.ui=false", "-c", "core.quotepath=false", "check-ignore", "--no-index", "-z", "--stdin"], in: root,
            options: GitRunOptions(standardInput: Self.pathspecs(paths), optionalLocks: false, acceptedExitCodes: [0, 1])
        )
        return Set(Self.fields(output.stdoutString).filter { !$0.isEmpty })
    }

    /// 删掉因此变空的上级目录，不删仓库本身。
    private static func removeEmptyParents(of path: String, in root: URL) throws {
        var parts = path.split(separator: "/").dropLast()
        while !parts.isEmpty, parts.last != ".git" {
            let url = try containedURL(parts.joined(separator: "/"), in: root)
            guard SystemFiles.removeEmptyDirectory(url) else { return }
            parts = parts.dropLast()
        }
    }
}

private extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
}
