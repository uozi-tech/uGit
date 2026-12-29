import Foundation

// MARK: - 模型

/// 一个文件的 diff。
public struct GitFileDiff: Sendable, Equatable, Identifiable {
    public enum Change: Sendable, Equatable {
        case added
        case deleted
        case modified
        /// 只改了文件模式（如加了可执行位），没有内容改动。
        case modeChanged
        case renamed(similarity: Int?)
        case copied(similarity: Int?)
    }

    /// 旧路径；新增文件为 `nil`。
    public var oldPath: String?
    /// 新路径；删除文件为 `nil`。
    public var newPath: String?
    public var change: Change
    public var oldMode: String?
    public var newMode: String?
    public var isBinary: Bool
    public var hunks: [GitDiffHunk]

    public init(
        oldPath: String?,
        newPath: String?,
        change: Change,
        oldMode: String? = nil,
        newMode: String? = nil,
        isBinary: Bool = false,
        hunks: [GitDiffHunk] = []
    ) {
        self.oldPath = oldPath
        self.newPath = newPath
        self.change = change
        self.oldMode = oldMode
        self.newMode = newMode
        self.isBinary = isBinary
        self.hunks = hunks
    }

    /// 展示 / 标识用的路径：优先新路径。
    public var path: String { newPath ?? oldPath ?? "" }
    public var id: String { path }
}

/// 一个 `@@ -a,b +c,d @@` 块。
public struct GitDiffHunk: Sendable, Equatable {
    public var oldStart: Int
    public var oldCount: Int
    public var newStart: Int
    public var newCount: Int
    /// `@@` 之后的函数 / 段落上下文（可能为空）。
    public var section: String
    public var lines: [GitDiffLine]

    public init(oldStart: Int, oldCount: Int, newStart: Int, newCount: Int, section: String = "", lines: [GitDiffLine] = []) {
        self.oldStart = oldStart
        self.oldCount = oldCount
        self.newStart = newStart
        self.newCount = newCount
        self.section = section
        self.lines = lines
    }

    /// 还原出的 `@@ … @@` 头。
    public var header: String {
        let base = "@@ -\(oldStart),\(oldCount) +\(newStart),\(newCount) @@"
        return section.isEmpty ? base : base + " " + section
    }
}

/// diff 里的一行。
public struct GitDiffLine: Sendable, Equatable {
    public enum Kind: Sendable, Equatable {
        case context, added, removed
    }

    public var kind: Kind
    /// 去掉首字符（空格 / + / -）后的内容。CRLF 文件的 `\r` 保留在末尾。
    public var text: String
    public var oldLineNumber: Int?
    public var newLineNumber: Int?
    /// 这一行后面跟着 `\ No newline at end of file`。
    public var missingNewlineAtEnd: Bool

    public init(kind: Kind, text: String, oldLineNumber: Int?, newLineNumber: Int?, missingNewlineAtEnd: Bool = false) {
        self.kind = kind
        self.text = text
        self.oldLineNumber = oldLineNumber
        self.newLineNumber = newLineNumber
        self.missingNewlineAtEnd = missingNewlineAtEnd
    }
}

/// diff 的空白处理（「忽略空白」开关）。
///
/// - `.ignoreAll`（`-w` / `--ignore-all-space`）：比较时忽略所有空白；只改缩进的行不再显示为改动。
/// - `.ignoreChange`（`-b` / `--ignore-space-change`）：只忽略空白**数量**的变化（行尾空白、多个空格
///   变一个），新加或删掉整段空白仍算改动。
///
/// 两种模式下补丁里的上下文行取自**新**侧，与旧侧的真实内容不一定一致，按这份 diff 生成的按行补丁
/// `git apply` 时对不上，所以 App 在非 `.none` 时禁用按行暂存 / 丢弃。不写 `--ignore-blank-lines`：
/// 它会让 hunk 的行号区间与内容脱节。用户配置里没有对应的「默认忽略空白」项，不需要显式覆盖。
public enum GitDiffWhitespace: String, Sendable, Equatable, CaseIterable {
    case none
    case ignoreAll
    case ignoreChange
}

// MARK: - 参数与解析器

/// 统一 diff（`git diff` / `git diff-tree -p`）的参数与解析器。
///
/// 参数说明（`options`，各个 diff 命令共用）：
/// - 全局 `-c core.quotePath=false`（见 `globalOptions`）：中文等非 ASCII 路径原样输出，
///   不转成 `"\346\226\207"`。含引号 / 反斜杠 / 控制字符的路径仍会被 C 风格加引号，解析器负责反转义。
/// - `--no-color`：覆盖 `color.ui=always`。
/// - `--no-ext-diff`：不走用户配置的外部 diff 工具。
/// - `--no-textconv`：输出真实内容，以后按行暂存生成的补丁才能 apply 回去。
/// - `--src-prefix=a/ --dst-prefix=b/`：覆盖 `diff.noprefix` / `diff.mnemonicPrefix`，前缀固定。
/// - `--find-renames`：重命名显示为 rename 而不是删 + 增（覆盖 `diff.renames=false`）。
/// - `--submodule=short`：子模块只显示提交变化（覆盖 `diff.submodule=log`）。
///
/// 不用 `-z`：它只影响 `--raw` / `--numstat` / `--name-only` 等格式，对补丁正文没有作用。
/// 文件名含空格时 git 会在 `---` / `+++` 行末尾补一个 TAB，解析器会去掉它。
/// 不支持合并提交的 combined diff（`diff --cc`）；提交 diff 用 `--diff-merges=first-parent`。
public enum GitDiffParser {
    public static let globalOptions = ["-c", "core.quotePath=false"]

    public static let options = [
        "--no-color",
        "--no-ext-diff",
        "--no-textconv",
        "--src-prefix=a/",
        "--dst-prefix=b/",
        "--find-renames",
        "--submodule=short",
    ]

    /// 空白处理对应的参数（追加在 `options` 之后）。见 `GitDiffWhitespace`。
    public static func whitespaceArguments(_ mode: GitDiffWhitespace) -> [String] {
        switch mode {
        case .none: []
        case .ignoreAll: ["--ignore-all-space"]
        case .ignoreChange: ["--ignore-space-change"]
        }
    }

    /// 新增一个符号链接的补丁，与 git 暂存后 `diff --cached` 的输出同形（模式 120000、内容是链接目标、末尾无换行），
    /// 少了 `index` 行。未跟踪的符号链接用它：`diff --no-index` 遇到指向目录的链接会把它当目录处理，出不了补丁。
    public static func newSymlinkPatch(path: String, target: String) -> Data {
        let a = quotedPath("a/" + path)
        let b = quotedPath("b/" + path)
        return Data("""
            diff --git \(a) \(b)
            new file mode 120000
            --- /dev/null
            +++ \(b)
            @@ -0,0 +1 @@
            +\(target)
            \\ No newline at end of file

            """.utf8)
    }

    /// 按 git 在 `core.quotePath=false` 下的规则给路径加引号：只有含 `"`、`\` 或控制字符时才 C 风格转义。
    static func quotedPath(_ path: String) -> String {
        let bytes = Array(path.utf8)
        guard bytes.contains(where: { $0 < 0x20 || $0 == 0x7F || $0 == UInt8(ascii: "\"") || $0 == UInt8(ascii: "\\") }) else {
            return path
        }
        var output: [UInt8] = [UInt8(ascii: "\"")]
        for byte in bytes {
            let escape: String? = switch byte {
            case 0x07: "a"
            case 0x08: "b"
            case 0x09: "t"
            case 0x0A: "n"
            case 0x0B: "v"
            case 0x0C: "f"
            case 0x0D: "r"
            case UInt8(ascii: "\""): "\""
            case UInt8(ascii: "\\"): "\\"
            case ..<0x20, 0x7F: String(format: "%03o", byte)
            default: nil
            }
            if let escape {
                output.append(UInt8(ascii: "\\"))
                output += Array(escape.utf8)
            } else {
                output.append(byte)
            }
        }
        output.append(UInt8(ascii: "\""))
        return String(decoding: output, as: UTF8.self)
    }

    public static func parse(_ data: Data) throws -> [GitFileDiff] {
        var parser = Parser()
        try data.forEachLine { try parser.consume($0) }
        return try parser.finish()
    }

    public static func parse(_ text: String) throws -> [GitFileDiff] {
        try parse(Data(text.utf8))
    }

    // MARK: 状态机

    private struct Parser {
        /// 正在组装的文件。
        struct PendingFile {
            var headerOld: String?
            var headerNew: String?
            var minusPath: String??
            var plusPath: String??
            var renameFrom: String?
            var renameTo: String?
            var copyFrom: String?
            var copyTo: String?
            var similarity: Int?
            var isNew = false
            var isDeleted = false
            var oldMode: String?
            var newMode: String?
            var isBinary = false
            var hunks: [GitDiffHunk] = []
        }

        var files: [GitFileDiff] = []
        var current: PendingFile?
        /// 当前 hunk 还剩多少旧 / 新行没读；两者都为 0 时 hunk 结束。
        var remainingOld = 0
        var remainingNew = 0
        var nextOld = 0
        var nextNew = 0

        var inHunk: Bool { remainingOld > 0 || remainingNew > 0 }

        mutating func consume(_ bytes: Slice<UnsafeRawBufferPointer>) throws {
            if current != nil, !(current!.hunks.isEmpty), bytes.first == UInt8(ascii: "\\") {
                markMissingNewline()
                return
            }
            if inHunk {
                try consumeHunkLine(bytes)
                return
            }
            let line = String(decoding: bytes, as: UTF8.self)
            if line.hasPrefix("diff --git ") {
                try flush()
                current = PendingFile()
                let (old, new) = Self.headerPaths(String(line.dropFirst("diff --git ".count)))
                current?.headerOld = old
                current?.headerNew = new
                return
            }
            guard current != nil else { return }  // diff 之前的杂项（如 diff-tree 的提交 id 行）
            if line.hasPrefix("@@ ") {
                try startHunk(line)
            } else if line.hasPrefix("--- ") {
                current?.minusPath = Self.sidePath(String(line.dropFirst(4)), prefix: "a/")
            } else if line.hasPrefix("+++ ") {
                current?.plusPath = Self.sidePath(String(line.dropFirst(4)), prefix: "b/")
            } else if line.hasPrefix("new file mode ") {
                current?.isNew = true
                current?.newMode = String(line.dropFirst("new file mode ".count))
            } else if line.hasPrefix("deleted file mode ") {
                current?.isDeleted = true
                current?.oldMode = String(line.dropFirst("deleted file mode ".count))
            } else if line.hasPrefix("old mode ") {
                current?.oldMode = String(line.dropFirst("old mode ".count))
            } else if line.hasPrefix("new mode ") {
                current?.newMode = String(line.dropFirst("new mode ".count))
            } else if line.hasPrefix("rename from ") {
                current?.renameFrom = Self.unquote(String(line.dropFirst("rename from ".count)))
            } else if line.hasPrefix("rename to ") {
                current?.renameTo = Self.unquote(String(line.dropFirst("rename to ".count)))
            } else if line.hasPrefix("copy from ") {
                current?.copyFrom = Self.unquote(String(line.dropFirst("copy from ".count)))
            } else if line.hasPrefix("copy to ") {
                current?.copyTo = Self.unquote(String(line.dropFirst("copy to ".count)))
            } else if line.hasPrefix("similarity index ") {
                current?.similarity = Int(line.dropFirst("similarity index ".count).dropLast())
            } else if line.hasPrefix("index ") {
                // `index abc..def 100644`：模式未变时末尾带一次模式。
                let parts = line.split(separator: " ")
                if parts.count == 3, current?.oldMode == nil, current?.newMode == nil {
                    current?.oldMode = String(parts[2])
                    current?.newMode = String(parts[2])
                }
            } else if line.hasPrefix("Binary files ") || line == "GIT binary patch" {
                current?.isBinary = true
            }
            // 其他扩展头（dissimilarity index 等）忽略。
        }

        mutating func startHunk(_ line: String) throws {
            guard let hunk = Self.parseHunkHeader(line) else {
                throw GitParseError(parser: "diff", message: "malformed hunk header", record: line)
            }
            current?.hunks.append(hunk)
            remainingOld = hunk.oldCount
            remainingNew = hunk.newCount
            nextOld = hunk.oldStart
            nextNew = hunk.newStart
        }

        /// 行首标记按字节认，不按 `Character`：正文以组合符开头时（`+` 后面跟 U+0301）两者会并成一个字符，就认不出 `+` 了。
        mutating func consumeHunkLine(_ line: Slice<UnsafeRawBufferPointer>) throws {
            let marker = line.first
            let text = String(decoding: line.dropFirst(), as: UTF8.self)
            let diffLine: GitDiffLine
            switch marker {
            case UInt8(ascii: "+"):
                guard remainingNew > 0 else { throw unexpected(line) }
                diffLine = GitDiffLine(kind: .added, text: text, oldLineNumber: nil, newLineNumber: nextNew)
                nextNew += 1
                remainingNew -= 1
            case UInt8(ascii: "-"):
                guard remainingOld > 0 else { throw unexpected(line) }
                diffLine = GitDiffLine(kind: .removed, text: text, oldLineNumber: nextOld, newLineNumber: nil)
                nextOld += 1
                remainingOld -= 1
            case UInt8(ascii: " "), nil:
                // `nil`：空上下文行在 `diff.suppressBlankEmpty=true` 时连前导空格都没有。
                guard remainingOld > 0, remainingNew > 0 else { throw unexpected(line) }
                diffLine = GitDiffLine(kind: .context, text: text, oldLineNumber: nextOld, newLineNumber: nextNew)
                nextOld += 1
                nextNew += 1
                remainingOld -= 1
                remainingNew -= 1
            default:
                throw unexpected(line)
            }
            let hunkIndex = current!.hunks.count - 1
            current!.hunks[hunkIndex].lines.append(diffLine)
        }

        func unexpected(_ line: Slice<UnsafeRawBufferPointer>) -> GitParseError {
            GitParseError(parser: "diff", message: "line does not fit hunk counts", record: String(decoding: line, as: UTF8.self))
        }

        mutating func markMissingNewline() {
            let hunkIndex = current!.hunks.count - 1
            guard !current!.hunks[hunkIndex].lines.isEmpty else { return }
            let lineIndex = current!.hunks[hunkIndex].lines.count - 1
            current!.hunks[hunkIndex].lines[lineIndex].missingNewlineAtEnd = true
        }

        mutating func flush() throws {
            guard let file = current else { return }
            if inHunk {
                throw GitParseError(parser: "diff", message: "hunk ended early", record: file.headerNew ?? "")
            }
            current = nil

            let oldPath: String?
            let newPath: String?
            if file.isNew {
                oldPath = nil
                newPath = file.plusPath ?? file.headerNew ?? file.headerOld
            } else if file.isDeleted {
                oldPath = file.minusPath ?? file.headerOld ?? file.headerNew
                newPath = nil
            } else {
                oldPath = file.renameFrom ?? file.copyFrom ?? file.minusPath ?? file.headerOld
                newPath = file.renameTo ?? file.copyTo ?? file.plusPath ?? file.headerNew
            }

            let change: GitFileDiff.Change
            if file.isNew {
                change = .added
            } else if file.isDeleted {
                change = .deleted
            } else if file.renameFrom != nil || file.renameTo != nil {
                change = .renamed(similarity: file.similarity)
            } else if file.copyFrom != nil || file.copyTo != nil {
                change = .copied(similarity: file.similarity)
            } else if file.hunks.isEmpty, !file.isBinary, file.oldMode != nil, file.oldMode != file.newMode {
                change = .modeChanged
            } else {
                change = .modified
            }

            files.append(GitFileDiff(
                oldPath: oldPath,
                newPath: newPath,
                change: change,
                oldMode: file.isNew ? nil : file.oldMode,
                newMode: file.isDeleted ? nil : file.newMode,
                isBinary: file.isBinary,
                hunks: file.hunks
            ))
        }

        mutating func finish() throws -> [GitFileDiff] {
            try flush()
            return files
        }

        // MARK: 头部字段

        /// `@@ -a[,b] +c[,d] @@[ section]`，省略的计数为 1。
        static func parseHunkHeader(_ line: String) -> GitDiffHunk? {
            let body = line.dropFirst(3)  // "@@ "
            guard let close = body.range(of: " @@") else { return nil }
            let ranges = body[..<close.lowerBound].split(separator: " ")
            guard ranges.count == 2, ranges[0].hasPrefix("-"), ranges[1].hasPrefix("+"),
                  let old = parseRange(ranges[0].dropFirst()),
                  let new = parseRange(ranges[1].dropFirst())
            else { return nil }
            var section = String(body[close.upperBound...])
            if section.hasPrefix(" ") { section.removeFirst() }
            return GitDiffHunk(oldStart: old.start, oldCount: old.count, newStart: new.start, newCount: new.count, section: section)
        }

        static func parseRange(_ text: Substring) -> (start: Int, count: Int)? {
            let parts = text.split(separator: ",", omittingEmptySubsequences: false)
            guard let start = Int(parts[0]) else { return nil }
            if parts.count == 1 { return (start, 1) }
            guard parts.count == 2, let count = Int(parts[1]) else { return nil }
            return (start, count)
        }

        /// `---` / `+++` 行的路径：`/dev/null` → `.some(nil)`；否则去掉前缀和文件名含空格时补的 TAB。
        static func sidePath(_ raw: String, prefix: String) -> String?? {
            var value = raw
            if value.hasSuffix("\t") { value.removeLast() }
            if value == "/dev/null" { return .some(nil) }
            value = unquote(value)
            if value.hasPrefix(prefix) { value.removeFirst(prefix.count) }
            return .some(value)
        }

        /// `diff --git a/x b/y` 里的两条路径。只在没有 `---` / `+++` / rename 行时兜底使用
        /// （二进制、纯模式改动、空文件新增 / 删除）。不加引号时路径里的空格让切分有歧义：
        /// 优先取两侧相同的切法（非重命名的常见情形），否则取第一个 ` b/`。
        static func headerPaths(_ rest: String) -> (String?, String?) {
            if rest.hasPrefix("\"") {
                guard let (first, remainder) = takeQuoted(rest) else { return (nil, nil) }
                let second = remainder.hasPrefix(" ") ? String(remainder.dropFirst()) : remainder
                return (strip(first, "a/"), strip(unquote(second), "b/"))
            }
            guard rest.hasPrefix("a/") else { return (nil, nil) }
            if let quoteStart = rest.range(of: " \"b/") {
                return (strip(String(rest[..<quoteStart.lowerBound]), "a/"),
                        strip(unquote(String(rest[rest.index(after: quoteStart.lowerBound)...])), "b/"))
            }
            var candidates: [(String, String)] = []
            var searchStart = rest.startIndex
            while let range = rest.range(of: " b/", range: searchStart..<rest.endIndex) {
                candidates.append((String(rest[rest.index(rest.startIndex, offsetBy: 2)..<range.lowerBound]),
                                   String(rest[range.upperBound...])))
                searchStart = rest.index(after: range.lowerBound)
            }
            if let symmetric = candidates.first(where: { $0.0 == $0.1 }) {
                return symmetric
            }
            return candidates.first.map { ($0.0, $0.1) } ?? (nil, nil)
        }

        static func strip(_ value: String, _ prefix: String) -> String {
            value.hasPrefix(prefix) ? String(value.dropFirst(prefix.count)) : value
        }

        /// 读出开头的一个 C 风格引号串，返回反转义后的值和剩余部分。
        static func takeQuoted(_ text: String) -> (String, String)? {
            let bytes = Array(text.utf8)
            guard bytes.first == UInt8(ascii: "\"") else { return nil }
            var index = 1
            while index < bytes.count {
                if bytes[index] == UInt8(ascii: "\\") {
                    index += 2
                    continue
                }
                if bytes[index] == UInt8(ascii: "\"") {
                    let quoted = String(decoding: bytes[0...index], as: UTF8.self)
                    let rest = String(decoding: bytes[(index + 1)...], as: UTF8.self)
                    return (unquote(quoted), rest)
                }
                index += 1
            }
            return nil
        }

        /// git 的 C 风格路径引号：`"a\tb\"\\\303\251"` → 原始字节再按 UTF-8 解码。不带引号原样返回。
        static func unquote(_ text: String) -> String {
            let bytes = Array(text.utf8)
            guard bytes.count >= 2, bytes.first == UInt8(ascii: "\""), bytes.last == UInt8(ascii: "\"") else {
                return text
            }
            var output: [UInt8] = []
            var index = 1
            let end = bytes.count - 1
            while index < end {
                let byte = bytes[index]
                guard byte == UInt8(ascii: "\\"), index + 1 < end else {
                    output.append(byte)
                    index += 1
                    continue
                }
                let escaped = bytes[index + 1]
                switch escaped {
                case UInt8(ascii: "a"): output.append(0x07); index += 2
                case UInt8(ascii: "b"): output.append(0x08); index += 2
                case UInt8(ascii: "f"): output.append(0x0C); index += 2
                case UInt8(ascii: "n"): output.append(0x0A); index += 2
                case UInt8(ascii: "r"): output.append(0x0D); index += 2
                case UInt8(ascii: "t"): output.append(0x09); index += 2
                case UInt8(ascii: "v"): output.append(0x0B); index += 2
                case UInt8(ascii: "0")...UInt8(ascii: "7"):
                    var value = 0
                    var consumed = 0
                    while consumed < 3, index + 1 + consumed < end,
                          (UInt8(ascii: "0")...UInt8(ascii: "7")).contains(bytes[index + 1 + consumed]) {
                        value = value * 8 + Int(bytes[index + 1 + consumed] - UInt8(ascii: "0"))
                        consumed += 1
                    }
                    output.append(UInt8(truncatingIfNeeded: value))
                    index += 1 + consumed
                default:
                    output.append(escaped)  // \" \\ 等
                    index += 2
                }
            }
            return String(decoding: output, as: UTF8.self)
        }
    }
}
