import Foundation

/// Markdown 的块级结构（PR 正文、评论用）：标题、段落、列表、围栏代码、引用、表格、分隔线。
///
/// 只做块级切分，纯值、可单测；行内语法（加粗、行内代码、链接）交给 `AttributedString(markdown:)`，
/// 见 `MarkdownView`。按 GitHub 评论的习惯：段落里的单个换行保留成换行，HTML 注释（PR 模板里的提示）去掉。
/// 不支持的写法（缩进代码块、脚注、HTML 块）按普通段落显示原文，不丢内容。
nonisolated struct MarkdownDocument: Equatable, Sendable {
    enum Block: Equatable, Sendable {
        case heading(level: Int, text: String)
        case paragraph(String)
        case list([ListItem])
        case code(language: String?, text: String)
        case quote([Block])
        case table(header: [String], rows: [[String]])
        case rule
    }

    struct ListItem: Equatable, Sendable {
        enum Marker: Equatable, Sendable {
            case bullet
            case ordered(Int)
            case task(done: Bool)
        }

        var marker: Marker
        /// 嵌套层级，顶层为 0。
        var level: Int
        var text: String
        /// 任务项（`- [ ]` / `- [x]`）在全文所有任务项里的序号（从 0 起，引用里的也算）；不是任务项为 nil。
        /// 勾选框据此找回原文里的那一项（`MarkdownTaskToggle`）。
        var taskIndex: Int?

        init(marker: Marker, level: Int, text: String, taskIndex: Int? = nil) {
            self.marker = marker
            self.level = level
            self.text = text
            self.taskIndex = taskIndex
        }
    }

    /// 全文里的一个任务项：在原文第几行（从 0 起，`\r\n` / `\r` / `\n` 都算一个换行）、勾没勾、去掉标记后的文字。
    struct TaskItem: Equatable, Sendable {
        var line: Int
        var done: Bool
        var text: String
    }

    var blocks: [Block]
    /// 全部任务项，按原文先后（下标就是 `ListItem.taskIndex`）。围栏代码里的不算。
    private(set) var tasks: [TaskItem] = []

    init(_ markdown: String) {
        let normalized = markdown.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false).enumerated()
            .map { SourceLine(number: $0.offset, text: String($0.element)) }
        var tasks: [TaskItem] = []
        blocks = Self.parse(lines, depth: 0, tasks: &tasks)
        self.tasks = tasks
    }

    var isEmpty: Bool { blocks.isEmpty }

    /// 原文的一行和它的行号（引用里去掉 `>` 之后仍带着原来的行号）。
    private struct SourceLine {
        var number: Int
        var text: String
    }

    // MARK: - 解析

    private static let maxQuoteDepth = 8

    private static func parse(_ rawLines: [SourceLine], depth: Int, tasks: inout [TaskItem]) -> [Block] {
        var blocks: [Block] = []
        var paragraph: [String] = []
        var items: [ListItem] = []
        /// 当前列表各层级的缩进宽度。
        var indents: [Int] = []
        var inComment = false
        var index = 0

        func flushParagraph() {
            guard !paragraph.isEmpty else { return }
            blocks.append(.paragraph(paragraph.joined(separator: "\n")))
            paragraph = []
        }
        func flushList() {
            guard !items.isEmpty else { return }
            blocks.append(.list(items))
            items = []
            indents = []
        }
        func flush() {
            flushParagraph()
            flushList()
        }

        while index < rawLines.count {
            let source = rawLines[index]
            let raw = source.text

            // 围栏代码：原样收到闭合围栏（或文末），里面不做任何解释。
            if !inComment, let fence = Fence(raw) {
                flush()
                var code: [String] = []
                index += 1
                while index < rawLines.count, !fence.isClosed(by: rawLines[index].text) {
                    code.append(fence.strippingIndent(rawLines[index].text))
                    index += 1
                }
                index += 1
                blocks.append(.code(language: fence.language, text: code.joined(separator: "\n")))
                continue
            }

            let hadComment = inComment || raw.contains("<!--")
            let line = strippingComments(raw, inComment: &inComment)
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            index += 1

            if trimmed.isEmpty {
                // 整行都是注释：当它不存在，不打断段落和列表。
                if hadComment, !raw.trimmingCharacters(in: .whitespaces).isEmpty { continue }
                flushParagraph()
                // 列表项之间的空行不结束列表；后面不是列表项（也不是缩进的续行）才结束。
                if !items.isEmpty {
                    let next = rawLines[index...].first { !$0.text.trimmingCharacters(in: .whitespaces).isEmpty }?.text
                    let continues = next.map { listItem($0) != nil || leadingWidth($0) >= 2 } ?? false
                    if !continues { flushList() }
                }
                continue
            }

            if let heading = heading(trimmed) {
                flush()
                blocks.append(heading)
                continue
            }

            // Setext 标题：段落下面一行 `===` / `---`。
            if !paragraph.isEmpty, items.isEmpty, let level = setextLevel(trimmed) {
                let text = paragraph.joined(separator: " ")
                paragraph = []
                blocks.append(.heading(level: level, text: text))
                continue
            }

            if isRule(trimmed) {
                flush()
                blocks.append(.rule)
                continue
            }

            if trimmed.hasPrefix(">"), depth < maxQuoteDepth {
                flush()
                var quoted = [SourceLine(number: source.number, text: unquoted(trimmed))]
                while index < rawLines.count {
                    let next = rawLines[index].text.trimmingCharacters(in: .whitespaces)
                    guard next.hasPrefix(">") else { break }
                    quoted.append(SourceLine(number: rawLines[index].number, text: unquoted(next)))
                    index += 1
                }
                blocks.append(.quote(parse(quoted, depth: depth + 1, tasks: &tasks)))
                continue
            }

            if let (width, marker, text) = listItem(line), paragraph.isEmpty || interruptsParagraph(marker) {
                flushParagraph()
                while let last = indents.last, last > width { indents.removeLast() }
                if indents.isEmpty || width >= (indents.last ?? 0) + 2 { indents.append(width) }
                var item = ListItem(marker: marker, level: indents.count - 1, text: text)
                if case .task(let done) = marker {
                    item.taskIndex = tasks.count
                    tasks.append(TaskItem(line: source.number, done: done, text: text))
                }
                items.append(item)
                continue
            }

            // 表格：表头行 + 分隔行（`| --- | :-: |`）。
            if paragraph.isEmpty, items.isEmpty, trimmed.contains("|"), index < rawLines.count,
               isTableDelimiter(rawLines[index].text) {
                let header = tableCells(trimmed)
                index += 1
                var rows: [[String]] = []
                while index < rawLines.count {
                    let row = rawLines[index].text.trimmingCharacters(in: .whitespaces)
                    guard !row.isEmpty, row.contains("|") else { break }
                    var cells = Array(tableCells(row).prefix(header.count))
                    cells += Array(repeating: "", count: header.count - cells.count)
                    rows.append(cells)
                    index += 1
                }
                blocks.append(.table(header: header, rows: rows))
                continue
            }

            // 列表项的续行接在上一项后面；否则是段落的一行。
            if !items.isEmpty, paragraph.isEmpty {
                items[items.count - 1].text += "\n" + hardBreakStripped(trimmed)
            } else {
                paragraph.append(hardBreakStripped(trimmed))
            }
        }
        flush()
        return blocks
    }

    // MARK: - 行级判断

    /// 去掉一行里的 HTML 注释；注释可以跨行，`inComment` 带着状态往下走。
    private static func strippingComments(_ line: String, inComment: inout Bool) -> String {
        guard inComment || line.contains("<!--") else { return line }
        var result = ""
        var rest = Substring(line)
        while !rest.isEmpty {
            if inComment {
                guard let end = rest.range(of: "-->") else { return result }
                rest = rest[end.upperBound...]
                inComment = false
            } else if let start = rest.range(of: "<!--") {
                result += rest[..<start.lowerBound]
                rest = rest[start.upperBound...]
                inComment = true
            } else {
                result += rest
                break
            }
        }
        return result
    }

    /// 行首空白的宽度（制表符算 4）。
    private static func leadingWidth(_ line: String) -> Int {
        var width = 0
        for character in line {
            if character == " " { width += 1 } else if character == "\t" { width += 4 } else { break }
        }
        return width
    }

    /// ATX 标题：1~6 个 `#` 后面跟空格（或行尾）；行尾的闭合 `#` 去掉。
    private static func heading(_ trimmed: String) -> Block? {
        let hashes = trimmed.prefix { $0 == "#" }.count
        guard (1...6).contains(hashes) else { return nil }
        let rest = trimmed.dropFirst(hashes)
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        if let closing = text.range(of: #"\s+#+$"#, options: .regularExpression) {
            text.removeSubrange(closing)
        } else if text.allSatisfy({ $0 == "#" }) {
            text = ""
        }
        return .heading(level: hashes, text: text)
    }

    private static func setextLevel(_ trimmed: String) -> Int? {
        if trimmed.allSatisfy({ $0 == "=" }) { return 1 }
        if trimmed.count >= 2, trimmed.allSatisfy({ $0 == "-" }) { return 2 }
        return nil
    }

    /// 分隔线：三个以上同一种 `-` / `*` / `_`，中间可以有空格。
    private static func isRule(_ trimmed: String) -> Bool {
        let marks = trimmed.filter { $0 != " " && $0 != "\t" }
        guard marks.count >= 3, let first = marks.first, "-*_".contains(first) else { return false }
        return marks.allSatisfy { $0 == first }
    }

    private static func unquoted(_ trimmed: String) -> String {
        let rest = trimmed.dropFirst()
        return String(rest.first == " " ? rest.dropFirst() : rest)
    }

    /// 列表项：`- ` / `* ` / `+ ` / `1. ` / `1) `，返回（缩进宽度，标记，正文）。`- [ ]` / `- [x]` 是任务项。
    private static func listItem(_ line: String) -> (width: Int, marker: ListItem.Marker, text: String)? {
        let width = leadingWidth(line)
        let body = line.drop { $0 == " " || $0 == "\t" }
        var marker: ListItem.Marker
        var rest: Substring
        if let first = body.first, "-*+".contains(first) {
            marker = .bullet
            rest = body.dropFirst()
        } else {
            let digits = body.prefix { $0.isASCII && $0.isNumber }
            guard !digits.isEmpty, digits.count <= 9, let number = Int(digits) else { return nil }
            rest = body.dropFirst(digits.count)
            guard rest.first == "." || rest.first == ")" else { return nil }
            rest = rest.dropFirst()
            marker = .ordered(number)
        }
        // 标记后面必须有空白；只有标记的空项也算。
        guard rest.isEmpty || rest.first == " " || rest.first == "\t" else { return nil }
        var text = rest.trimmingCharacters(in: .whitespaces)
        if marker == .bullet {
            for (prefix, done) in [("[ ]", false), ("[x]", true), ("[X]", true)] where text.hasPrefix(prefix) {
                let after = text.dropFirst(prefix.count)
                guard after.isEmpty || after.first == " " else { continue }
                marker = .task(done: done)
                text = after.trimmingCharacters(in: .whitespaces)
                break
            }
        }
        return (width, marker, hardBreakStripped(text))
    }

    /// 紧跟在段落后面的行要不要当成列表项：无序项和从 1 开始的有序项才打断段落
    /// （「2024. 发布」这种句子不会被当成列表）。
    private static func interruptsParagraph(_ marker: ListItem.Marker) -> Bool {
        if case .ordered(let number) = marker { return number == 1 }
        return true
    }

    private static func isTableDelimiter(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("|"), trimmed.contains("-") else { return false }
        let cells = tableCells(trimmed)
        return !cells.isEmpty && cells.allSatisfy { cell in
            let dashes = cell.trimmingCharacters(in: CharacterSet(charactersIn: ":"))
            return !dashes.isEmpty && dashes.allSatisfy { $0 == "-" }
        }
    }

    /// 按没转义的 `|` 切单元格；行首行尾的 `|` 不算一格。
    private static func tableCells(_ trimmed: String) -> [String] {
        var cells: [String] = []
        var current = ""
        var escaped = false
        for character in trimmed {
            if escaped {
                current.append(character == "|" ? "|" : "\\\(character)")
                escaped = false
            } else if character == "\\" {
                escaped = true
            } else if character == "|" {
                cells.append(current)
                current = ""
            } else {
                current.append(character)
            }
        }
        if escaped { current.append("\\") }
        cells.append(current)
        if trimmed.hasPrefix("|") { cells.removeFirst() }
        if trimmed.hasSuffix("|"), !trimmed.hasSuffix("\\|"), !cells.isEmpty { cells.removeLast() }
        return cells.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// 行尾表示硬换行的反斜杠去掉（行本来就各占一行）。
    private static func hardBreakStripped(_ text: String) -> String {
        text.hasSuffix("\\") && !text.hasSuffix("\\\\") ? String(text.dropLast()) : text
    }

    /// 围栏代码的开头：三个以上 `` ` `` 或 `~`，后面可以跟语言。
    private struct Fence {
        let marker: Character
        let length: Int
        let indent: Int
        let language: String?

        init?(_ line: String) {
            let indent = MarkdownDocument.leadingWidth(line)
            let body = line.drop { $0 == " " || $0 == "\t" }
            guard let marker = body.first, marker == "`" || marker == "~" else { return nil }
            let length = body.prefix { $0 == marker }.count
            guard length >= 3 else { return nil }
            let info = body.dropFirst(length).trimmingCharacters(in: .whitespaces)
            // `` ``` `` 开头但同一行又出现反引号的是行内代码，不是围栏。
            guard marker != "`" || !info.contains("`") else { return nil }
            self.marker = marker
            self.length = length
            self.indent = indent
            language = info.split(separator: " ").first.map(String.init)
        }

        func isClosed(by line: String) -> Bool {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            return trimmed.count >= length && trimmed.allSatisfy { $0 == marker }
        }

        /// 围栏本身缩进了（列表项里的代码块）：正文去掉同样多的缩进。
        func strippingIndent(_ line: String) -> String {
            var remaining = indent
            var result = Substring(line)
            while remaining > 0, let first = result.first, first == " " || first == "\t" {
                remaining -= first == "\t" ? 4 : 1
                result = result.dropFirst()
            }
            return String(result)
        }
    }
}

/// 行内 HTML 标签的处理：评论里常见的排版标签不当正文显示；看着像标签、其实是正文的（`Array<Int>`）原样保留。
nonisolated enum MarkdownInlineHTML {
    private static let layoutTags: Set<String> = [
        "a", "b", "blockquote", "center", "code", "dd", "del", "details", "div", "dl", "dt", "em", "font", "h1", "h2",
        "h3", "h4", "h5", "h6", "hr", "i", "img", "ins", "kbd", "li", "ol", "p", "picture", "pre", "s", "samp", "small",
        "source", "span", "strike", "strong", "sub", "summary", "sup", "table", "tbody", "td", "th", "thead", "tr", "u",
        "ul", "video",
    ]

    /// 标签该换成什么：`<br>`、`</p>`、`</summary>` 换行，其它排版标签和注释去掉（空串）；不认识的返回 nil（保留原文）。
    static func replacement(for raw: String) -> String? {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if text.hasPrefix("<!--") { return "" }
        guard text.hasPrefix("<"), text.hasSuffix(">") else { return nil }
        var inner = text.dropFirst().dropLast()
        let closing = inner.hasPrefix("/")
        if closing { inner = inner.dropFirst() }
        let name = String(inner.prefix { $0.isLetter || $0.isNumber })
        if name == "br" { return "\n" }
        guard layoutTags.contains(name) else { return nil }
        return closing && (name == "p" || name == "summary" || name == "div") ? "\n" : ""
    }
}
