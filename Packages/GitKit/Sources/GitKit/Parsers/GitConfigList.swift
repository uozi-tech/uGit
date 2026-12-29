import Foundation

/// 配置文件里的一项（`section.subsection.key = value`）。
public struct GitConfigEntry: Sendable, Equatable, Hashable {
    /// git 规范化后的键：节名和键名小写，子节名保留大小写（`remote.Origin.url`）。
    public var key: String
    /// 值；只写了键名的布尔简写（`[core] bare`）为 `nil`，git 把它当作 `true`。
    public var value: String?

    public init(key: String, value: String?) {
        self.key = key
        self.value = value
    }

    /// `remote.origin.url` → `remote`。
    public var section: String {
        key.split(separator: ".", maxSplits: 1).first.map(String.init) ?? key
    }

    /// `remote.feature/x.url` → `feature/x`；没有子节时为 `nil`。
    public var subsection: String? {
        guard let first = key.firstIndex(of: "."), let last = key.lastIndex(of: "."), first < last else { return nil }
        return String(key[key.index(after: first)..<last])
    }

    /// `remote.origin.url` → `url`。
    public var name: String {
        key.lastIndex(of: ".").map { String(key[key.index(after: $0)...]) } ?? key
    }
}

/// `git config --file <文件> --list -z` 的参数与解析器。
///
/// - `--file`：只读这一个文件（本地 git config 编辑器的校验和表单都基于编辑中的那份文本）。`--file` 下
///   `include.path` 默认不展开（git 的约定），不会把别的文件的配置混进来。
/// - `--list`：列出全部项，git 解析失败（语法错误）时以 128 退出并报出行号，校验就靠它。
/// - `-z`：每项 `键\n值\0`，值里可以有换行；布尔简写没有值，只有 `键\0`。
///
/// 用户配置不影响这份输出（`--file` 不读全局 / 系统配置）。
public enum GitConfigListParser {
    public static func arguments(file: URL) -> [String] {
        ["config", "--file", file.path, "--list", "-z"]
    }

    public static func parse(_ data: Data) -> [GitConfigEntry] {
        data.split(separator: 0, omittingEmptySubsequences: true).map { record in
            if let newline = record.firstIndex(of: 0x0A) {
                return GitConfigEntry(
                    key: String(decoding: record[record.startIndex..<newline], as: UTF8.self),
                    value: String(decoding: record[record.index(after: newline)...], as: UTF8.self)
                )
            }
            return GitConfigEntry(key: String(decoding: record, as: UTF8.self), value: nil)
        }
    }
}

/// 对一份配置文本做的修改（表单视图用）。由 git 自己改写文本，转义、引号、节的位置都按 git 的规矩来。
public enum GitConfigEdit: Sendable, Equatable {
    /// 设成单个值（已有多个同名项时全部替换成这一个，`--replace-all`）。
    case set(key: String, value: String)
    /// 删除这个键的全部值（键不存在不算错）。
    case unset(key: String)
    /// 删除整节（如 `remote.origin`；节不存在不算错）。
    case removeSection(String)
    /// 重命名节（如 `remote.origin` → `remote.upstream`）。
    case renameSection(from: String, to: String)

    var arguments: [String] {
        switch self {
        case .set(let key, let value): ["--replace-all", key, value]
        case .unset(let key): ["--unset-all", key]
        case .removeSection(let name): ["--remove-section", name]
        case .renameSection(let from, let to): ["--rename-section", from, to]
        }
    }

    /// 视为成功的退出码：`--unset-all` 键不存在时退出 5；`--remove-section` 节不存在时退出 128（只能靠 stderr 区分）。
    var acceptedExitCodes: Set<Int32> {
        switch self {
        case .unset: [0, 5]
        default: [0]
        }
    }
}

/// 保存本地配置失败的原因（文案在 App 层）。
public enum GitConfigSaveError: Error, Sendable, Equatable {
    /// `git config --list` 校验没通过；`message` 是 git 的原始报错，临时文件路径已换成目标文件名。
    case invalid(message: String)
    /// 打开编辑器之后，磁盘上的文件被别的程序改过了（为了不覆盖别人的改动，这次没有写入）。
    case modifiedExternally
}
