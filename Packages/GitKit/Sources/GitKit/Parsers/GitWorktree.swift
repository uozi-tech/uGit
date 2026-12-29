import Foundation

// MARK: - 模型

/// `git worktree list` 里的一个工作树。
public struct GitWorktree: Sendable, Equatable, Identifiable {
    /// 工作树目录（git 给的绝对路径，原样保留）。
    public var path: String
    /// 检出的提交；裸仓库的主工作树没有。
    public var head: String?
    /// 检出的分支（完整引用名 `refs/heads/x`）；分离头指针、裸仓库时为 `nil`。
    public var branchRef: String?
    /// 列表的第一项是主工作树（`git worktree list` 的约定）。
    public var isMain: Bool
    public var isBare: Bool
    public var isDetached: Bool
    /// `locked`：被 `git worktree lock` 锁住（`prune` 不会清它，删除要 `--force` 两次）。
    /// 有原因时是原因文本，没写原因时是空串，没锁时为 `nil`。
    public var lockReason: String?
    /// `prunable`：目录已经不在了（或 gitdir 指向失效），`git worktree prune` 会清掉它的记录。
    /// 同 `lockReason`：有原因是原因文本，没原因是空串，否则 `nil`。
    public var prunableReason: String?

    public init(
        path: String,
        head: String? = nil,
        branchRef: String? = nil,
        isMain: Bool = false,
        isBare: Bool = false,
        isDetached: Bool = false,
        lockReason: String? = nil,
        prunableReason: String? = nil
    ) {
        self.path = path
        self.head = head
        self.branchRef = branchRef
        self.isMain = isMain
        self.isBare = isBare
        self.isDetached = isDetached
        self.lockReason = lockReason
        self.prunableReason = prunableReason
    }

    public var id: String { path }
    public var isLocked: Bool { lockReason != nil }
    public var isPrunable: Bool { prunableReason != nil }
    public var isLinked: Bool { !isMain }

    /// 分支短名（`refs/heads/feature/x` → `feature/x`）。
    public var branchName: String? {
        guard let branchRef else { return nil }
        return branchRef.hasPrefix("refs/heads/") ? String(branchRef.dropFirst("refs/heads/".count)) : branchRef
    }

    public var url: URL { URL(fileURLWithPath: path, isDirectory: true) }
}

// MARK: - 参数与解析器

/// `git worktree list --porcelain -z` 的解析器。
///
/// 配套参数（`arguments`）：
/// - `--porcelain`：稳定的机器格式，每个工作树一段属性行，段与段之间空一行。
/// - `-z`（git 2.36+）：属性行以 NUL 结尾、段之间多一个 NUL。不加时路径里的换行会被 git 转义成 C 风格引号串，
///   `-z` 下路径原样输出，不用反转义。
///
/// 属性行：`worktree <路径>`、`HEAD <sha>`、`branch <引用>`、`detached`、`bare`、`locked [原因]`、`prunable [原因]`。
/// 不认识的属性行（git 以后新增的）忽略。没有可选配置能改变这份输出。
public enum GitWorktreeParser {
    public static let arguments = ["worktree", "list", "--porcelain", "-z"]

    public static func parse(_ data: Data) -> [GitWorktree] {
        var worktrees: [GitWorktree] = []
        var current: GitWorktree?

        func flush() {
            if let worktree = current { worktrees.append(worktree) }
            current = nil
        }

        for field in data.split(separator: 0, omittingEmptySubsequences: false) {
            // 段尾是一个空字段（两个连续 NUL）。
            guard !field.isEmpty else {
                flush()
                continue
            }
            let line = String(decoding: field, as: UTF8.self)
            let (key, value) = Self.split(line)
            if key == "worktree" {
                flush()
                current = GitWorktree(path: value ?? "", isMain: worktrees.isEmpty)
                continue
            }
            guard current != nil else { continue }
            switch key {
            case "HEAD": current?.head = value
            case "branch": current?.branchRef = value
            case "detached": current?.isDetached = true
            case "bare": current?.isBare = true
            case "locked": current?.lockReason = value ?? ""
            case "prunable": current?.prunableReason = value ?? ""
            default: break
            }
        }
        flush()
        return worktrees
    }

    private static func split(_ line: String) -> (String, String?) {
        guard let space = line.firstIndex(of: " ") else { return (line, nil) }
        return (String(line[..<space]), String(line[line.index(after: space)...]))
    }

    /// 新建工作树的默认目录：主工作树的父目录下 `<仓库名>-<分支>`，分支名里的 `/` 换成 `-`。
    ///
    /// 照搬 Electron 版的约定。目录已存在时依次加 `-2`、`-3`……（`exists` 由调用方注入，测试可控）。
    public static func defaultPath(mainWorktree: URL, branch: String, exists: (String) -> Bool = { FileManager.default.fileExists(atPath: $0) }) -> String {
        let sanitized = branch
            .replacingOccurrences(of: "/", with: "-")
            .trimmingCharacters(in: CharacterSet(charactersIn: "-. "))
        let name = mainWorktree.lastPathComponent + (sanitized.isEmpty ? "" : "-\(sanitized)")
        let parent = mainWorktree.deletingLastPathComponent()
        var candidate = parent.appendingPathComponent(name).path
        var suffix = 2
        while exists(candidate) {
            candidate = parent.appendingPathComponent("\(name)-\(suffix)").path
            suffix += 1
        }
        return candidate
    }
}
