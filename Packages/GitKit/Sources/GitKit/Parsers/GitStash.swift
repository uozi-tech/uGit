import Foundation

// MARK: - 模型

/// 一条 stash（`git stash list`）。
public struct GitStashEntry: Sendable, Equatable, Identifiable {
    /// 在 stash 栈里的位置（`stash@{index}`）。**会随其他 stash 的增删变化**，
    /// 写操作前要用 `sha` 重新定位（见 `GitClient.stashIndex(of:in:)`）。
    public var index: Int
    /// stash 提交的 sha，稳定标识。
    public var sha: String
    /// 完整说明，如 `WIP on main: 1a2b3c4 subject`、`On main: 自定义说明`。
    public var message: String
    /// 从说明里解析出的分支名；分离头指针时 git 写 `(no branch)`，记为 `nil`。
    public var branch: String?
    public var date: Date?

    public init(index: Int, sha: String, message: String, branch: String? = nil, date: Date? = nil) {
        self.index = index
        self.sha = sha
        self.message = message
        self.branch = branch
        self.date = date
    }

    public var id: String { sha }
    /// `stash@{n}`。
    public var selector: String { "stash@{\(index)}" }

    /// 去掉 `WIP on <分支>:` / `On <分支>:` 前缀后的说明。
    public var displayMessage: String {
        for prefix in ["WIP on ", "On "] where message.hasPrefix(prefix) {
            if let colon = message.range(of: ": ") {
                return String(message[colon.upperBound...])
            }
        }
        return message
    }
}

// MARK: - 参数与解析器

/// `git stash list` 的参数与解析器。
///
/// - 记录格式同 `GitLogParser`：每条 `\x1e` 开头，字段 `\x00` 分隔；
/// - 不用 `%gd`（`stash@{n}`）：`log.date` 等配置会把它变成 `stash@{<日期>}`，位置按输出顺序计；
/// - `--no-show-signature`：覆盖 `log.showSignature`，否则签名校验信息会混进输出；
/// - `--no-color`：覆盖 `color.ui=always`。
public enum GitStashParser {
    private static let fields = ["%H", "%ct", "%gs"]
    public static let arguments: [String] = [
        "stash", "list",
        "--format=tformat:%x1e" + fields.joined(separator: "%x00"),
        "--no-show-signature",
        "--no-color",
    ]

    public static func parse(_ data: Data) throws -> [GitStashEntry] {
        var entries: [GitStashEntry] = []
        for chunk in data.split(separator: 0x1E, omittingEmptySubsequences: true) {
            let record = String(decoding: chunk, as: UTF8.self)
            if record.allSatisfy(\.isNewline) { continue }
            let values = chunk.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard values.count == fields.count else {
                throw GitParseError(parser: "stash list", message: "expected \(fields.count) fields", record: record)
            }
            var message = values[2]
            while message.last?.isNewline == true { message.removeLast() }
            entries.append(GitStashEntry(
                index: entries.count,
                sha: values[0],
                message: message,
                branch: branch(inMessage: message),
                date: TimeInterval(values[1]).map(Date.init(timeIntervalSince1970:))
            ))
        }
        return entries
    }

    /// `WIP on feature/x: …` / `On main: …` → 分支名。
    static func branch(inMessage message: String) -> String? {
        for prefix in ["WIP on ", "On "] where message.hasPrefix(prefix) {
            let rest = message.dropFirst(prefix.count)
            guard let colon = rest.range(of: ": ") ?? rest.range(of: ":") else { return nil }
            let name = String(rest[..<colon.lowerBound])
            return name == "(no branch)" ? nil : name
        }
        return nil
    }
}
