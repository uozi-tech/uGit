import Foundation

/// git config 文本的语法高亮（配置页编辑器用），纯逻辑：输入一行文本和行首状态，输出着色区间和行尾状态。
///
/// 按 git 自己的解析规则（`config.c` 的 `parse_value` / `get_base_var`）切：
/// - `[section]`、`[section "subsection"]`（子节里 `\"` `\\` 转义）、老式 `[section.sub]`；`]` 之后同一行还能接键值；
/// - `key`、`=`、值；只写键名是布尔简写；
/// - 值里 `"` 开关引号、`\n` `\t` `\b` `\"` `\\` 是转义、行尾的 `\` 续到下一行；引号外的 `#` / `;` 起注释；
/// - 整个值（不跨行、没有引号和转义）是 `true/false/yes/no/on/off` 当布尔，`-?数字` 加可选 `k/m/g` 当数字。
///
/// 跨行的只有续行：一行的行尾状态非普通，**当且仅当**它以 `\` 结尾。所以增量高亮不用存每行状态：
/// 改动处往前找到「上一行不以 `\` 结尾」的行（它一定从普通状态开始），往后扫到「不以 `\` 结尾」的行为止
/// （见 `rehighlightRange(in:edited:)`）。区间都是 UTF-16 偏移，直接给 `NSTextStorage` 用。
nonisolated enum ConfigSyntaxKind: Int, Sendable, CaseIterable {
    /// `[`、`]`、`=`。
    case punctuation
    /// 节名（`core`、`remote`）。
    case section
    /// 子节（连引号：`"origin"`）。
    case subsection
    case key
    case boolean
    case number
    /// 不加引号的普通值。
    case value
    /// 引号串（连引号）。
    case quoted
    /// 转义（`\t`、`\"`）和行尾续行 `\`。
    case escape
    case comment
}

nonisolated struct ConfigSyntaxToken: Sendable, Equatable {
    var range: NSRange
    var kind: ConfigSyntaxKind

    init(_ location: Int, _ length: Int, _ kind: ConfigSyntaxKind) {
        range = NSRange(location: location, length: length)
        self.kind = kind
    }
}

/// 行首 / 行尾处于什么结构里。
nonisolated enum ConfigSyntaxState: UInt8, Sendable {
    case normal
    /// 上一行的值以 `\` 续到这一行（引号外）。
    case continuedValue
    /// 同上，续行时在引号里。
    case continuedQuoted
}

nonisolated enum ConfigSyntax {
    struct Line: Sendable, Equatable {
        var tokens: [ConfigSyntaxToken]
        var end: ConfigSyntaxState
    }

    private static let space: UInt16 = 0x20, tab: UInt16 = 0x09, quote: UInt16 = 0x22, backslash: UInt16 = 0x5C
    private static let hash: UInt16 = 0x23, semicolon: UInt16 = 0x3B, open: UInt16 = 0x5B, close: UInt16 = 0x5D
    private static let equals: UInt16 = 0x3D, dash: UInt16 = 0x2D, dot: UInt16 = 0x2E
    private static let newline: UInt16 = 0x0A, carriageReturn: UInt16 = 0x0D

    private static let booleans: Set<String> = ["true", "false", "yes", "no", "on", "off"]

    // MARK: - 一行

    /// 一行（不含换行符）的着色区间（按位置排好、互不重叠，偏移相对行首）和行尾状态。
    static func highlight(_ line: String, start: ConfigSyntaxState = .normal) -> Line {
        highlight(Array(line.utf16), start: start)
    }

    static func highlight(_ units: [UInt16], start: ConfigSyntaxState) -> Line {
        var scanner = Scanner(units: units)
        let end = scanner.run(start: start)
        return Line(tokens: scanner.tokens, end: end)
    }

    private struct Scanner {
        let units: [UInt16]
        var tokens: [ConfigSyntaxToken] = []
        var index = 0
        var count: Int { units.count }

        init(units: [UInt16]) {
            // `\r\n` 换行：git 把 `\r` 当换行的一部分，高亮时也不算进行内容。
            var units = units
            if units.last == ConfigSyntax.carriageReturn { units.removeLast() }
            self.units = units
        }

        mutating func run(start: ConfigSyntaxState) -> ConfigSyntaxState {
            if start != .normal {
                return value(inQuote: start == .continuedQuoted, fresh: false)
            }
            skipSpaces()
            guard index < count else { return .normal }
            switch units[index] {
            case ConfigSyntax.hash, ConfigSyntax.semicolon:
                comment()
                return .normal
            case ConfigSyntax.open:
                guard header() else { return .normal }
                skipSpaces()
                guard index < count else { return .normal }
                if isCommentStart(units[index]) {
                    comment()
                    return .normal
                }
                return keyValue()
            default:
                return keyValue()
            }
        }

        mutating func skipSpaces() {
            while index < count, units[index] == ConfigSyntax.space || units[index] == ConfigSyntax.tab { index += 1 }
        }

        func isCommentStart(_ unit: UInt16) -> Bool { unit == ConfigSyntax.hash || unit == ConfigSyntax.semicolon }

        static func isAlphanumeric(_ unit: UInt16) -> Bool {
            (0x30...0x39).contains(unit) || (0x41...0x5A).contains(unit) || (0x61...0x7A).contains(unit)
        }

        mutating func add(_ start: Int, _ end: Int, _ kind: ConfigSyntaxKind) {
            guard end > start else { return }
            tokens.append(ConfigSyntaxToken(start, end - start, kind))
        }

        mutating func comment() {
            add(index, count, .comment)
            index = count
        }

        /// `[section "subsection"]`。返回 `false`：没有闭合的 `]`，这一行剩下的不再着色。
        mutating func header() -> Bool {
            add(index, index + 1, .punctuation)
            index += 1
            let nameStart = index
            while index < count, Self.isAlphanumeric(units[index]) || units[index] == ConfigSyntax.dash || units[index] == ConfigSyntax.dot {
                index += 1
            }
            add(nameStart, index, .section)
            skipSpaces()
            if index < count, units[index] == ConfigSyntax.quote {
                var runStart = index
                index += 1
                while index < count {
                    let unit = units[index]
                    if unit == ConfigSyntax.backslash, index + 1 < count {
                        add(runStart, index, .subsection)
                        add(index, index + 2, .escape)
                        index += 2
                        runStart = index
                        continue
                    }
                    index += 1
                    if unit == ConfigSyntax.quote { break }
                }
                add(runStart, index, .subsection)
                skipSpaces()
            }
            guard index < count, units[index] == ConfigSyntax.close else { return false }
            add(index, index + 1, .punctuation)
            index += 1
            return true
        }

        /// `key = value`、只写键名的布尔简写。
        mutating func keyValue() -> ConfigSyntaxState {
            let keyStart = index
            while index < count, Self.isAlphanumeric(units[index]) || units[index] == ConfigSyntax.dash { index += 1 }
            guard index > keyStart else { return .normal }
            add(keyStart, index, .key)
            skipSpaces()
            guard index < count else { return .normal }
            if isCommentStart(units[index]) {
                comment()
                return .normal
            }
            guard units[index] == ConfigSyntax.equals else { return .normal }
            add(index, index + 1, .punctuation)
            index += 1
            skipSpaces()
            return value(inQuote: false, fresh: true)
        }

        /// 值：从 `index` 扫到行尾或注释。`fresh`：这一行就是值的开头（不是续行），整值才参与布尔 / 数字判定。
        mutating func value(inQuote: Bool, fresh: Bool) -> ConfigSyntaxState {
            var inQuote = inQuote
            var runStart = index
            var plainRuns: [(Int, Int)] = []
            var structured = !fresh
            let firstToken = tokens.count

            func closeRun(_ scanner: inout Scanner, at end: Int, quoted: Bool) {
                if quoted {
                    scanner.add(runStart, end, .quoted)
                } else {
                    // 引号外首尾的空白不着色（行尾的 git 会去掉）。
                    var first = runStart
                    while first < end, scanner.units[first] == ConfigSyntax.space || scanner.units[first] == ConfigSyntax.tab {
                        first += 1
                    }
                    var trimmed = end
                    while trimmed > first, scanner.units[trimmed - 1] == ConfigSyntax.space || scanner.units[trimmed - 1] == ConfigSyntax.tab {
                        trimmed -= 1
                    }
                    if trimmed > first { plainRuns.append((first, trimmed)) }
                    scanner.add(first, trimmed, .value)
                }
            }

            while index < count {
                let unit = units[index]
                if !inQuote, isCommentStart(unit) {
                    closeRun(&self, at: index, quoted: false)
                    comment()
                    runStart = count
                    break
                }
                if unit == ConfigSyntax.backslash {
                    structured = true
                    closeRun(&self, at: index, quoted: inQuote)
                    if index + 1 == count {
                        add(index, count, .escape)
                        return inQuote ? .continuedQuoted : .continuedValue
                    }
                    add(index, index + 2, .escape)
                    index += 2
                    runStart = index
                    continue
                }
                if unit == ConfigSyntax.quote {
                    structured = true
                    if inQuote {
                        index += 1
                        closeRun(&self, at: index, quoted: true)
                        inQuote = false
                        runStart = index
                    } else {
                        closeRun(&self, at: index, quoted: false)
                        runStart = index
                        index += 1
                        inQuote = true
                    }
                    continue
                }
                index += 1
            }
            if runStart < count { closeRun(&self, at: count, quoted: inQuote) }

            // 整个值是一段不加引号的纯文本：看是不是布尔 / 数字。
            if !structured, plainRuns.count == 1,
               let position = tokens[firstToken...].firstIndex(where: { $0.kind == .value }) {
                let (start, end) = plainRuns[0]
                let text = String(decoding: units[start..<end], as: UTF16.self)
                if ConfigSyntax.booleans.contains(text.lowercased()) {
                    tokens[position].kind = .boolean
                } else if ConfigSyntax.isNumber(text) {
                    tokens[position].kind = .number
                }
            }
            return .normal
        }
    }

    /// git 的整数写法：可带正负号，可带 `k` / `m` / `g` 单位。
    static func isNumber(_ text: String) -> Bool {
        var scalars = Substring(text)
        if scalars.first == "-" || scalars.first == "+" { scalars = scalars.dropFirst() }
        if let last = scalars.last, "kKmMgG".contains(last) { scalars = scalars.dropLast() }
        return !scalars.isEmpty && scalars.allSatisfy { $0.isASCII && $0.isNumber }
    }

    // MARK: - 整份文本

    /// 改了 `edited`（改后的文本里的区间）之后要重新着色的整行区间，以及区间内各行的着色（偏移相对全文）。
    ///
    /// 往前：从改动所在行一直退到「上一行不以 `\` 结尾」的行，它一定从普通状态开始。往后：至少多扫一行
    /// （改动可能去掉了行尾的 `\`，下一行原来是续行），之后只要扫过的行以 `\` 结尾就继续。
    static func rehighlightRange(in text: NSString, edited: NSRange) -> (range: NSRange, tokens: [ConfigSyntaxToken]) {
        let length = text.length
        let clamped = NSRange(location: min(edited.location, length), length: min(edited.length, length - min(edited.location, length)))
        let touched = text.lineRange(for: clamped)
        var start = touched.location
        while start > 0, endsWithContinuation(text, lineEnd: start) {
            start = text.lineRange(for: NSRange(location: start - 1, length: 0)).location
        }

        var tokens: [ConfigSyntaxToken] = []
        var state = ConfigSyntaxState.normal
        var location = start
        let touchedEnd = NSMaxRange(touched)
        while location < length {
            let lineStart = location
            let line = text.lineRange(for: NSRange(location: location, length: 0))
            let content = contentRange(of: line, in: text)
            var units = [UInt16](repeating: 0, count: content.length)
            text.getCharacters(&units, range: content)
            let result = highlight(units, start: state)
            for token in result.tokens {
                tokens.append(ConfigSyntaxToken(token.range.location + lineStart, token.range.length, token.kind))
            }
            state = result.end
            location = NSMaxRange(line)
            // 改动范围之后的行：扫完这一行，只有它以 `\` 结尾（下一行的状态可能变了）才继续。
            if lineStart >= touchedEnd, !endsWithContinuation(text, lineEnd: location) { break }
        }
        return (NSRange(location: start, length: max(location, start) - start), tokens)
    }

    /// 一行去掉行尾换行符（`\n` / `\r\n`）后的区间。
    static func contentRange(of line: NSRange, in text: NSString) -> NSRange {
        var end = NSMaxRange(line)
        if end > line.location, text.character(at: end - 1) == newline { end -= 1 }
        if end > line.location, text.character(at: end - 1) == carriageReturn { end -= 1 }
        return NSRange(location: line.location, length: end - line.location)
    }

    /// `lineEnd` 是下一行的行首；它前面那一行（去掉换行符）以 `\` 结尾。
    private static func endsWithContinuation(_ text: NSString, lineEnd: Int) -> Bool {
        guard lineEnd > 0 else { return false }
        let line = text.lineRange(for: NSRange(location: lineEnd - 1, length: 0))
        let content = contentRange(of: line, in: text)
        // 只有真有换行符的行才可能续到下一行（最后一行没有下一行）。
        guard NSMaxRange(content) < NSMaxRange(line), content.length > 0 else { return false }
        return text.character(at: NSMaxRange(content) - 1) == backslash
    }

    // MARK: - 行号

    /// 每一行行首的 UTF-16 偏移（第一个永远是 0；文本以换行结尾时，最后多一个空行）。
    static func lineStarts(in text: NSString) -> [Int] {
        var starts = [0]
        let length = text.length
        var buffer = [unichar](repeating: 0, count: 4096)
        var location = 0
        while location < length {
            let chunk = min(buffer.count, length - location)
            text.getCharacters(&buffer, range: NSRange(location: location, length: chunk))
            for offset in 0..<chunk where buffer[offset] == newline {
                starts.append(location + offset + 1)
            }
            location += chunk
        }
        return starts
    }

    /// `offset` 所在行（从 0 数）。`starts` 来自 `lineStarts(in:)`。
    static func lineIndex(containing offset: Int, starts: [Int]) -> Int {
        var low = 0, high = starts.count - 1
        while low < high {
            let mid = (low + high + 1) / 2
            if starts[mid] <= offset { low = mid } else { high = mid - 1 }
        }
        return low
    }
}

// MARK: - 校验报错的行号

nonisolated enum ConfigValidationMessage {
    /// git 的报错里的行号（从 1 数）：`fatal: bad config line 3 in file config`。没有行号时为 `nil`。
    ///
    /// - Parameter lineCount: 文本的行数（`ConfigSyntax.lineStarts` 的个数）。错在没有换行结尾的最后一行时，git 报的是
    ///   下一行（读到文件尾才数上），这里收回到最后一行。
    static func line(in message: String, lineCount: Int) -> Int? {
        guard let match = message.firstMatch(of: /\bline (\d+)\b/), let line = Int(match.1), line > 0 else { return nil }
        return min(line, max(lineCount, 1))
    }
}

// MARK: - 缩进

/// 编辑器的缩进操作（纯文本变换）。git config 惯用一个制表符缩进键值行。
nonisolated enum ConfigIndentation {
    /// 在 `line`（不含换行符）末尾回车后，新行该带的缩进：节头之后缩进一个制表符，否则沿用这一行的前导空白。
    static func newlineIndentation(after line: String) -> String {
        let leading = String(line.prefix { $0 == " " || $0 == "\t" })
        let trimmed = line.drop { $0 == " " || $0 == "\t" }
        if trimmed.hasPrefix("[") { return "\t" }
        return leading
    }

    /// 每行行首加一个制表符（空行不加）。`lines` 可以以换行结尾，结尾的换行保持不动。
    static func indent(_ lines: String) -> String {
        mapLines(lines) { $0.isEmpty ? $0 : "\t" + $0 }
    }

    /// 每行行首去掉一个制表符，没有制表符时去掉至多 4 个空格。
    static func outdent(_ lines: String) -> String {
        mapLines(lines) { line in
            if line.hasPrefix("\t") { return String(line.dropFirst()) }
            let spaces = line.prefix(4).prefix { $0 == " " }.count
            return String(line.dropFirst(spaces))
        }
    }

    private static func mapLines(_ text: String, _ transform: (String) -> String) -> String {
        var parts = text.components(separatedBy: "\n")
        let trailingNewline = text.hasSuffix("\n")
        if trailingNewline { parts.removeLast() }
        let mapped = parts.map(transform).joined(separator: "\n")
        return trailingNewline ? mapped + "\n" : mapped
    }
}
