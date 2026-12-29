import Foundation

/// 轻量语法高亮：按扩展名选语言，逐行扫出 token（关键字 / 字符串 / 注释 / 数字 / 类型名）。
///
/// 只为可见行计算 token（结果跟 `CTLine` 一起缓存在 `DiffDocumentView` 里）。跨行的结构（块注释、Swift /
/// Python 的三引号字符串、JS 模板字符串、Go 原始字符串、Markdown 代码块）靠**行首状态**接上：每一行从
/// `DiffSyntaxState` 开始扫、扫完给出行尾状态。各行的行首状态由 `DiffSyntaxStates` 在后台预先推好（整份
/// 新旧文件，或退而求其次按 hunk 内连续行推），绘制时只查表，不回头扫。
/// 输入是画出来的显示文本（制表符已展开），输出的区间直接是 UTF-16 偏移。
nonisolated enum DiffSyntaxKind: Int, Sendable, CaseIterable {
    case keyword
    case string
    case comment
    case number
    case type
}

nonisolated struct DiffSyntaxToken: Sendable, Equatable {
    var range: NSRange
    var kind: DiffSyntaxKind
}

/// 一行开头（或结尾）处于什么跨行结构里。一字节，按行存（10 万行 100 KB）。
nonisolated struct DiffSyntaxState: RawRepresentable, Hashable, Sendable {
    var rawValue: UInt8

    init(rawValue: UInt8) { self.rawValue = rawValue }

    static let normal = Self(rawValue: 0)
    /// 块注释里（`/* … */`）。
    static let blockComment = Self(rawValue: 1)
    /// Markdown 的 ``` / ~~~ 代码块里。
    static let fence = Self(rawValue: 2)
    /// 第 `index` 种跨行字符串（`DiffSyntaxLanguage.multiLineStrings[index]`）里。
    static func string(_ index: Int) -> Self { Self(rawValue: 3 + UInt8(index)) }

    var stringIndex: Int? { rawValue >= 3 ? Int(rawValue) - 3 : nil }
}

nonisolated struct DiffSyntaxLanguage: Sendable, Equatable {
    enum Flavor: Sendable, Equatable {
        case code
        case json
        case yaml
        case markdown
    }

    /// 能跨行的字符串定界符（起止相同）。`escapes`：反斜杠转义下一个字符（Go 的原始字符串没有转义）。
    struct MultiLineString: Sendable {
        var delimiter: String
        var escapes = true
        fileprivate var units: [UInt16] { Array(delimiter.utf16) }
    }

    var name: String
    var flavor: Flavor
    var keywords: Set<String>
    var lineComments: [String]
    /// 块注释（如 `/* … */`），可以跨行。
    var blockComment: (start: String, end: String)?
    /// 单行字符串的引号（不闭合就到行尾）。
    var quotes: Set<UInt16>
    var multiLineStrings: [MultiLineString]
    /// 首字母大写的标识符当类型名上色。
    var capitalizedTypes: Bool

    // 预先切好的 UTF-16 标记（扫描时不再逐字符现建数组）。
    fileprivate let lineCommentUnits: [[UInt16]]
    fileprivate let blockCommentUnits: (start: [UInt16], end: [UInt16])?
    fileprivate let multiLineUnits: [[UInt16]]
    /// 普通状态下能开启跨行结构的标记（块注释起始、跨行字符串定界符、Markdown 代码块）的 UTF-8 字节：一行里
    /// 一个都没有，行尾状态必然是普通，推状态时不用细扫。比的是整个标记而不只是首字节：带普通字符串、`//` 注释的
    /// 行很多，只看首字节的话它们都要白扫一遍。
    private let stateMarkers: [[UInt8]]

    init(name: String, flavor: Flavor = .code, keywords: Set<String> = [], lineComments: [String] = [],
         blockComment: (start: String, end: String)? = nil, quotes: Set<UInt16> = [0x22, 0x27],  // " '
         multiLineStrings: [MultiLineString] = [], capitalizedTypes: Bool = true) {
        self.name = name
        self.flavor = flavor
        self.keywords = keywords
        self.lineComments = lineComments
        self.blockComment = blockComment
        self.quotes = quotes
        self.multiLineStrings = multiLineStrings
        self.capitalizedTypes = capitalizedTypes
        lineCommentUnits = lineComments.map { Array($0.utf16) }
        blockCommentUnits = blockComment.map { (Array($0.start.utf16), Array($0.end.utf16)) }
        multiLineUnits = multiLineStrings.map(\.units)
        var markers = multiLineStrings.map { Array($0.delimiter.utf8) }
        if let blockComment { markers.append(Array(blockComment.start.utf8)) }
        if flavor == .markdown { markers += ["```", "~~~"].map { Array($0.utf8) } }
        stateMarkers = markers
    }

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.name == rhs.name }

    /// 有跨行结构（需要行首状态）。
    var carriesState: Bool { !stateMarkers.isEmpty }

    /// 这一行里有没有能开启跨行结构的标记。没有时，从普通状态开始扫完必然还是普通。
    fileprivate func containsStateMarker(_ text: String) -> Bool {
        var text = text
        return text.withUTF8 { bytes in
            guard let base = bytes.baseAddress else { return false }
            return stateMarkers.contains { memmem(base, bytes.count, $0, $0.count) != nil }
        }
    }

    /// 按文件名选语言；不认识为 `nil`（不高亮）。
    static func forPath(_ path: String) -> DiffSyntaxLanguage? {
        let name = (path as NSString).lastPathComponent.lowercased()
        let ext = (name as NSString).pathExtension
        switch ext {
        case "swift": return swift
        case "ts", "tsx", "mts", "cts", "js", "jsx", "mjs", "cjs": return javascript
        case "go": return go
        case "py", "pyi": return python
        case "json", "jsonc", "json5": return json
        case "yml", "yaml": return yaml
        case "md", "markdown", "mdx": return markdown
        case "c", "h", "m", "mm", "cc", "cpp", "hpp", "cxx", "java", "kt", "kts", "rs", "cs": return cFamily
        case "sh", "bash", "zsh": return shell
        default: return name == "makefile" || name == "dockerfile" ? shell : nil
        }
    }

    static let swift = DiffSyntaxLanguage(
        name: "swift",
        keywords: ["actor", "associatedtype", "async", "await", "break", "case", "catch", "class", "continue", "default",
                   "defer", "deinit", "do", "else", "enum", "extension", "fallthrough", "false", "fileprivate", "final",
                   "for", "func", "guard", "if", "import", "in", "init", "inout", "internal", "is", "isolated", "let",
                   "lazy", "mutating", "nil", "nonisolated", "open", "operator", "override", "private", "protocol",
                   "public", "repeat", "rethrows", "return", "self", "Self", "some", "any", "static", "struct", "subscript",
                   "super", "switch", "throw", "throws", "true", "try", "typealias", "var", "weak", "where", "while",
                   "unowned", "convenience", "required", "dynamic", "indirect", "consuming", "borrowing", "sending"],
        lineComments: ["//"], blockComment: ("/*", "*/"), quotes: [0x22],
        multiLineStrings: [MultiLineString(delimiter: "\"\"\"")])
    static let javascript = DiffSyntaxLanguage(
        name: "javascript",
        keywords: ["abstract", "as", "async", "await", "break", "case", "catch", "class", "const", "constructor",
                   "continue", "debugger", "declare", "default", "delete", "do", "else", "enum", "export", "extends",
                   "false", "finally", "for", "from", "function", "get", "if", "implements", "import", "in",
                   "instanceof", "interface", "keyof", "let", "namespace", "new", "null", "of", "private", "protected",
                   "public", "readonly", "return", "set", "static", "super", "switch", "this", "throw", "true", "try",
                   "type", "typeof", "undefined", "var", "void", "while", "with", "yield", "satisfies"],
        lineComments: ["//"], blockComment: ("/*", "*/"), quotes: [0x22, 0x27],
        multiLineStrings: [MultiLineString(delimiter: "`")])
    static let go = DiffSyntaxLanguage(
        name: "go",
        keywords: ["break", "case", "chan", "const", "continue", "default", "defer", "else", "fallthrough", "false",
                   "for", "func", "go", "goto", "if", "import", "interface", "iota", "map", "nil", "package", "range",
                   "return", "select", "struct", "switch", "true", "type", "var"],
        lineComments: ["//"], blockComment: ("/*", "*/"), quotes: [0x22, 0x27],
        multiLineStrings: [MultiLineString(delimiter: "`", escapes: false)])
    static let python = DiffSyntaxLanguage(
        name: "python",
        keywords: ["False", "None", "True", "and", "as", "assert", "async", "await", "break", "class", "continue",
                   "def", "del", "elif", "else", "except", "finally", "for", "from", "global", "if", "import", "in",
                   "is", "lambda", "nonlocal", "not", "or", "pass", "raise", "return", "self", "try", "while", "with",
                   "yield", "match", "case"],
        lineComments: ["#"],
        multiLineStrings: [MultiLineString(delimiter: "\"\"\""), MultiLineString(delimiter: "'''")])
    static let cFamily = DiffSyntaxLanguage(
        name: "c",
        keywords: ["auto", "break", "case", "char", "class", "const", "continue", "default", "do", "double", "else",
                   "enum", "extern", "false", "final", "float", "for", "fn", "fun", "goto", "if", "impl", "import",
                   "int", "let", "long", "match", "mut", "namespace", "new", "null", "nullptr", "package", "private",
                   "protected", "pub", "public", "return", "self", "short", "signed", "sizeof", "static", "struct",
                   "super", "switch", "this", "throw", "trait", "true", "try", "typedef", "union", "unsigned", "use",
                   "using", "val", "var", "virtual", "void", "volatile", "while", "@interface", "@implementation", "@end"],
        lineComments: ["//"], blockComment: ("/*", "*/"))
    static let shell = DiffSyntaxLanguage(
        name: "shell",
        keywords: ["case", "do", "done", "elif", "else", "esac", "export", "fi", "for", "function", "if", "in",
                   "local", "return", "then", "until", "while", "FROM", "RUN", "COPY", "ADD", "CMD", "ENTRYPOINT", "ENV",
                   "WORKDIR", "ARG", "EXPOSE", "LABEL", "USER", "VOLUME"],
        lineComments: ["#"], capitalizedTypes: false)
    static let json = DiffSyntaxLanguage(name: "json", flavor: .json, keywords: ["true", "false", "null"],
                                         lineComments: ["//"], quotes: [0x22], capitalizedTypes: false)
    static let yaml = DiffSyntaxLanguage(name: "yaml", flavor: .yaml,
                                         keywords: ["true", "false", "null", "yes", "no", "on", "off", "~"],
                                         lineComments: ["#"], capitalizedTypes: false)
    static let markdown = DiffSyntaxLanguage(name: "markdown", flavor: .markdown, quotes: [], capitalizedTypes: false)
}

nonisolated enum DiffSyntaxHighlighter {
    /// 扫一行（从普通状态开始）。
    static func tokens(_ text: String, language: DiffSyntaxLanguage) -> [DiffSyntaxToken] {
        var state = DiffSyntaxState.normal
        return tokens(text, language: language, state: &state)
    }

    /// 扫一行：从 `state`（行首状态）开始，扫完把 `state` 改成行尾状态。
    static func tokens(_ text: String, language: DiffSyntaxLanguage, state: inout DiffSyntaxState) -> [DiffSyntaxToken] {
        let units = Array(text.utf16)
        var tokens: [DiffSyntaxToken] = []
        scan(units, language: language, state: &state, tokens: &tokens, collect: true)
        return tokens
    }

    /// 只推状态：行首 `state` 的这一行扫完后处于什么状态（不收集 token、不查关键字）。
    static func endState(of text: String, language: DiffSyntaxLanguage, from state: DiffSyntaxState) -> DiffSyntaxState {
        guard language.carriesState else { return .normal }
        if state == .normal, !language.containsStateMarker(text) { return .normal }
        var state = state
        var tokens: [DiffSyntaxToken] = []
        scan(Array(text.utf16), language: language, state: &state, tokens: &tokens, collect: false)
        return state
    }

    private static func scan(_ units: [UInt16], language: DiffSyntaxLanguage, state: inout DiffSyntaxState,
                             tokens: inout [DiffSyntaxToken], collect: Bool) {
        if language.flavor == .markdown {
            markdown(units, state: &state, tokens: &tokens, collect: collect)
            return
        }
        let count = units.count
        func emit(_ start: Int, _ end: Int, _ kind: DiffSyntaxKind) {
            if collect, end > start { tokens.append(DiffSyntaxToken(range: NSRange(location: start, length: end - start), kind: kind)) }
        }
        var index = 0
        if state == .fence { state = .normal }  // 只有 Markdown 用，别的语言当普通
        // 接上一行没收尾的块注释 / 跨行字符串。
        if state == .blockComment {
            guard let block = language.blockCommentUnits else { state = .normal; return }
            guard let end = find(block.end, units, from: 0) else {
                emit(0, count, .comment)
                return
            }
            emit(0, end + block.end.count, .comment)
            index = end + block.end.count
            state = .normal
        } else if let which = state.stringIndex {
            guard which < language.multiLineUnits.count else { state = .normal; return }
            let delimiter = language.multiLineUnits[which]
            guard let end = closing(delimiter, units, from: 0, escapes: language.multiLineStrings[which].escapes) else {
                emit(0, count, .string)
                return
            }
            emit(0, end, .string)
            index = end
            state = .normal
        }
        guard index < count else { return }
        // YAML：行首（缩进 / 列表符之后）的 `key:` 当类型名上色。
        if language.flavor == .yaml, index == 0, let key = yamlKey(units) {
            emit(key.location, key.location + key.length, .type)
            index = key.location + key.length
        }
        scanning: while index < count {
            let unit = units[index]
            for comment in language.lineCommentUnits where matches(comment, units, at: index) {
                // `#` 只在行首或空白后才是注释（YAML / shell 的 `a#b`、URL 的 `#` 不是）。
                if comment != [0x23] || index == 0 || isSpace(units[index - 1]) {
                    emit(index, count, .comment)
                    break scanning
                }
            }
            if let block = language.blockCommentUnits, matches(block.start, units, at: index) {
                guard let end = find(block.end, units, from: index + block.start.count) else {
                    emit(index, count, .comment)
                    state = .blockComment
                    return
                }
                emit(index, end + block.end.count, .comment)
                index = end + block.end.count
                continue
            }
            if let which = language.multiLineUnits.firstIndex(where: { matches($0, units, at: index) }) {
                let delimiter = language.multiLineUnits[which]
                guard let end = closing(delimiter, units, from: index + delimiter.count,
                                        escapes: language.multiLineStrings[which].escapes)
                else {
                    emit(index, count, .string)
                    state = .string(which)
                    return
                }
                emit(index, end, .string)
                index = end
                continue
            }
            if language.quotes.contains(unit) {
                var end = index + 1
                while end < count, units[end] != unit {
                    end += units[end] == 0x5C ? 2 : 1  // 反斜杠转义
                }
                end = min(end + 1, count)
                var kind = DiffSyntaxKind.string
                if collect, language.flavor == .json, nextNonSpace(units, from: end) == 0x3A { kind = .type }  // "key":
                emit(index, end, kind)
                index = end
                continue
            }
            guard collect else {
                index += 1
                continue
            }
            if isDigit(unit), index == 0 || !isIdentifier(units[index - 1]) {
                var end = index + 1
                while end < count, isIdentifier(units[end]) || units[end] == 0x2E { end += 1 }
                emit(index, end, .number)
                index = end
                continue
            }
            if isIdentifierStart(unit) {
                var end = index + 1
                while end < count, isIdentifier(units[end]) { end += 1 }
                let word = String(utf16CodeUnits: Array(units[index..<end]), count: end - index)
                if language.keywords.contains(word) {
                    emit(index, end, .keyword)
                } else if language.capitalizedTypes, isUpper(unit) {
                    emit(index, end, .type)
                }
                index = end
                continue
            }
            index += 1
        }
    }

    // MARK: Markdown：标题整行、行内代码、列表 / 引用符号、``` / ~~~ 代码块（跨行，整块当字符串）。

    private static func markdown(_ units: [UInt16], state: inout DiffSyntaxState, tokens: inout [DiffSyntaxToken], collect: Bool) {
        func emit(_ start: Int, _ end: Int, _ kind: DiffSyntaxKind) {
            if collect, end > start { tokens.append(DiffSyntaxToken(range: NSRange(location: start, length: end - start), kind: kind)) }
        }
        var start = 0
        while start < units.count, isSpace(units[start]) { start += 1 }
        let isFence = start <= 3 && start + 3 <= units.count
            && (units[start..<start + 3].allSatisfy { $0 == 0x60 } || units[start..<start + 3].allSatisfy { $0 == 0x7E })
        if state == .fence {
            emit(0, units.count, .string)
            if isFence { state = .normal }
            return
        }
        state = .normal
        if isFence {
            emit(start, units.count, .string)
            state = .fence
            return
        }
        guard collect, start < units.count else { return }
        if units[start] == 0x23 {  // # 标题
            emit(start, units.count, .keyword)
            return
        }
        if units[start] == 0x3E || ((units[start] == 0x2D || units[start] == 0x2A || units[start] == 0x2B)
                                    && start + 1 < units.count && units[start + 1] == 0x20) {
            emit(start, start + 1, .number)
        }
        var index = start
        while index < units.count {
            if units[index] == 0x60 {  // `code`
                var end = index + 1
                while end < units.count, units[end] != 0x60 { end += 1 }
                end = min(end + 1, units.count)
                emit(index, end, .string)
                index = end
            } else {
                index += 1
            }
        }
    }

    // MARK: 字符类

    private static func yamlKey(_ units: [UInt16]) -> NSRange? {
        var start = 0
        while start < units.count, isSpace(units[start]) || units[start] == 0x2D { start += 1 }
        guard start < units.count, units[start] != 0x23 else { return nil }
        var end = start
        while end < units.count, units[end] != 0x3A, units[end] != 0x23 {
            if units[end] == 0x22 || units[end] == 0x27 { return nil }
            end += 1
        }
        guard end < units.count, units[end] == 0x3A, end > start,
              end + 1 == units.count || isSpace(units[end + 1])
        else { return nil }
        return NSRange(location: start, length: end - start)
    }

    private static func matches(_ marker: [UInt16], _ units: [UInt16], at index: Int) -> Bool {
        guard let first = marker.first, units[index] == first, index + marker.count <= units.count else { return false }
        for offset in 1..<marker.count where units[index + offset] != marker[offset] { return false }
        return true
    }

    private static func find(_ marker: [UInt16], _ units: [UInt16], from start: Int) -> Int? {
        var index = start
        while index < units.count {
            if matches(marker, units, at: index) { return index }
            index += 1
        }
        return nil
    }

    /// 跨行字符串的收尾：从 `start` 起找定界符（可转义时跳过反斜杠后的字符），返回定界符**之后**的位置。
    private static func closing(_ delimiter: [UInt16], _ units: [UInt16], from start: Int, escapes: Bool) -> Int? {
        var index = start
        while index < units.count {
            if escapes, units[index] == 0x5C {
                index += 2
                continue
            }
            if matches(delimiter, units, at: index) { return index + delimiter.count }
            index += 1
        }
        return nil
    }

    private static func nextNonSpace(_ units: [UInt16], from start: Int) -> UInt16? {
        var index = start
        while index < units.count, isSpace(units[index]) { index += 1 }
        return index < units.count ? units[index] : nil
    }

    private static func isSpace(_ unit: UInt16) -> Bool { unit == 0x20 || unit == 0x09 }
    private static func isDigit(_ unit: UInt16) -> Bool { unit >= 0x30 && unit <= 0x39 }
    private static func isUpper(_ unit: UInt16) -> Bool { unit >= 0x41 && unit <= 0x5A }
    private static func isIdentifierStart(_ unit: UInt16) -> Bool {
        (unit >= 0x41 && unit <= 0x5A) || (unit >= 0x61 && unit <= 0x7A) || unit == 0x5F || unit == 0x24 || unit == 0x40
    }
    private static func isIdentifier(_ unit: UInt16) -> Bool { isIdentifierStart(unit) || isDigit(unit) }
}
