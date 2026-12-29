import Foundation

// MARK: - 模型

/// 合并 / 压缩合并 / 变基前的预览（照 GitHub Desktop 的 choose-branch 对话框）：两边各自独有的提交数，
/// 以及（合并时）能不能干净地合进来。
public struct GitBranchPreview: Sendable, Equatable {
    /// 只在当前分支（ours）上的提交数。
    public var ahead: Int
    /// 只在目标分支（theirs）上、合并 / 变基会带进来的提交数。
    public var behind: Int
    /// 合并能否干净完成；没有检查（变基、已是最新、可以快进）时为 `nil`。
    public var mergeability: GitMergeability?

    public init(ahead: Int, behind: Int, mergeability: GitMergeability? = nil) {
        self.ahead = ahead
        self.behind = behind
        self.mergeability = mergeability
    }
}

/// `git merge-tree --write-tree` 的预判结果。
public enum GitMergeability: Sendable, Equatable {
    /// 可以干净合并。
    case clean
    /// 会冲突的文件（去重，按 git 输出顺序）。
    case conflicts([String])
    /// 两个分支没有共同历史，`git merge` 会拒绝（不加 `--allow-unrelated-histories`）。
    case unrelatedHistories
    /// 判断不了：git 早于 2.38（没有 `--write-tree`）或命令因其他原因失败。调用方只显示提交数。
    case unknown
}

// MARK: - 参数与解析器

/// `git rev-list --left-right --count <ours>...<theirs>`：一条命令拿到两边各自独有的提交数，
/// 输出「左（ours 独有）\t右（theirs 独有）」。`--count` 不受 `log.*` 配置影响。
public enum GitAheadBehindParser {
    public static func arguments(ours: String, theirs: String) -> [String] {
        ["rev-list", "--left-right", "--count", "\(ours)...\(theirs)", "--"]
    }

    public static func parse(_ output: String) throws -> GitBranchStatus.AheadBehind {
        let fields = output.split(whereSeparator: { $0 == "\t" || $0 == " " || $0.isNewline }).compactMap { Int($0) }
        guard fields.count == 2 else {
            throw GitParseError(parser: "rev-list --left-right --count", message: "expected two counts", record: output)
        }
        return GitBranchStatus.AheadBehind(ahead: fields[0], behind: fields[1])
    }
}

/// 合并预判：`git merge-tree --write-tree --name-only --no-messages -z <ours> <theirs>`（git ≥ 2.38，同 Desktop
/// `determineMergeability`）。只在对象库里写一棵临时树，不动工作区、index 和引用。
///
/// - `--name-only`：冲突段只列文件名（同一文件多个 stage 只列一次），不列 mode / oid / stage；
/// - `--no-messages`：不输出说明段，输出只剩「树 id NUL [冲突文件 NUL]*」；
/// - `-z`：文件名原样输出，不受 `core.quotePath` 影响。
///
/// 退出码 0 = 干净，1 = 有冲突；没有共同祖先时 git 以 128 退出、stderr 含 `refusing to merge unrelated histories`。
public enum GitMergeTreeParser {
    public static func arguments(ours: String, theirs: String) -> [String] {
        ["merge-tree", "--write-tree", "--name-only", "--no-messages", "-z", ours, theirs]
    }

    public static func parse(_ stdout: Data, exitCode: Int32) -> GitMergeability {
        let records = stdout.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        guard !records.isEmpty else { return .unknown }
        var seen = Set<String>()
        let files = records.dropFirst().filter { seen.insert($0).inserted }
        if exitCode == 0 { return .clean }
        return files.isEmpty ? .unknown : .conflicts(Array(files))
    }

    static func isUnrelatedHistories(_ stderr: String) -> Bool {
        stderr.lowercased().contains("unrelated histories")
    }
}

/// 某个引用的 reflog 里出现过的提交（新的在前）：`git log -g --format=%H <ref> --`。
/// `--format=%H` 每行一个完整 sha，与 `log.abbrevCommit` / `format.pretty` 无关。
public enum GitReflogCommitsParser {
    public static func arguments(ref: String) -> [String] {
        ["log", "-g", "--format=%H", ref, "--"]
    }

    public static func parse(_ output: String) -> [String] {
        output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }
}
