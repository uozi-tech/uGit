import Foundation

// MARK: - 模型

/// `git status --porcelain=v2` 的解析结果。
public struct GitStatus: Sendable, Equatable {
    public var branch: GitBranchStatus
    /// `--show-stash` 给出的 stash 条数；没有 stash 时 git 不输出这一行，记为 0。
    public var stashCount: Int
    public var entries: [GitStatusEntry]

    public init(branch: GitBranchStatus, stashCount: Int = 0, entries: [GitStatusEntry]) {
        self.branch = branch
        self.stashCount = stashCount
        self.entries = entries
    }

    /// 工作区是否有任何改动：除被忽略的文件外有任何条目（含未跟踪、冲突）。
    public var hasLocalChanges: Bool {
        entries.contains { $0.kind != .ignored }
    }
}

/// `# branch.*` 头部。
public struct GitBranchStatus: Sendable, Equatable {
    public enum Head: Sendable, Equatable {
        case branch(String)
        case detached
    }

    /// 当前提交；新仓库还没有提交时为 `nil`（git 输出 `(initial)`）。
    public var oid: String?
    public var head: Head
    /// 上游分支，如 `origin/main`；没配置上游时为 `nil`。
    public var upstream: String?
    /// 相对上游的领先 / 落后数。配置了上游但上游分支已删除（gone）时也为 `nil`。
    public var aheadBehind: AheadBehind?

    public struct AheadBehind: Sendable, Equatable {
        public var ahead: Int
        public var behind: Int

        public init(ahead: Int, behind: Int) {
            self.ahead = ahead
            self.behind = behind
        }
    }

    public init(oid: String?, head: Head, upstream: String? = nil, aheadBehind: AheadBehind? = nil) {
        self.oid = oid
        self.head = head
        self.upstream = upstream
        self.aheadBehind = aheadBehind
    }

    /// 分支名；分离头指针时为 `nil`。
    public var branchName: String? {
        if case .branch(let name) = head { return name }
        return nil
    }
}

/// XY 状态码里的单个字母。
public enum GitStatusCode: Character, Sendable, Equatable {
    case unmodified = "."
    case modified = "M"
    case typeChanged = "T"
    case added = "A"
    case deleted = "D"
    case renamed = "R"
    case copied = "C"
    case updatedButUnmerged = "U"
    case untracked = "?"
    case ignored = "!"
}

/// 冲突类型（porcelain v2 `u` 行的 XY 组合）。
public enum GitConflictKind: Sendable, Equatable {
    case bothDeleted       // DD
    case addedByUs         // AU
    case deletedByThem     // UD
    case addedByThem       // UA
    case deletedByUs       // DU
    case bothAdded         // AA
    case bothModified      // UU

    init?(index: GitStatusCode, worktree: GitStatusCode) {
        switch (index, worktree) {
        case (.deleted, .deleted): self = .bothDeleted
        case (.added, .updatedButUnmerged): self = .addedByUs
        case (.updatedButUnmerged, .deleted): self = .deletedByThem
        case (.updatedButUnmerged, .added): self = .addedByThem
        case (.deleted, .updatedButUnmerged): self = .deletedByUs
        case (.added, .added): self = .bothAdded
        case (.updatedButUnmerged, .updatedButUnmerged): self = .bothModified
        default: return nil
        }
    }
}

/// 子模块状态（`<sub>` 字段）。非子模块条目为 `nil`。
public struct GitSubmoduleState: Sendable, Equatable {
    /// 子模块指向的提交变了（C）。
    public var commitChanged: Bool
    /// 子模块里有已跟踪文件的修改（M）。
    public var hasTrackedChanges: Bool
    /// 子模块里有未跟踪文件（U）。
    public var hasUntrackedChanges: Bool

    public init(commitChanged: Bool, hasTrackedChanges: Bool, hasUntrackedChanges: Bool) {
        self.commitChanged = commitChanged
        self.hasTrackedChanges = hasTrackedChanges
        self.hasUntrackedChanges = hasUntrackedChanges
    }
}

/// 一条文件状态。
public struct GitStatusEntry: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable {
        /// `1` 行：普通修改。
        case ordinary
        /// `2` 行 R：重命名，带相似度（0–100）。
        case renamed(similarity: Int)
        /// `2` 行 C：复制，带相似度。
        case copied(similarity: Int)
        /// `u` 行：未合并。
        case unmerged(GitConflictKind)
        /// `?` 行。
        case untracked
        /// `!` 行（需 `--ignored`）。
        case ignored
    }

    public var kind: Kind
    /// 工作区相对路径（重命名 / 复制时是新路径）。
    public var path: String
    /// 重命名 / 复制前的路径。
    public var originalPath: String?
    /// X：暂存区相对 HEAD。
    public var index: GitStatusCode
    /// Y：工作区相对暂存区。
    public var worktree: GitStatusCode
    public var submodule: GitSubmoduleState?

    public init(
        kind: Kind,
        path: String,
        originalPath: String? = nil,
        index: GitStatusCode,
        worktree: GitStatusCode,
        submodule: GitSubmoduleState? = nil
    ) {
        self.kind = kind
        self.path = path
        self.originalPath = originalPath
        self.index = index
        self.worktree = worktree
        self.submodule = submodule
    }

    public var id: String { path }

    /// 暂存区有改动。
    public var hasStagedChanges: Bool {
        switch kind {
        case .ordinary, .renamed, .copied: index != .unmodified
        case .unmerged, .untracked, .ignored: false
        }
    }

    /// 工作区有未暂存改动（含未跟踪）。
    public var hasUnstagedChanges: Bool {
        switch kind {
        case .ordinary, .renamed, .copied: worktree != .unmodified
        case .untracked: true
        case .unmerged, .ignored: false
        }
    }
}

// MARK: - 解析器

/// `git status --porcelain=v2 -z` 的参数与解析器。两者放在一起，改 flag 时同步改解析。
///
/// 参数说明：
/// - `--porcelain=v2`：机器可读、跨版本稳定的格式，含分支头、子模块状态、冲突类型。
/// - `-z`：记录以 NUL 结尾，路径原样输出、不做 C 风格转义，空格 / 中文 / 换行都安全；
///   重命名的原路径作为下一条 NUL 记录给出。
/// - `--branch`：输出 `# branch.*` 头（oid / head / upstream / ahead-behind）。
/// - `--show-stash`：输出 `# stash <N>`。
/// - `--untracked-files=all`：未跟踪目录展开到文件（覆盖用户的 `status.showUntrackedFiles`）。
/// - `--find-renames`：显式开启暂存区重命名检测（覆盖用户的 `status.renames`）。
/// - `--ignored=matching`（可选）：列出被忽略的路径。
public enum GitStatusParser {
    public static func arguments(includeIgnored: Bool = false) -> [String] {
        var args = [
            "status",
            "--porcelain=v2",
            "-z",
            "--branch",
            "--show-stash",
            "--untracked-files=all",
            "--find-renames",
        ]
        if includeIgnored {
            args.append("--ignored=matching")
        }
        return args
    }

    /// 仓库列表指示器用的轻量 status（标题栏下拉 / 欢迎页 / ⌘K 的「有未提交的改动」与 ahead / behind），
    /// 后台对库里每个仓库各跑一次，输出同样交给 `parse(_:)`。与 `arguments(includeIgnored:)` 的差别：
    /// - `--untracked-files=normal`：未跟踪目录只报目录本身、不逐个展开文件（只关心「有没有」，大目录省下遍历）；
    ///   同样覆盖用户的 `status.showUntrackedFiles`（设成 `no` 时会漏报未跟踪文件）。
    /// - `--no-renames`：不做暂存区重命名检测（有没有改动不受影响，省掉相似度计算；覆盖 `status.renames`）。
    /// - 不带 `--show-stash`：指示器不显示储藏数，少读一次 stash reflog。
    /// - `--ahead-behind`：显式计算 `# branch.ab`（覆盖 `status.aheadBehind`），指示器要显示领先 / 落后。
    public static let summaryArguments = [
        "status",
        "--porcelain=v2",
        "-z",
        "--branch",
        "--untracked-files=normal",
        "--no-renames",
        "--ahead-behind",
    ]

    /// 记录全程按字节切，不按 `Character`：路径以组合符开头时会和前面的空格并成一个字符，按字符切就少一段。
    private typealias Bytes = Slice<UnsafeRawBufferPointer>

    public static func parse(_ data: Data) throws -> GitStatus {
        try data.withUnsafeBytes { try parse(records: $0.split(separator: 0, omittingEmptySubsequences: true)) }
    }

    private static func parse(records: [Bytes]) throws -> GitStatus {
        var branch = GitBranchStatus(oid: nil, head: .detached)
        var stashCount = 0
        var entries: [GitStatusEntry] = []

        var index = 0
        while index < records.count {
            let record = records[index]
            index += 1
            guard let marker = record.first else { continue }

            switch marker {
            case UInt8(ascii: "#"):
                try parseHeader(string(record), branch: &branch, stashCount: &stashCount)
            case UInt8(ascii: "1"):
                entries.append(try parseOrdinary(record))
            case UInt8(ascii: "2"):
                guard index < records.count else {
                    throw GitParseError(parser: "status", message: "rename record without original path", record: string(record))
                }
                entries.append(try parseRenamed(record, originalPath: string(records[index])))
                index += 1
            case UInt8(ascii: "u"):
                entries.append(try parseUnmerged(record))
            case UInt8(ascii: "?"):
                entries.append(GitStatusEntry(kind: .untracked, path: try pathAfterMarker(record), index: .untracked, worktree: .untracked))
            case UInt8(ascii: "!"):
                entries.append(GitStatusEntry(kind: .ignored, path: try pathAfterMarker(record), index: .ignored, worktree: .ignored))
            default:
                throw GitParseError(parser: "status", message: "unknown record type", record: string(record))
            }
        }
        return GitStatus(branch: branch, stashCount: stashCount, entries: entries)
    }

    // MARK: 头部

    private static func parseHeader(_ record: String, branch: inout GitBranchStatus, stashCount: inout Int) throws {
        let parts = record.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3 else { return }  // 未来新增的头部：忽略
        let key = parts[1]
        let value = String(parts[2])
        switch key {
        case "branch.oid":
            branch.oid = value == "(initial)" ? nil : value
        case "branch.head":
            branch.head = value == "(detached)" ? .detached : .branch(value)
        case "branch.upstream":
            branch.upstream = value
        case "branch.ab":
            let numbers = value.split(separator: " ")
            guard numbers.count == 2,
                  numbers[0].hasPrefix("+"), numbers[1].hasPrefix("-"),
                  let ahead = Int(numbers[0].dropFirst()),
                  let behind = Int(numbers[1].dropFirst())
            else {
                throw GitParseError(parser: "status", message: "malformed branch.ab", record: record)
            }
            branch.aheadBehind = .init(ahead: ahead, behind: behind)
        case "stash":
            stashCount = Int(value) ?? 0
        default:
            break
        }
    }

    // MARK: 条目

    /// `1 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <path>`
    private static func parseOrdinary(_ record: Bytes) throws -> GitStatusEntry {
        let fields = try split(record, fieldCount: 9)
        let (x, y) = try statusCodes(fields[1], record: record)
        return GitStatusEntry(
            kind: .ordinary,
            path: string(fields[8]),
            index: x,
            worktree: y,
            submodule: try submoduleState(fields[2], record: record)
        )
    }

    /// `2 <XY> <sub> <mH> <mI> <mW> <hH> <hI> <X><score> <path>`，下一条记录是原路径。
    private static func parseRenamed(_ record: Bytes, originalPath: String) throws -> GitStatusEntry {
        let fields = try split(record, fieldCount: 10)
        let (x, y) = try statusCodes(fields[1], record: record)
        let scoreField = fields[8]
        guard let letter = scoreField.first, let score = Int(string(scoreField.dropFirst())) else {
            throw malformed("malformed rename score", record: record)
        }
        let kind: GitStatusEntry.Kind
        switch letter {
        case UInt8(ascii: "R"): kind = .renamed(similarity: score)
        case UInt8(ascii: "C"): kind = .copied(similarity: score)
        default: throw malformed("unknown rename kind", record: record)
        }
        return GitStatusEntry(
            kind: kind,
            path: string(fields[9]),
            originalPath: originalPath,
            index: x,
            worktree: y,
            submodule: try submoduleState(fields[2], record: record)
        )
    }

    /// `u <XY> <sub> <m1> <m2> <m3> <mW> <h1> <h2> <h3> <path>`
    private static func parseUnmerged(_ record: Bytes) throws -> GitStatusEntry {
        let fields = try split(record, fieldCount: 11)
        let (x, y) = try statusCodes(fields[1], record: record)
        guard let conflict = GitConflictKind(index: x, worktree: y) else {
            throw malformed("unknown conflict type", record: record)
        }
        return GitStatusEntry(
            kind: .unmerged(conflict),
            path: string(fields[10]),
            index: x,
            worktree: y,
            submodule: try submoduleState(fields[2], record: record)
        )
    }

    // MARK: 字段

    /// 按空格切成恰好 `fieldCount` 段；最后一段是路径，可以含空格。
    private static func split(_ record: Bytes, fieldCount: Int) throws -> [Bytes] {
        let fields = record.split(separator: UInt8(ascii: " "), maxSplits: fieldCount - 1, omittingEmptySubsequences: false)
        guard fields.count == fieldCount, !fields[fieldCount - 1].isEmpty else {
            throw malformed("expected \(fieldCount) fields", record: record)
        }
        return fields
    }

    private static func pathAfterMarker(_ record: Bytes) throws -> String {
        let path = record.dropFirst(2)
        guard record.dropFirst().first == UInt8(ascii: " "), !path.isEmpty else {
            throw malformed("missing path", record: record)
        }
        return string(path)
    }

    private static func statusCodes(_ field: Bytes, record: Bytes) throws -> (GitStatusCode, GitStatusCode) {
        guard field.count == 2,
              let x = GitStatusCode(rawValue: Character(UnicodeScalar(field[field.startIndex]))),
              let y = GitStatusCode(rawValue: Character(UnicodeScalar(field[field.startIndex + 1])))
        else {
            throw malformed("malformed XY", record: record)
        }
        return (x, y)
    }

    /// `N...` 表示非子模块；`S<c><m><u>`，每位是对应字母或 `.`。
    private static func submoduleState(_ field: Bytes, record: Bytes) throws -> GitSubmoduleState? {
        guard field.count == 4 else { throw malformed("malformed submodule field", record: record) }
        let start = field.startIndex
        switch field[start] {
        case UInt8(ascii: "N"):
            return nil
        case UInt8(ascii: "S"):
            return GitSubmoduleState(
                commitChanged: field[start + 1] == UInt8(ascii: "C"),
                hasTrackedChanges: field[start + 2] == UInt8(ascii: "M"),
                hasUntrackedChanges: field[start + 3] == UInt8(ascii: "U")
            )
        default:
            throw malformed("malformed submodule field", record: record)
        }
    }

    private static func string(_ bytes: Bytes) -> String { String(decoding: bytes, as: UTF8.self) }

    private static func malformed(_ message: String, record: Bytes) -> GitParseError {
        GitParseError(parser: "status", message: message, record: string(record))
    }
}
