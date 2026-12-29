import Foundation

/// 评论框工具条的 Markdown 格式化（加粗、标题、列表……）。纯函数，可单测。
///
/// 位置一律用 UTF-16 偏移（和 AppKit 文本视图一致），界面层负责和 `String.Index` 互换。
/// 规则跟 GitHub 网页的评论框一致：
/// - 行内样式（加粗 / 斜体 / 行内代码）包住选区；选区外面正好是同一对标记时去掉（再点一次撤销）；
///   没选东西时插入一对标记、光标放中间。
/// - 选区跨多行时「代码」用围栏代码块。
/// - 行首样式（标题 / 引用 / 列表 / 任务）作用于选区涉及的每一行；这些行都已经有该前缀时去掉。
/// - 链接把选中文字放进 `[]`，选中 `url` 方便直接粘贴。
nonisolated enum MarkdownFormatting {
    enum Action: String, CaseIterable, Sendable {
        case heading, bold, italic, quote, code, link, orderedList, bulletList, taskList
    }

    struct Edit: Equatable, Sendable {
        var text: String
        /// 改完后的选区（UTF-16 偏移）。
        var selection: Range<Int>
    }

    static func apply(_ action: Action, to text: String, selection: Range<Int>) -> Edit {
        let source = text as NSString
        let lower = min(max(selection.lowerBound, 0), source.length)
        let upper = min(max(selection.upperBound, lower), source.length)
        let range = lower..<upper
        switch action {
        case .bold: return wrap(source, range, marker: "**")
        case .italic: return wrap(source, range, marker: "_")
        case .code:
            let selected = source.substring(with: NSRange(location: range.lowerBound, length: range.count))
            return selected.contains("\n") ? fence(source, range) : wrap(source, range, marker: "`")
        case .link: return link(source, range)
        case .heading: return prefixLines(source, range) { _ in "### " }
        case .quote: return prefixLines(source, range) { _ in "> " }
        case .bulletList: return prefixLines(source, range) { _ in "- " }
        case .taskList: return prefixLines(source, range) { _ in "- [ ] " }
        case .orderedList: return prefixLines(source, range) { "\($0 + 1). " }
        }
    }

    // MARK: - 行内

    private static func wrap(_ source: NSString, _ range: Range<Int>, marker: String) -> Edit {
        let length = (marker as NSString).length
        // 选区外面正好是这对标记：去掉。
        if range.lowerBound >= length, range.upperBound + length <= source.length,
           source.substring(with: NSRange(location: range.lowerBound - length, length: length)) == marker,
           source.substring(with: NSRange(location: range.upperBound, length: length)) == marker {
            let outer = NSRange(location: range.lowerBound - length, length: range.count + 2 * length)
            let inner = source.substring(with: NSRange(location: range.lowerBound, length: range.count))
            let text = source.replacingCharacters(in: outer, with: inner)
            return Edit(text: text, selection: (range.lowerBound - length)..<(range.upperBound - length))
        }
        let inner = source.substring(with: NSRange(location: range.lowerBound, length: range.count))
        let text = source.replacingCharacters(in: nsRange(range), with: marker + inner + marker)
        return Edit(text: text, selection: (range.lowerBound + length)..<(range.upperBound + length))
    }

    private static func fence(_ source: NSString, _ range: Range<Int>) -> Edit {
        let inner = source.substring(with: nsRange(range))
        // 围栏要单独成行：前面不在行首就先换行。
        let leading = range.lowerBound > 0 && source.character(at: range.lowerBound - 1) != 0x0A ? "\n" : ""
        let trailingNewline = inner.hasSuffix("\n") ? "" : "\n"
        let opening = leading + "```\n"
        let replacement = opening + inner + trailingNewline + "```"
        let text = source.replacingCharacters(in: nsRange(range), with: replacement)
        let start = range.lowerBound + (opening as NSString).length
        return Edit(text: text, selection: start..<(start + range.count))
    }

    private static func link(_ source: NSString, _ range: Range<Int>) -> Edit {
        let inner = source.substring(with: nsRange(range))
        let text = source.replacingCharacters(in: nsRange(range), with: "[\(inner)](url)")
        if range.isEmpty {
            // 没选文字：光标进 `[]` 先写链接文字。
            return Edit(text: text, selection: (range.lowerBound + 1)..<(range.lowerBound + 1))
        }
        let urlStart = range.lowerBound + 1 + range.count + 2
        return Edit(text: text, selection: urlStart..<(urlStart + 3))
    }

    // MARK: - 行首

    private static func prefixLines(_ source: NSString, _ range: Range<Int>, prefix: (Int) -> String) -> Edit {
        // 选区涉及的整行；选区正好停在下一行行首时那一行不算。
        var end = range.upperBound
        if end > range.lowerBound, end > 0, source.character(at: end - 1) == 0x0A { end -= 1 }
        let lines = source.lineRange(for: NSRange(location: range.lowerBound, length: end - range.lowerBound))
        var block = source.substring(with: lines)
        let hadNewline = block.hasSuffix("\n")
        if hadNewline { block.removeLast() }
        let rows = block.components(separatedBy: "\n")

        let removing = rows.enumerated().allSatisfy { index, row in row.hasPrefix(prefix(index)) }
        var cursorShift = 0   // 第一行前缀长度变化（光标落在第一行时跟着移）
        var totalShift = 0
        let rewritten = rows.enumerated().map { index, row -> String in
            let marker = prefix(index)
            let delta = (marker as NSString).length * (removing ? -1 : 1)
            if index == 0 { cursorShift = delta }
            totalShift += delta
            return removing ? String(row.dropFirst(marker.count)) : marker + row
        }
        let replacement = rewritten.joined(separator: "\n") + (hadNewline ? "\n" : "")
        let text = source.replacingCharacters(in: lines, with: replacement)

        let newLower = max(lines.location, range.lowerBound + cursorShift)
        let newUpper = range.isEmpty ? newLower : max(newLower, range.upperBound + totalShift)
        return Edit(text: text, selection: newLower..<newUpper)
    }

    private static func nsRange(_ range: Range<Int>) -> NSRange {
        NSRange(location: range.lowerBound, length: range.count)
    }
}
