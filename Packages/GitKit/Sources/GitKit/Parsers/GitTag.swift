import Foundation

/// 一个 tag（`git for-each-ref refs/tags`）。
public struct GitTag: Sendable, Equatable, Identifiable {
    public var name: String
    /// tag 最终指向的对象（附注 tag 已剥到目标提交）。
    public var targetSHA: String
    /// 附注 tag（有自己的 tag 对象、说明、打标人）。
    public var isAnnotated: Bool
    /// 附注 tag 的打标时间；轻量 tag 为目标提交的提交时间。
    public var date: Date?
    /// 附注 tag 的说明首行；轻量 tag 为目标提交的标题。
    public var subject: String

    public init(name: String, targetSHA: String, isAnnotated: Bool, date: Date?, subject: String) {
        self.name = name
        self.targetSHA = targetSHA
        self.isAnnotated = isAnnotated
        self.date = date
        self.subject = subject
    }

    public var id: String { name }
}

/// `git for-each-ref refs/tags` 的参数与解析器。
///
/// - 记录格式同 `GitBranchParser`（`\x1e` 开头、`\x00` 分隔，每条后补换行）；
/// - `%(*objectname)`：附注 tag 剥一层后的目标；轻量 tag 为空，此时 `%(objectname)` 就是目标；
/// - `%(creatordate:iso-strict)`：附注 tag 为打标时间，轻量 tag 为提交时间；
/// - `--sort=-creatordate`：最新的在前（显式给出，覆盖 `tag.sort` 等配置的影响）。
public enum GitTagParser {
    private static let fields = [
        "%(refname)",
        "%(objectname)",
        "%(*objectname)",
        "%(objecttype)",
        "%(creatordate:iso-strict)",
        "%(contents:subject)",
    ]

    public static let arguments: [String] = [
        "for-each-ref",
        "--sort=-creatordate",
        "--format=%1e" + fields.joined(separator: "%00"),
        "refs/tags",
    ]

    public static func parse(_ data: Data) throws -> [GitTag] {
        var tags: [GitTag] = []
        for chunk in data.split(separator: 0x1E, omittingEmptySubsequences: true) {
            let record = String(decoding: chunk, as: UTF8.self)
            if record.allSatisfy(\.isNewline) { continue }
            let values = chunk.split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
            guard values.count == fields.count else {
                throw GitParseError(parser: "for-each-ref tags", message: "expected \(fields.count) fields", record: record)
            }
            var subject = values[5]
            while subject.last?.isNewline == true { subject.removeLast() }
            let refName = values[0]
            let name = refName.hasPrefix("refs/tags/") ? String(refName.dropFirst("refs/tags/".count)) : refName
            tags.append(GitTag(
                name: name,
                targetSHA: values[2].isEmpty ? values[1] : values[2],
                isAnnotated: values[3] == "tag",
                date: GitLogParser.parseStrictISO8601(values[4])?.0,
                subject: subject
            ))
        }
        return tags
    }
}
