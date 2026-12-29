import Foundation

/// 工作区相对 HEAD 的改动，连同每个文件的增删行数（暂存与未暂存合在一起）。
public struct GitWorkingTreeState: Sendable, Equatable {
    public struct LineCount: Sendable, Equatable {
        public var additions: Int
        public var deletions: Int
        public var isBinary: Bool

        public init(additions: Int = 0, deletions: Int = 0, isBinary: Bool = false) {
            self.additions = additions
            self.deletions = deletions
            self.isBinary = isBinary
        }
    }

    public var root: URL
    public var gitDirectory: URL
    public var status: GitStatus
    /// 与 `status.entries` 一一对应。
    public var lineCounts: [LineCount]
}

extension GitClient {
    /// 一次读完工作区状态。git 子进程数是常数加上「要单独算」的少数文件（重命名、冲突、子模块、类型变化），
    /// 不随改动的文件数增长；未跟踪文件不起进程，直接数行。只读，不刷新 index。
    public func workingTreeState(at directory: URL) async throws -> GitWorkingTreeState {
        let layoutOutput = try await runner.run(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir"], in: directory, options: .readOnly
        )
        let lines = layoutOutput.stdoutString.split(separator: "\n").map(String.init)
        guard lines.count == 2 else {
            throw GitParseError(parser: "rev-parse", message: "expected two paths", record: layoutOutput.stdoutString)
        }
        let root = URL(fileURLWithPath: lines[0], isDirectory: true)
        async let statusTask = status(in: root)
        // 还没有提交时没有 HEAD 可比，退出码 128：全部按新文件数行。
        async let bulkTask = try? runner.run(GitWorkingTreeCounter.bulkArguments, in: root, options: .readOnly)
        let status = try await statusTask
        let bulk = GitWorkingTreeCounter.parseNumstat(await bulkTask?.stdout ?? Data())
        let counts = try await lineCounts(for: status, bulk: bulk, in: root)
        return GitWorkingTreeState(root: root, gitDirectory: URL(fileURLWithPath: lines[1], isDirectory: true), status: status, lineCounts: counts)
    }

    /// 暂存区里每个条目（模式、对象、阶段、路径）的指纹。
    public func indexFingerprint(in directory: URL) async throws -> String {
        let output = try await runner.run(["ls-files", "--stage", "-z", "--full-name", "--", ":(top)"], in: directory, options: .readOnly)
        // 两个起点不同的 FNV-1a：只用来发现变化，不防人故意撞。
        var hashes: (UInt64, UInt64) = (0xcbf2_9ce4_8422_2325, 0x6c62_272e_07bb_0142)
        output.stdout.withUnsafeBytes { bytes in
            for byte in bytes {
                hashes.0 = (hashes.0 ^ UInt64(byte)) &* 0x100_0000_01b3
                hashes.1 = (hashes.1 &+ UInt64(byte) &+ 1) &* 0x100_0000_01b3
            }
        }
        return "\(output.stdout.count)-\(String(hashes.0, radix: 16))-\(String(hashes.1, radix: 16))"
    }

    private func lineCounts(
        for status: GitStatus, bulk: [String: GitWorkingTreeState.LineCount], in root: URL
    ) async throws -> [GitWorkingTreeState.LineCount] {
        var counts = [GitWorkingTreeState.LineCount](repeating: .init(), count: status.entries.count)
        var fresh: [Int] = []
        var single: [Int] = []
        for (index, entry) in status.entries.enumerated() {
            if entry.kind == .untracked || status.branch.oid == nil {
                fresh.append(index)
            } else if GitWorkingTreeCounter.needsOwnDiff(entry) {
                single.append(index)
            } else {
                // 不在结果里：只有 stat 变了、内容没变，或先改后改回，都是 0 行。
                counts[index] = bulk[entry.path] ?? .init()
            }
        }

        if !fresh.isEmpty {
            let attributes = try await diffAttributes(of: fresh.map { status.entries[$0].path }, in: root)
            for index in fresh {
                try Task.checkCancellation()
                let path = status.entries[index].path
                counts[index] = GitWorkingTreeCounter.countNewFile(at: root.appendingPathComponent(path).path, attribute: attributes[path])
            }
        }

        try await withThrowingTaskGroup(of: (Int, GitWorkingTreeState.LineCount).self) { group in
            var next = 0
            func enqueue() {
                guard next < single.count else { return }
                let index = single[next]
                next += 1
                let entry = status.entries[index]
                group.addTask {
                    let paths = [entry.path] + (entry.originalPath.map { [$0] } ?? [])
                    let output = try await self.runner.run(GitWorkingTreeCounter.patchArguments + paths, in: root, options: .readOnly)
                    return (index, GitWorkingTreeCounter.countPatch(output.stdout))
                }
            }
            for _ in 0..<GitCleanupScanner.defaultConcurrency { enqueue() }
            while let (index, count) = try await group.next() {
                counts[index] = count
                enqueue()
            }
        }
        return counts
    }

    /// 新文件的 `diff` 属性（`.gitattributes` 里的 `binary` / `-diff` / `diff`），没写的不在结果里。
    private func diffAttributes(of paths: [String], in root: URL) async throws -> [String: String] {
        var options = GitRunOptions.readOnly
        options.standardInput = Data(paths.joined(separator: "\0").utf8) + [0]
        let output = try await runner.run(["check-attr", "-z", "--stdin", "diff"], in: root, options: options)
        let fields = output.stdout.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        var attributes: [String: String] = [:]
        for index in stride(from: 0, to: fields.count - 2, by: 3) where fields[index + 2] != "unspecified" {
            attributes[fields[index]] = fields[index + 2]
        }
        return attributes
    }
}

/// 一个文件的补丁要和谁比。
public enum GitWorkingTreeDiffSection: String, Sendable, CaseIterable {
    /// 工作区对 HEAD（暂存与未暂存合在一起）。
    case all = ""
    case staged
    case unstaged
}

extension GitClient {
    /// 单个改动文件的补丁原文；文件不在 `status` 里时为 `nil`。新文件（未跟踪，或仓库还没有提交）与空文件比。
    ///
    /// - Parameter fullContext: 带上整个文件的上下文；超过 `fullContextLineLimit` 行或 `outputLimit` 时退回普通补丁，
    ///   返回值的第二项说明实际给的是哪种。
    public func workingTreePatch(
        of path: String, section: GitWorkingTreeDiffSection, fullContext: Bool, outputLimit: Int, at directory: URL
    ) async throws -> (patch: Data, isFullContext: Bool)? {
        let root = try await repositoryRoot(for: directory)
        let status = try await status(in: root)
        guard let entry = status.entries.first(where: { $0.path == path }) else { return nil }
        var options = GitRunOptions.readOnly
        options.outputLimit = outputLimit

        let isNew = entry.kind == .untracked || status.branch.oid == nil
        if isNew, section != .staged {
            guard let type = try? FileManager.default.attributesOfItem(atPath: root.appendingPathComponent(path).path)[.type] as? FileAttributeType
            else { return (Data("File has been deleted".utf8), false) }
            if type == .typeDirectory { return (Data(), false) }
            options.acceptedExitCodes = [0, 1]
            return (try await runner.run(GitWorkingTreeCounter.newFileArguments + [path], in: root, options: options).stdout, false)
        }

        func patch(full: Bool) async throws -> Data {
            var arguments = GitWorkingTreeCounter.globalOptions + ["diff"]
            if section == .staged { arguments.append("--cached") }
            arguments += ["--no-ext-diff", "--no-textconv"]
            if full { arguments.append("--unified=1000000") }
            if section == .all { arguments.append("HEAD") }
            arguments += ["--", path] + (entry.originalPath.map { [$0] } ?? [])
            return try await runner.run(arguments, in: root, options: options).stdout
        }
        if fullContext, !isNew {
            do {
                let full = try await patch(full: true)
                let lines = full.withUnsafeBytes { $0.reduce(into: 0) { $0 += $1 == UInt8(ascii: "\n") ? 1 : 0 } }
                if lines <= GitWorkingTreeCounter.fullContextLineLimit { return (full, true) }
            } catch let error as GitError {
                guard case .outputTooLarge = error else { throw error }
            }
        }
        return (try await patch(full: false), false)
    }
}

/// `workingTreeState` 的参数与计数（拆出来便于单测）。
enum GitWorkingTreeCounter {
    static let fullContextLineLimit = 10_000
    static let newFileArguments = globalOptions + ["diff", "--no-ext-diff", "--no-textconv", "--no-index", "--", "/dev/null"]
    static let globalOptions = ["--literal-pathspecs", "-c", "color.ui=false", "-c", "core.quotepath=false"]
    /// `--no-renames`：重命名的文件另外单独算，其余文件的结果与逐个 `git diff HEAD -- <文件>` 一致。
    static let bulkArguments = globalOptions + ["diff", "--no-ext-diff", "--no-textconv", "--no-renames", "--numstat", "-z", "HEAD"]
    static let patchArguments = globalOptions + ["diff", "--no-ext-diff", "--no-textconv", "HEAD", "--"]

    /// 整批的 numstat 说不准的：重命名要成对比；冲突、子模块输出的不是普通补丁；类型变化（文件 ↔ 符号链接）补丁里是一删一增。
    static func needsOwnDiff(_ entry: GitStatusEntry) -> Bool {
        switch entry.kind {
        case .renamed, .copied, .unmerged: return true
        case .ordinary: return entry.submodule != nil || entry.index == .typeChanged || entry.worktree == .typeChanged
        case .untracked, .ignored: return false
        }
    }

    static func parseNumstat(_ data: Data) -> [String: GitWorkingTreeState.LineCount] {
        var counts: [String: GitWorkingTreeState.LineCount] = [:]
        for record in data.split(separator: 0, omittingEmptySubsequences: true) {
            let fields = record.split(separator: UInt8(ascii: "\t"), maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { continue }
            let path = String(decoding: fields[2], as: UTF8.self)
            if let additions = Int(String(decoding: fields[0], as: UTF8.self)), let deletions = Int(String(decoding: fields[1], as: UTF8.self)) {
                counts[path] = .init(additions: additions, deletions: deletions)
            } else {
                counts[path] = .init(isBinary: true)
            }
        }
        return counts
    }

    static func countPatch(_ patch: Data) -> GitWorkingTreeState.LineCount {
        var count = GitWorkingTreeState.LineCount()
        var inHunk = false
        for line in patch.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true) {
            if line.starts(with: "diff --git ".utf8) {
                inHunk = false
            } else if line.starts(with: "@@ ".utf8) {
                inHunk = true
            } else if inHunk {
                if line.first == UInt8(ascii: "+") { count.additions += 1 }
                if line.first == UInt8(ascii: "-") { count.deletions += 1 }
            } else if line.starts(with: "Binary files ".utf8) || line.elementsEqual("GIT binary patch".utf8) {
                count.isBinary = true
            }
        }
        return count
    }

    /// 与 `git diff --no-index /dev/null <文件>` 的行数一致：前 8000 字节里有 NUL 就算二进制（属性优先），
    /// 末尾没有换行也算一行，符号链接是一行目标路径。目录（内嵌的仓库）、读不了的和已经不在的记 0。
    static func countNewFile(at path: String, attribute: String?) -> GitWorkingTreeState.LineCount {
        let manager = FileManager.default
        guard let type = try? manager.attributesOfItem(atPath: path)[.type] as? FileAttributeType else { return .init() }
        if type == .typeSymbolicLink { return .init(additions: 1) }
        guard type == .typeRegular, let handle = FileHandle(forReadingAtPath: path) else { return .init() }
        defer { try? handle.close() }
        if attribute == "unset" { return .init(isBinary: true) }
        var additions = 0
        var isFirst = true
        var last: UInt8 = UInt8(ascii: "\n")
        while let chunk = try? handle.read(upToCount: 1 << 20), !chunk.isEmpty {
            if isFirst, attribute != "set", chunk.prefix(8000).contains(0) { return .init(isBinary: true) }
            isFirst = false
            additions += chunk.withUnsafeBytes { buffer in buffer.reduce(into: 0) { $0 += $1 == UInt8(ascii: "\n") ? 1 : 0 } }
            last = chunk[chunk.index(before: chunk.endIndex)]
        }
        return .init(additions: additions + (last == UInt8(ascii: "\n") ? 0 : 1))
    }
}
