import Foundation

// MARK: - 模型

/// 作者或提交者。
public struct GitSignature: Sendable, Equatable {
    public var name: String
    public var email: String
    public var date: Date
    /// 提交时记录的时区（来自 ISO 8601 偏移），用于按原时区显示。
    public var timeZone: TimeZone

    public init(name: String, email: String, date: Date, timeZone: TimeZone) {
        self.name = name
        self.email = email
        self.date = date
        self.timeZone = timeZone
    }
}

/// 提交上的一条引用装饰（`%D`）。
public enum GitRef: Sendable, Equatable, Hashable {
    /// 分离状态的 `HEAD`。HEAD 指向分支时不单独出现，而是该分支的 `isHead == true`。
    case detachedHead
    case localBranch(name: String, isHead: Bool)
    case remoteBranch(remote: String, branch: String)
    case tag(String)
    /// 其他引用（`refs/stash`、`grafted`、notes 等），保留原文。
    case other(String)

    /// 展示用的短名。
    public var displayName: String {
        switch self {
        case .detachedHead: "HEAD"
        case .localBranch(let name, _): name
        case .remoteBranch(let remote, let branch): "\(remote)/\(branch)"
        case .tag(let name): name
        case .other(let name): name
        }
    }
}

/// 一条提交。
public struct GitCommit: Sendable, Equatable, Identifiable {
    public var sha: String
    public var parents: [String]
    public var author: GitSignature
    public var committer: GitSignature
    public var refs: [GitRef]
    public var subject: String
    /// 正文（不含标题行），已去掉首尾空行。
    public var body: String

    public init(
        sha: String,
        parents: [String],
        author: GitSignature,
        committer: GitSignature,
        refs: [GitRef],
        subject: String,
        body: String
    ) {
        self.sha = sha
        self.parents = parents
        self.author = author
        self.committer = committer
        self.refs = refs
        self.subject = subject
        self.body = body
    }

    public var id: String { sha }
    public var isMerge: Bool { parents.count > 1 }
    public var isRoot: Bool { parents.isEmpty }
    public var shortSHA: String { String(sha.prefix(7)) }

    /// 正文末尾 `Co-authored-by` trailer 里的共同作者，去掉与作者同邮箱的（邮箱不分大小写）。
    public var coAuthors: [GitCoAuthor] {
        // trailer 只可能在最后一段：先切出来再找，界面每次重画都会读到这里，不能随说明长度涨。
        let tail = GitCommitMessage.lastParagraph(of: body)
        guard tail.range(of: GitCommitMessage.coAuthorTrailer, options: .caseInsensitive) != nil else { return [] }
        let authorEmail = author.email.lowercased()
        return GitCommitMessage.coAuthors(in: subject + "\n\n" + tail).filter { $0.email.lowercased() != authorEmail }
    }
}

// MARK: - 格式与解析器

/// `git log` 的自定义格式与解析器。格式串和解析器放在一起，字段顺序只在 `fields` 一处定义。
///
/// 记录结构：每条提交以 `\x1e`（RS）开头，字段之间用 `\x00`（NUL）分隔。
/// 提交信息里不会出现 NUL（git 不允许），RS 理论上可能出现但实际几乎没有，接受这个风险。
///
/// 配套参数（`arguments`）：
/// - `--format=tformat:…`：每条记录后 git 会补一个换行，解析时去掉。
/// - `--decorate=full`：`%D` 输出完整引用名（`refs/heads/x`、`refs/remotes/origin/x`），
///   本地分支 `origin/x` 和远端分支 `origin/x` 才分得清。短名形式仍兼容（见 `parseRefs`）。
/// - `--no-show-signature`：覆盖用户的 `log.showSignature`，否则 gpg 输出会混进格式里。
/// - `--no-color`：覆盖 `color.ui=always`。
/// - `--encoding=UTF-8`：提交信息统一转成 UTF-8（覆盖 `i18n.logOutputEncoding`）。
public enum GitLogParser {
    private static let fields = [
        "%H",   // sha
        "%P",   // 父提交，空格分隔
        "%an", "%ae", "%aI",
        "%cn", "%ce", "%cI",
        "%D",   // 引用装饰
        "%s",   // 标题
        "%b",   // 正文
    ]

    public static let formatArgument = "--format=tformat:%x1e" + fields.joined(separator: "%x00")

    /// 不含范围 / 路径 / 分页的基础参数。
    public static let arguments: [String] = [
        "log",
        formatArgument,
        "--decorate=full",
        "--no-show-signature",
        "--no-color",
        "--encoding=UTF-8",
    ]

    /// Git Graph 页的批量大小（原版每批 100 条，滚到底再取下一批）。
    public static let graphBatchSize = 100

    /// Git Graph 的参数（不含分页）：在 `arguments` 之上
    ///
    /// - `--topo-order`：子提交一定排在父提交之前，且同一条分支上的提交连续出现——图谱的布局
    ///   （`GitGraphKit.GraphLayout`）依赖这个顺序；默认的按时间排序会让分支线来回交错。
    /// - 全部引用（`revision == nil`）：`--all`，但先用 `--exclude` 去掉两类引用（`--exclude` 只作用于它后面的
    ///   `--all`，所以顺序不能换）：
    ///   - `refs/stash`：stash 提交有两三个父提交（HEAD、暂存区快照、未跟踪文件快照），会把「index on main」
    ///     这类内部提交画进图里；储藏另有「储藏」页。原版没去掉，这里有意不同。
    ///   - `refs/prefetch/*`：`git maintenance` 的后台预取引用，和远端分支指向相同的提交，`--all` 会把它们也
    ///     当起点，原版没考虑到；`log.excludeDecoration` 默认只是不显示它们的名字。
    /// - 指定修订（`revisions` 非空）：只看这些修订（引用名或 sha）及其全部祖先。按分支过滤时是一个引用；
    ///   工作树页的图谱是「工作树 HEAD + 基准分支」或「全部工作树的 HEAD + 基准分支」。比原版「在已加载的行里
    ///   找祖先」准确：分支 tip 不在前几批里也能看到。
    public static func graphArguments(revisions: [String]) -> [String] {
        var arguments = Self.arguments + ["--topo-order"]
        if revisions.isEmpty {
            arguments += ["--exclude=refs/stash", "--exclude=refs/prefetch/*", "--all"]
        } else {
            arguments += revisions
        }
        return arguments
    }

    /// - Parameter remoteNames: 已知的 remote 名。完整引用名能区分本地 / 远端，但 `refs/remotes/` 之后
    ///   哪段是 remote、哪段是分支要靠它（remote 名可以含 `/`）；短名形式下还要靠它判断是不是远端分支。
    public static func parse(_ data: Data, remoteNames: Set<String> = []) throws -> [GitCommit] {
        // 全程按字节切，只有要留下的字段才转成 String：图谱重读一次取回几万条，这里是主要开销。
        try data.withUnsafeBytes { buffer in
            var commits: [GitCommit] = []
            var dates = DateParser()
            for chunk in buffer.split(separator: 0x1E, omittingEmptySubsequences: true) {
                let values = chunk.split(separator: 0, omittingEmptySubsequences: false)
                // 两条记录之间只剩 tformat 补的换行时跳过。
                if values.count == 1, values[0].allSatisfy({ $0 == 0x0A || $0 == 0x0D }) { continue }
                guard values.count == fields.count else {
                    throw malformed("expected \(fields.count) fields, got \(values.count)", record: chunk)
                }
                func signature(_ first: Int) throws -> GitSignature {
                    guard let (date, zone) = dates.parse(values[first + 2]) else {
                        throw malformed("malformed date \(string(values[first + 2]).debugDescription)", record: chunk)
                    }
                    return GitSignature(name: string(values[first]), email: string(values[first + 1]), date: date, timeZone: zone)
                }
                commits.append(GitCommit(
                    sha: string(values[0]),
                    parents: values[1].split(separator: UInt8(ascii: " ")).map(string),
                    author: try signature(2),
                    committer: try signature(5),
                    refs: values[8].isEmpty ? [] : parseRefs(string(values[8]), remoteNames: remoteNames),
                    subject: string(values[9]),
                    body: trimmed(values[10])
                ))
            }
            return commits
        }
    }

    private static func string(_ bytes: Slice<UnsafeRawBufferPointer>) -> String {
        String(decoding: bytes, as: UTF8.self)
    }

    private static func malformed(_ message: String, record: Slice<UnsafeRawBufferPointer>) -> GitParseError {
        GitParseError(parser: "log", message: message, record: string(record))
    }

    /// 去掉首尾空白与换行。两端先按 ASCII 空白裁；裁完还以非 ASCII 字节开头 / 结尾的（可能是全角空格之类）才交给
    /// Foundation 细看。
    private static func trimmed(_ bytes: Slice<UnsafeRawBufferPointer>) -> String {
        func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || (0x09...0x0D).contains(byte) }
        var bytes = bytes.drop(while: isSpace)
        while let last = bytes.last, isSpace(last) { bytes.removeLast() }
        guard let first = bytes.first, let last = bytes.last else { return "" }
        let text = string(bytes)
        return first < 0x80 && last < 0x80 ? text : text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// 解析 `%D`：`HEAD -> refs/heads/main, tag: refs/tags/v1, refs/remotes/origin/main`。
    public static func parseRefs(_ decoration: String, remoteNames: Set<String> = []) -> [GitRef] {
        decoration
            .components(separatedBy: ", ")
            .filter { !$0.isEmpty }
            .map { classify($0, remoteNames: remoteNames) }
    }

    private static func classify(_ token: String, remoteNames: Set<String>) -> GitRef {
        if token == "HEAD" {
            return .detachedHead
        }
        if token.hasPrefix("HEAD -> ") {
            let target = String(token.dropFirst("HEAD -> ".count))
            return .localBranch(name: stripPrefix("refs/heads/", from: target), isHead: true)
        }
        if token.hasPrefix("tag: ") {
            return .tag(stripPrefix("refs/tags/", from: String(token.dropFirst("tag: ".count))))
        }
        if token.hasPrefix("refs/heads/") {
            return .localBranch(name: String(token.dropFirst("refs/heads/".count)), isHead: false)
        }
        if token.hasPrefix("refs/remotes/") {
            return splitRemote(String(token.dropFirst("refs/remotes/".count)), remoteNames: remoteNames)
                ?? .other(token)
        }
        if token.hasPrefix("refs/tags/") {
            return .tag(String(token.dropFirst("refs/tags/".count)))
        }
        if token.hasPrefix("refs/") || token == "grafted" {
            return .other(token)
        }
        // 短名（未加 --decorate=full）：有已知 remote 时按 remote 前缀判断，否则退化为「含 / 即远端」。
        if remoteNames.isEmpty {
            return token.contains("/") ? (splitRemote(token, remoteNames: []) ?? .other(token)) : .localBranch(name: token, isHead: false)
        }
        return splitRemote(token, remoteNames: remoteNames, requireKnownRemote: true)
            ?? .localBranch(name: token, isHead: false)
    }

    /// `origin/feature/x` → remote `origin`、分支 `feature/x`。优先匹配最长的已知 remote 名。
    private static func splitRemote(_ name: String, remoteNames: Set<String>, requireKnownRemote: Bool = false) -> GitRef? {
        let known = remoteNames
            .filter { name.hasPrefix($0 + "/") && name.count > $0.count + 1 }
            .max { $0.count < $1.count }
        if let known {
            return .remoteBranch(remote: known, branch: String(name.dropFirst(known.count + 1)))
        }
        guard !requireKnownRemote, let slash = name.firstIndex(of: "/"), slash != name.startIndex else { return nil }
        let branch = name[name.index(after: slash)...]
        guard !branch.isEmpty else { return nil }
        return .remoteBranch(remote: String(name[..<slash]), branch: String(branch))
    }

    private static func stripPrefix(_ prefix: String, from value: String) -> String {
        value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
    }

    /// 解析 `%aI` / `%cI`（严格 ISO 8601：`2026-01-02T03:04:05+08:00`，git 总是带偏移、不用 `Z`，
    /// 这里也接受 `Z`）。手写而不用 formatter / `Calendar`：不依赖 locale，也不用为每个日期建一个历法对象。
    static func parseStrictISO8601(_ text: String) -> (Date, TimeZone)? {
        var parser = DateParser()
        return parser.parse(Array(text.utf8)[...])
    }

    /// 时区按偏移缓存：一份日志里通常只有几种。
    private struct DateParser {
        private var zones: [Int: TimeZone] = [:]

        mutating func parse(_ text: some RandomAccessCollection<UInt8>) -> (Date, TimeZone)? {
            guard text.count == 20 || text.count == 25 else { return nil }
            func byte(_ offset: Int) -> UInt8 { text[text.index(text.startIndex, offsetBy: offset)] }
            func number(_ range: Range<Int>) -> Int? {
                var value = 0
                for offset in range {
                    let c = byte(offset)
                    guard c >= 0x30, c <= 0x39 else { return nil }
                    value = value * 10 + Int(c - 0x30)
                }
                return value
            }
            guard let year = number(0..<4), byte(4) == UInt8(ascii: "-"),
                  let month = number(5..<7), (1...12).contains(month), byte(7) == UInt8(ascii: "-"),
                  let day = number(8..<10), byte(10) == UInt8(ascii: "T"),
                  let hour = number(11..<13), byte(13) == UInt8(ascii: ":"),
                  let minute = number(14..<16), byte(16) == UInt8(ascii: ":"),
                  let second = number(17..<19)
            else { return nil }

            let offset: Int
            switch byte(19) {
            case UInt8(ascii: "Z") where text.count == 20:
                offset = 0
            case UInt8(ascii: "+"), UInt8(ascii: "-"):
                guard text.count == 25, byte(22) == UInt8(ascii: ":"),
                      let hours = number(20..<22), let minutes = number(23..<25)
                else { return nil }
                let magnitude = hours * 3600 + minutes * 60
                offset = byte(19) == UInt8(ascii: "+") ? magnitude : -magnitude
            default:
                return nil
            }
            let zone: TimeZone
            if let cached = zones[offset] {
                zone = cached
            } else {
                guard let created = TimeZone(secondsFromGMT: offset) else { return nil }
                zones[offset] = created
                zone = created
            }
            let seconds = Self.daysSince1970(year: year, month: month, day: day) * 86_400 + hour * 3600 + minute * 60 + second
            return (Date(timeIntervalSince1970: TimeInterval(seconds - offset)), zone)
        }

        /// 公历日期 → 距 1970-01-01 的天数。年从 3 月起算，闰日落在年末，月长才有规律（每 5 个月 153 天）。
        private static func daysSince1970(year: Int, month: Int, day: Int) -> Int {
            let y = month <= 2 ? year - 1 : year
            let dayOfYear = (153 * (month > 2 ? month - 3 : month + 9) + 2) / 5 + day - 1
            // 719468：0000-03-01 到 1970-01-01 的天数。git 的年份不为负，整除就是向下取整。
            return y * 365 + y / 4 - y / 100 + y / 400 + dayOfYear - 719_468
        }
    }
}
