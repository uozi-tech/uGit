import Foundation

/// diff 正文交给 VoiceOver 的文本：一行统一行一行文字（增删行带 `+` / `-` 前缀，同复制出来的样子；折叠行读它的说明），
/// 按 UTF-16 偏移记每行起点，供文本区的「第几行 / 第几个字符」类属性换算。纯值、可单测；视图按版式惰性建一份。
nonisolated struct DiffAccessibilityText: Equatable {
    /// 每行的文字（不含换行符）。
    let lines: [String]
    /// 全文（行间用换行连接）。
    let string: String
    /// `lines.count + 1` 个起点：第 i 行从 `starts[i]` 起，换行符算在本行里；最后一个是总长度。
    private let starts: [Int]

    init(lines: [String]) {
        self.lines = lines
        var starts = [0]
        starts.reserveCapacity(lines.count + 1)
        var offset = 0
        for (index, line) in lines.enumerated() {
            offset += line.utf16.count + (index < lines.count - 1 ? 1 : 0)
            starts.append(offset)
        }
        self.starts = starts
        string = lines.joined(separator: "\n")
    }

    /// 按版式建：`gapText` 给折叠行的说明（「⋯ 隐藏 N 行」）。
    init(layout: DiffLayout, gapText: (Int) -> String) {
        var lines: [String] = []
        lines.reserveCapacity(layout.rowCount)
        for index in 0..<layout.rowCount {
            let row = layout.rows[index]
            switch row.kind {
            case .gap: lines.append(gapText(Int(row.hunk)))
            case .hunkHeader: lines.append(layout.text(at: index))
            case .context, .expanded: lines.append(" " + layout.text(at: index))
            case .added: lines.append("+" + layout.text(at: index))
            case .removed: lines.append("-" + layout.text(at: index))
            }
        }
        self.init(lines: lines)
    }

    var length: Int { starts.last ?? 0 }

    /// 字符偏移落在第几行（越界夹到首尾行；没有行时为 nil）。
    func line(forIndex index: Int) -> Int? {
        guard !lines.isEmpty else { return nil }
        if index <= 0 { return 0 }
        if index >= length { return lines.count - 1 }
        // 第一个起点大于 index 的位置减一。
        var low = 0, high = lines.count
        while low < high {
            let mid = (low + high) / 2
            if starts[mid + 1] <= index { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// 第 `line` 行（含行尾换行符）的范围；越界为 nil。
    func range(forLine line: Int) -> NSRange? {
        guard line >= 0, line < lines.count else { return nil }
        return NSRange(location: starts[line], length: starts[line + 1] - starts[line])
    }

    /// 一段行 `[first, last]` 覆盖的范围（夹进有效行）。
    func range(forLines first: Int, through last: Int) -> NSRange? {
        guard !lines.isEmpty else { return nil }
        let lower = min(max(first, 0), lines.count - 1)
        let upper = min(max(last, lower), lines.count - 1)
        return NSRange(location: starts[lower], length: starts[upper + 1] - starts[lower])
    }

    /// 范围里的文字（先夹进全文长度，`NSNotFound` 当空）。
    func substring(in range: NSRange) -> String {
        guard range.location != NSNotFound, range.location < length else { return "" }
        let lower = max(range.location, 0)
        let upper = min(lower + max(range.length, 0), length)
        let utf16 = string.utf16
        guard let start = utf16.index(utf16.startIndex, offsetBy: lower, limitedBy: utf16.endIndex),
              let end = utf16.index(utf16.startIndex, offsetBy: upper, limitedBy: utf16.endIndex) else { return "" }
        return String(string[start..<end])
    }
}
