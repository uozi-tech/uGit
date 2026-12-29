import Foundation

/// 在 Markdown 原文里勾选 / 取消勾选第 n 个任务项（`- [ ]` ↔ `- [x]`）。纯函数，可单测。
///
/// 「第 n 个」和 `MarkdownDocument.tasks` 的下标一致：解析器记下每个任务项在原文的行号，这里只改那一行里
/// 标记后面的方括号，其余字节（换行符、缩进、引用的 `>`、别的行）原样保留。围栏代码里的不算任务项，
/// 引用里的照常算。
nonisolated enum MarkdownTaskToggle {
    /// 翻转第 `index` 个任务项；下标越界或那一行对不上（不该发生）时为 nil。
    static func toggling(_ markdown: String, taskIndex index: Int) -> String? {
        let tasks = MarkdownDocument(markdown).tasks
        guard tasks.indices.contains(index) else { return nil }
        return toggling(markdown, line: tasks[index].line)
    }

    /// 在最新正文里翻转「同一项」：任务项数量相同、这一项的文字和勾选状态都和看到时一样才改；否则 nil（正文已被别人改过）。
    /// `seen` 是用户点的时候界面上那份正文。
    static func toggling(latest: String, seen: String, taskIndex index: Int) -> String? {
        let before = MarkdownDocument(seen).tasks
        let now = MarkdownDocument(latest).tasks
        guard before.count == now.count, before.indices.contains(index), before[index] == comparable(now[index], line: before[index].line)
        else { return nil }
        return toggling(latest, line: now[index].line)
    }

    /// 行号可以变（上面多了一段说明），只比文字和勾选状态。
    private static func comparable(_ task: MarkdownDocument.TaskItem, line: Int) -> MarkdownDocument.TaskItem {
        var task = task
        task.line = line
        return task
    }

    /// 改原文第 `line` 行（从 0 起；`\r\n`、`\r`、`\n` 各算一个换行，和解析器一致）的任务标记。
    private static func toggling(_ markdown: String, line target: Int) -> String? {
        var line = 0
        var start = markdown.startIndex
        if target > 0 {
            // `\r\n` 在 Swift 里是一个字符，和单独的 `\r` / `\n` 一样各算一个换行。
            var found = false
            for index in markdown.indices where markdown[index].isNewline {
                line += 1
                if line == target {
                    start = markdown.index(after: index)
                    found = true
                    break
                }
            }
            guard found else { return nil }
        }
        let end = markdown[start...].firstIndex(where: \.isNewline) ?? markdown.endIndex
        guard let box = checkboxIndex(in: markdown[start..<end]) else { return nil }
        var result = markdown
        let replacement = markdown[box] == " " ? "x" : " "
        result.replaceSubrange(box...box, with: replacement)
        return result
    }

    /// 一行里任务框中间那个字符（空格或 x / X）的位置：行首空白、引用的 `>`、无序列表标记、空白，然后是 `[ ]` / `[x]`。
    private static func checkboxIndex(in line: Substring) -> String.Index? {
        var cursor = line.startIndex
        func skip(_ predicate: (Character) -> Bool) {
            while cursor < line.endIndex, predicate(line[cursor]) { cursor = line.index(after: cursor) }
        }
        skip { $0 == " " || $0 == "\t" || $0 == ">" }
        guard cursor < line.endIndex, "-*+".contains(line[cursor]) else { return nil }
        cursor = line.index(after: cursor)
        let afterMarker = cursor
        skip { $0 == " " || $0 == "\t" }
        guard cursor > afterMarker, line[cursor...].count >= 3, line[cursor] == "[" else { return nil }
        let box = line.index(after: cursor)
        guard " xX".contains(line[box]), line[line.index(after: box)] == "]" else { return nil }
        return box
    }
}
