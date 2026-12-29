import Foundation

// MARK: - 提交摘要

/// ⌘K 搜索用的轻量提交：只有 sha、作者、提交时间和标题（不读正文、父提交、引用装饰）。
public struct GitCommitSummary: Sendable, Equatable, Identifiable {
    public var sha: String
    public var authorName: String
    public var date: Date
    public var subject: String

    public init(sha: String, authorName: String, date: Date, subject: String) {
        self.sha = sha
        self.authorName = authorName
        self.date = date
        self.subject = subject
    }

    public var id: String { sha }
    public var shortSHA: String { String(sha.prefix(7)) }
}

/// `git log` 的轻量格式与解析器（⌘K 的提交索引）。
///
/// - 记录以 `\x1e` 开头、字段用 `\x00` 分隔（同 `GitLogParser`），`tformat` 每条后补的换行解析时去掉；
/// - `%ct`：提交时间的 Unix 秒，比 ISO 8601 便宜（几万条时解析耗时明显）；
/// - 排序与历史页一致（都不加 `--topo-order` / `--date-order`，用 git 默认顺序），所以第 n 条就是
///   历史页加载到 n 条时的位置；
/// - `--no-show-signature` / `--no-color` / `--encoding=UTF-8`：理由同 `GitLogParser.arguments`。
public enum GitCommitSummaryParser {
    private static let fields = ["%H", "%an", "%ct", "%s"]

    public static let arguments: [String] = [
        "log",
        "--format=tformat:%x1e" + fields.joined(separator: "%x00"),
        "--no-show-signature",
        "--no-color",
        "--encoding=UTF-8",
    ]

    public static func parse(_ data: Data) throws -> [GitCommitSummary] {
        try data.withUnsafeBytes { buffer in
            var commits: [GitCommitSummary] = []
            for chunk in buffer.split(separator: 0x1E, omittingEmptySubsequences: true) {
                var values = chunk.split(separator: 0, omittingEmptySubsequences: false)
                if values.count == 1, values[0].allSatisfy({ $0 == 0x0A }) { continue }
                guard values.count == fields.count else {
                    throw GitParseError(parser: "log summary", message: "expected \(fields.count) fields",
                                        record: String(decoding: chunk, as: UTF8.self))
                }
                while values[3].last == 0x0A { values[3].removeLast() }
                let seconds = TimeInterval(String(decoding: values[2], as: UTF8.self)) ?? 0
                commits.append(GitCommitSummary(
                    sha: String(decoding: values[0], as: UTF8.self),
                    authorName: String(decoding: values[1], as: UTF8.self),
                    date: Date(timeIntervalSince1970: seconds),
                    subject: String(decoding: values[3], as: UTF8.self)
                ))
            }
            return commits
        }
    }
}

// MARK: - 跟踪的文件

/// `git ls-files` 的参数与解析器（⌘K 的文件索引）。
///
/// - `-z`：NUL 分隔、路径原样输出（不受 `core.quotePath` 影响，中文 / 空格路径不加引号转义）；
/// - 只列暂存区里的文件（默认 `--cached`），未跟踪文件由 status 补；
/// - 冲突时同一路径会出现多次（每个 stage 一次）：输出按暂存区顺序（路径、再 stage），同一路径的几条相邻，
///   和上一条比较即可去重，不用为几万条路径建集合。
public enum GitLsFilesParser {
    public static let arguments: [String] = ["ls-files", "-z"]

    public static func parse(_ data: Data) -> [String] {
        data.withUnsafeBytes { buffer in
            var paths: [String] = []
            var previous: Slice<UnsafeRawBufferPointer>?
            for chunk in buffer.split(separator: 0, omittingEmptySubsequences: true) {
                if let previous, previous.elementsEqual(chunk) { continue }
                paths.append(String(decoding: chunk, as: UTF8.self))
                previous = chunk
            }
            return paths
        }
    }
}
