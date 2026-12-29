import Foundation

// MARK: - 模型

/// 提交里改动的一个文件（`--name-status` 的一条）。
public struct GitChangedFile: Sendable, Equatable, Identifiable {
    public enum Status: Sendable, Equatable {
        case added
        case deleted
        case modified
        /// 类型变化（普通文件 ↔ 符号链接 / 子模块）。
        case typeChanged
        case renamed(similarity: Int?)
        case copied(similarity: Int?)
        /// `U`（未合并）/ `X`（未知）等少见状态，保留原字母。
        case other(Character)
    }

    public var status: Status
    /// 新路径（删除时为被删的路径）。
    public var path: String
    /// 重命名 / 复制前的路径。
    public var oldPath: String?

    public init(status: Status, path: String, oldPath: String? = nil) {
        self.status = status
        self.path = path
        self.oldPath = oldPath
    }

    public var id: String { path }
}

// MARK: - 参数与解析器

/// `git diff-tree --name-status -z` 的参数与解析器：提交详情里的改动文件列表。
///
/// 参数说明（`arguments(for:)`）：
/// - `-r`：递归进子目录，列出文件而不是顶层目录。
/// - `--root`：根提交与空树比较（否则根提交没有输出）。
/// - `--no-commit-id`：不在开头输出提交 id 行。
/// - `--diff-merges=first-parent`：合并提交只与第一个父提交比较，与 `GitClient.diff(.commit)` 一致。
/// - `--find-renames`：覆盖 `diff.renames=false`。
/// - `-z`：路径原样输出（不转义），记录以 NUL 分隔；重命名 / 复制的两条路径各占一个 NUL 字段。
public enum GitNameStatusParser {
    public static func arguments(for revision: String) -> [String] {
        [
            "diff-tree",
            "-r",
            "--root",
            "--no-commit-id",
            "--name-status",
            "-z",
            "--find-renames",
            "--diff-merges=first-parent",
            revision,
            "--",
        ]
    }

    public static func parse(_ data: Data) throws -> [GitChangedFile] {
        let fields = data.split(separator: 0, omittingEmptySubsequences: true)
            .map { String(decoding: $0, as: UTF8.self) }
        var files: [GitChangedFile] = []
        var index = 0
        while index < fields.count {
            let code = fields[index].trimmingCharacters(in: .whitespacesAndNewlines)
            index += 1
            guard let letter = code.first else { continue }
            let score = Int(code.dropFirst())
            switch letter {
            case "R", "C":
                guard index + 1 < fields.count else {
                    throw GitParseError(parser: "name-status", message: "rename without both paths", record: code)
                }
                let old = fields[index]
                let new = fields[index + 1]
                index += 2
                files.append(GitChangedFile(
                    status: letter == "R" ? .renamed(similarity: score) : .copied(similarity: score),
                    path: new,
                    oldPath: old
                ))
            default:
                guard index < fields.count else {
                    throw GitParseError(parser: "name-status", message: "status without path", record: code)
                }
                let path = fields[index]
                index += 1
                let status: GitChangedFile.Status
                switch letter {
                case "A": status = .added
                case "D": status = .deleted
                case "M": status = .modified
                case "T": status = .typeChanged
                default: status = .other(letter)
                }
                files.append(GitChangedFile(status: status, path: path))
            }
        }
        return files
    }
}

// MARK: - 行数统计

/// 一个提交（或一段比较）的增删行数合计：`git diff-tree --numstat` 各行之和。二进制文件没有行数，单独计数。
public struct GitDiffStat: Sendable, Equatable {
    public var added: Int
    public var removed: Int
    /// 二进制文件数（numstat 记为 `-\t-`，不计入行数）。
    public var binaryFiles: Int

    public init(added: Int = 0, removed: Int = 0, binaryFiles: Int = 0) {
        self.added = added
        self.removed = removed
        self.binaryFiles = binaryFiles
    }
}

/// `git diff-tree --numstat` 的参数与解析器：提交详情顶部的「+增 −删」。
///
/// 参数说明（`arguments(for:)`）与 `GitNameStatusParser` 一致（`-r` / `--root` / `--no-commit-id` /
/// `--diff-merges=first-parent` / `--find-renames`），保证统计与改动文件列表口径相同。
/// 不用 `-z`：只取每行前两个数字字段，路径不需要原样；不带 `-z` 时含特殊字符的路径被引号转义，
/// 每条记录恰好一行，按制表符切开即可。
public enum GitNumstatParser {
    public static func arguments(for revision: String) -> [String] {
        [
            "diff-tree",
            "-r",
            "--root",
            "--no-commit-id",
            "--numstat",
            "--find-renames",
            "--diff-merges=first-parent",
            revision,
            "--",
        ]
    }

    /// 两个修订之间的统计（`git diff --numstat`）：口径同 `GitClient.changedFiles(in:base:head:threeDot:)`
    /// （`--find-renames`；`--no-ext-diff` / `--no-color` 免得用户的 diff 外部程序与颜色配置改了输出）。
    /// `threeDot` 为 `<base>...<head>`（从合并基础到 `head`，PR 的「改动文件」就是这个口径）。
    public static func arguments(base: String, head: String, threeDot: Bool) -> [String] {
        ["diff", "--numstat", "--find-renames", "--no-color", "--no-ext-diff"]
            + (threeDot ? ["\(base)...\(head)"] : [base, head]) + ["--"]
    }

    public static func parse(_ text: String) -> GitDiffStat {
        var stat = GitDiffStat()
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let fields = line.split(separator: "\t", maxSplits: 2, omittingEmptySubsequences: false)
            guard fields.count == 3 else { continue }
            if fields[0] == "-", fields[1] == "-" {
                stat.binaryFiles += 1
            } else if let added = Int(fields[0]), let removed = Int(fields[1]) {
                stat.added += added
                stat.removed += removed
            }
        }
        return stat
    }
}
