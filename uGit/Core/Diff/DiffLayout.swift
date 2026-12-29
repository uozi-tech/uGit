import Foundation
import GitKit

/// diff 视图的版式模型：把一个 `GitFileDiff` 摊平成「行」，并给出行号位数、最长行的列数。
///
/// 纯值类型、可在后台构建、可单测。绘制层（`DiffDocumentView`）只读它：
/// - 每一行等高，`DiffGeometry` 负责「行号 ↔ y」；
/// - 行里只存 (种类, hunk 下标, 行下标) 三个整数，文本按需从 `file` 里取，10 万行也只占
///   1 MB 左右，不复制任何字符串；
/// - `maxColumns` 是最长行的显示列数（制表符按 `Options.tabWidth` 展开，默认 4 列；非 ASCII 字符按 2 列估算，宁宽勿窄），
///   决定横向滚动的文档宽度。
///
/// **展开上下文**（M6）：hunk 之间（以及第一个 hunk 之前、最后一个之后）没进 diff 的行叫「区段」
/// （`Region`）。区段里没展开的连续行折成一行 `.gap`（点它展开），展开了的行是 `.expanded`，文本取自
/// 补读的新侧全文 `source`（区段里的行两侧相同，`-w` 下只差空白，取新侧）。展开只加行，不动
/// `file.hunks`：按行暂存的 `GitDiffLineID` 与补丁生成完全不受影响。
nonisolated struct DiffLayout: Sendable {
    enum RowKind: UInt8, Sendable {
        case hunkHeader
        case context
        case added
        case removed
        /// 折叠着的一段上下文（`hunk` = `gaps` 下标）。
        case gap
        /// 展开出来的上下文（`hunk` = 区段下标，`line` = 新侧行号，从 1 起）。
        case expanded
    }

    struct Row: Sendable, Equatable {
        var kind: RowKind
        var hunk: Int32
        /// hunk 内的行下标；hunk 头行为 -1。`.gap` 为 -1，`.expanded` 是新侧行号。
        var line: Int32

        /// 属于某个 hunk 的行（头、上下文、增删），可按行暂存的那部分。
        var isHunkRow: Bool { kind.rawValue <= RowKind.removed.rawValue }
    }

    /// hunk 之间没进 diff 的那段行。新侧行号区间 `[lower, upper)`；`upper == nil` 表示「到文件末尾、
    /// 行数未知」（还没读过文件）。旧侧行号 = 新侧 + `oldOffset`。
    struct Region: Sendable, Equatable {
        var lower: Int
        var upper: Int?
        var oldOffset: Int
    }

    /// 一行 `.gap` 代表的隐藏行：区段 `region` 里新侧 `[lower, upper)`（`upper == nil` 同上）。
    struct Gap: Sendable, Equatable {
        var region: Int
        var lower: Int
        var upper: Int?
        /// 隐藏行数；未知时为 `nil`。
        var count: Int? { upper.map { $0 - lower } }
        /// 挨着上一个 hunk（可以「向下展开」）。
        var followsHunk: Bool
        /// 挨着下一个 hunk（可以「向上展开」）。
        var precedesHunk: Bool
    }

    /// 构建选项。默认（`DiffLayout(file:)`）不带区段：只读场景与旧测试保持原样。
    struct Options: Sendable, Equatable {
        /// 显示可展开的折叠区（需要能补读新侧全文）。
        var expandable = false
        /// 这份 diff 用的空白模式；非 `.none` 时按行暂存会被禁用（见 `lineStagingBlock`）。
        var whitespace: GitDiffWhitespace = .none
        /// 制表符宽度（设置 › Git › Diff「制表符宽度」，2 / 4 / 8）。
        var tabWidth = DiffLayout.tabWidth
    }

    /// 默认制表符宽度。
    static let tabWidth = 4
    /// 设置里能选的制表符宽度。
    static let tabWidthChoices = [2, 4, 8]

    /// 每次构建都换一个 id，绘制层据此判断是否换了文档。
    let id = UUID()
    let file: GitFileDiff
    let options: Options
    let rows: [Row]
    let regions: [Region]
    let gaps: [Gap]
    /// 补读的新侧全文（展开上下文时才有）。
    let source: DiffSourceLines?
    /// 已展开的新侧行号（跨重载保留，按行号记，不按行下标）。
    let revealed: IndexSet
    /// 每个 hunk 头所在的行下标。
    let hunkHeaderRows: [Int]
    let maxColumns: Int
    /// 旧 / 新行号的最大位数（至少 1）。
    let oldNumberDigits: Int
    let newNumberDigits: Int
    let addedCount: Int
    let removedCount: Int
    /// 语法高亮的行首状态表（跨行的块注释 / 字符串）；`nil` = 逐行从普通状态扫。换表不换 `id`（见 `withSyntax`）。
    var syntax: DiffSyntaxStates?

    init(file: GitFileDiff, options: Options = Options(), source: DiffSourceLines? = nil, revealed: IndexSet = IndexSet(),
         syntax: DiffSyntaxStates? = nil) {
        self.file = file
        self.options = options
        self.source = source
        self.revealed = revealed
        self.syntax = syntax
        let tabWidth = options.tabWidth
        let regions = options.expandable ? Self.regions(of: file.hunks, sourceLineCount: source?.count) : []
        self.regions = regions

        var rows: [Row] = []
        rows.reserveCapacity(file.hunks.reduce(0) { $0 + $1.lines.count + 2 } + revealed.count + 1)
        var gaps: [Gap] = []
        var hunkHeaderRows: [Int] = []
        hunkHeaderRows.reserveCapacity(file.hunks.count)
        var maxColumns = 0
        var maxOld = 0
        var maxNew = 0
        var added = 0
        var removed = 0

        func appendRegion(_ index: Int) {
            guard index < regions.count else { return }
            let region = regions[index]
            let followsHunk = index > 0
            let precedesHunk = index < file.hunks.count
            guard let upper = region.upper else {
                // 行数未知（尾部、还没读文件）：整段是一行折叠。
                gaps.append(Gap(region: index, lower: region.lower, upper: nil, followsHunk: followsHunk, precedesHunk: false))
                rows.append(Row(kind: .gap, hunk: Int32(gaps.count - 1), line: -1))
                return
            }
            guard region.lower < upper else { return }
            // 只走「已展开」的区间（IndexSet 的 rangeView），隐藏的整段一次折成一行，不逐行扫。
            let readable = max(region.lower, min(upper, (source?.count ?? 0) + 1))
            let shown = source == nil ? IndexSet() : revealed.intersection(IndexSet(integersIn: region.lower..<readable))
            var cursor = region.lower
            func appendGap(until end: Int) {
                guard cursor < end else { return }
                gaps.append(Gap(region: index, lower: cursor, upper: end,
                                followsHunk: followsHunk || cursor > region.lower,
                                precedesHunk: precedesHunk || end < upper))
                rows.append(Row(kind: .gap, hunk: Int32(gaps.count - 1), line: -1))
            }
            for range in shown.rangeView {
                appendGap(until: range.lowerBound)
                for line in range {
                    rows.append(Row(kind: .expanded, hunk: Int32(index), line: Int32(line)))
                    if let text = source?.line(line) { maxColumns = max(maxColumns, Self.columns(of: text, tabWidth: tabWidth)) }
                }
                maxOld = max(maxOld, range.upperBound - 1 + region.oldOffset)
                maxNew = max(maxNew, range.upperBound - 1)
                cursor = range.upperBound
            }
            appendGap(until: upper)
        }

        for (hunkIndex, hunk) in file.hunks.enumerated() {
            appendRegion(hunkIndex)
            hunkHeaderRows.append(rows.count)
            rows.append(Row(kind: .hunkHeader, hunk: Int32(hunkIndex), line: -1))
            maxColumns = max(maxColumns, Self.columns(of: hunk.header, tabWidth: tabWidth))
            maxOld = max(maxOld, hunk.oldStart + hunk.oldCount)
            maxNew = max(maxNew, hunk.newStart + hunk.newCount)
            for (lineIndex, line) in hunk.lines.enumerated() {
                let kind: RowKind
                switch line.kind {
                case .context: kind = .context
                case .added: kind = .added; added += 1
                case .removed: kind = .removed; removed += 1
                }
                rows.append(Row(kind: kind, hunk: Int32(hunkIndex), line: Int32(lineIndex)))
                maxColumns = max(maxColumns, Self.columns(of: line.text, tabWidth: tabWidth))
            }
        }
        if !file.hunks.isEmpty { appendRegion(file.hunks.count) }

        self.rows = rows
        self.gaps = gaps
        self.hunkHeaderRows = hunkHeaderRows
        self.maxColumns = maxColumns
        oldNumberDigits = Self.digits(maxOld)
        newNumberDigits = Self.digits(maxNew)
        addedCount = added
        removedCount = removed
    }

    /// 同一份 diff 换一组展开行 / 补读的全文，重新排版（选项不变）。
    /// 最后一个 hunk 之后还有一段行数未知的折叠（还没读过新侧全文）。
    var hasUnknownTrailingGap: Bool { gaps.last.map { $0.upper == nil } ?? false }

    func expanded(source: DiffSourceLines?, revealed: IndexSet) -> DiffLayout {
        DiffLayout(file: file, options: options, source: source, revealed: revealed, syntax: syntax)
    }

    /// 同一份 diff 换一组选项（比如制表符宽度），展开行与语法状态表保留。
    func relaid(options: DiffLayout.Options) -> DiffLayout {
        DiffLayout(file: file, options: options, source: source, revealed: revealed, syntax: syntax)
    }

    var rowCount: Int { rows.count }

    /// 按行暂存 / 丢弃被禁用的原因；`nil` = 可以按行操作。
    var lineStagingBlock: DiffLineStagingBlock? { DiffLineStagingBlock.reason(whitespace: options.whitespace) }

    /// 行的原始文本（不含 `+` / `-` 前缀，未展开制表符）。折叠行为空串。
    func text(at index: Int) -> String {
        let row = rows[index]
        switch row.kind {
        case .gap:
            return ""
        case .expanded:
            return source?.line(Int(row.line)) ?? ""
        case .hunkHeader:
            return file.hunks[Int(row.hunk)].header
        case .context, .added, .removed:
            return file.hunks[Int(row.hunk)].lines[Int(row.line)].text
        }
    }

    func line(at index: Int) -> GitDiffLine? {
        let row = rows[index]
        guard row.isHunkRow, row.line >= 0 else { return nil }
        return file.hunks[Int(row.hunk)].lines[Int(row.line)]
    }

    /// 行号栏要显示的旧 / 新行号（hunk 头、折叠行没有）。
    func lineNumbers(at index: Int) -> (old: Int?, new: Int?) {
        let row = rows[index]
        switch row.kind {
        case .expanded:
            let new = Int(row.line)
            return (new + regions[Int(row.hunk)].oldOffset, new)
        case .gap, .hunkHeader:
            return (nil, nil)
        case .context, .added, .removed:
            let line = file.hunks[Int(row.hunk)].lines[Int(row.line)]
            return (line.oldLineNumber, line.newLineNumber)
        }
    }

    /// 某个 hunk 里第 `line` 行所在的行下标（换版式后把选区搬过去用）。
    func row(forHunk hunk: Int, line: Int) -> Int? {
        guard hunk >= 0, hunk < hunkHeaderRows.count else { return nil }
        let index = hunkHeaderRows[hunk] + 1 + line
        guard line >= 0, index < rows.count, rows[index].hunk == Int32(hunk), rows[index].isHunkRow else { return nil }
        return index
    }

    /// 复制用的文本：选中的行按原样拼起来（hunk 头保留，带 `+` / `-` / 空格前缀；展开的上下文同上下文，
    /// 折叠行跳过）。
    func copyText(rows range: ClosedRange<Int>) -> String {
        copyText(rows: IndexSet(integersIn: range))
    }

    func copyText(rows indexes: IndexSet) -> String {
        var output = ""
        for index in indexes where index >= 0 && index < rows.count {
            let row = rows[index]
            switch row.kind {
            case .gap: continue
            case .hunkHeader: output += text(at: index)
            case .context, .expanded: output += " " + text(at: index)
            case .added: output += "+" + text(at: index)
            case .removed: output += "-" + text(at: index)
            }
            output += "\n"
        }
        return output
    }

    // MARK: - 区段

    /// hunk 在新 / 旧侧覆盖的行号区间 `[lower, upper)`。计数为 0 的一侧（纯新增 / 纯删除）git 写的是
    /// 「插在第 start 行之后」，所以区间落在 `start + 1`。
    static func newRange(of hunk: GitDiffHunk) -> Range<Int> {
        let lower = hunk.newCount == 0 ? hunk.newStart + 1 : hunk.newStart
        return lower..<(lower + hunk.newCount)
    }

    static func oldRange(of hunk: GitDiffHunk) -> Range<Int> {
        let lower = hunk.oldCount == 0 ? hunk.oldStart + 1 : hunk.oldStart
        return lower..<(lower + hunk.oldCount)
    }

    /// `hunks.count + 1` 个区段：第一个 hunk 之前、相邻 hunk 之间、最后一个之后（`sourceLineCount`
    /// 未知时末段 `upper == nil`）。没有 hunk 时没有区段。
    static func regions(of hunks: [GitDiffHunk], sourceLineCount: Int?) -> [Region] {
        guard let first = hunks.first, let last = hunks.last else { return [] }
        var regions: [Region] = []
        regions.reserveCapacity(hunks.count + 1)
        let firstNew = newRange(of: first)
        regions.append(Region(lower: 1, upper: max(1, firstNew.lowerBound),
                              oldOffset: oldRange(of: first).lowerBound - firstNew.lowerBound))
        for index in 1..<hunks.count {
            let previous = newRange(of: hunks[index - 1])
            let next = newRange(of: hunks[index])
            regions.append(Region(lower: previous.upperBound, upper: max(previous.upperBound, next.lowerBound),
                                  oldOffset: oldRange(of: hunks[index]).lowerBound - next.lowerBound))
        }
        let lastNew = newRange(of: last)
        regions.append(Region(lower: lastNew.upperBound,
                              upper: sourceLineCount.map { max(lastNew.upperBound, $0 + 1) },
                              oldOffset: oldRange(of: last).upperBound - lastNew.upperBound))
        return regions
    }

    // MARK: - 列宽

    /// 显示列数：制表符跳到下一个 `tabWidth` 列位置，ASCII 1 列，多字节字符（UTF-8 首字节 ≥ 0xE0，
    /// 即 U+0800 以上，含 CJK / emoji）按 2 列、其余按 1 列。只扫 UTF-8 字节，不解码。
    static func columns(of text: String, tabWidth: Int = DiffLayout.tabWidth) -> Int {
        let tabWidth = max(tabWidth, 1)
        var text = text
        return text.withUTF8 { bytes in
            var column = 0
            for byte in bytes {
                if byte < 0x80 {
                    column = byte == 0x09 ? (column / tabWidth + 1) * tabWidth : column + 1
                } else if byte >= 0xE0 {
                    column += 2
                } else if byte >= 0xC0 {
                    column += 1
                }
                // 0x80–0xBF 是续字节，不计列。
            }
            return column
        }
    }

    /// 把制表符展开成空格（与 `columns(of:)` 的计列规则一致），用于绘制。
    static func expandingTabs(_ text: String, tabWidth: Int = DiffLayout.tabWidth) -> String {
        let tabWidth = max(tabWidth, 1)
        guard text.utf8.contains(0x09) else { return text }
        var output = ""
        output.reserveCapacity(text.utf8.count + 8)
        var column = 0
        for scalar in text.unicodeScalars {
            if scalar == "\t" {
                let next = (column / tabWidth + 1) * tabWidth
                output.append(String(repeating: " ", count: next - column))
                column = next
            } else {
                output.unicodeScalars.append(scalar)
                column += scalar.value < 0x80 ? 1 : (scalar.value >= 0x800 ? 2 : 1)
            }
        }
        return output
    }

    static func digits(_ value: Int) -> Int {
        var digits = 1
        var remaining = max(value, 0) / 10
        while remaining > 0 {
            digits += 1
            remaining /= 10
        }
        return digits
    }
}

/// 补读的文件全文（新侧），按行切开。行内容规则与 diff 解析一致：去掉 `\n`、CRLF 的 `\r` 保留。
nonisolated struct DiffSourceLines: Sendable, Equatable {
    let lines: [String]

    init(lines: [String]) {
        self.lines = lines
    }

    /// 按 `\n` 切行；末尾的换行不产生空行，不以换行结尾的最后一行照样算一行。非 UTF-8 字节换成 U+FFFD。
    init(data: Data) {
        var lines: [String] = []
        data.forEachLine { lines.append(String(decoding: $0, as: UTF8.self)) }
        self.lines = lines
    }

    var count: Int { lines.count }

    /// 第 `number` 行（从 1 起）；越界为 `nil`。
    func line(_ number: Int) -> String? {
        number >= 1 && number <= lines.count ? lines[number - 1] : nil
    }
}

/// 按行暂存 / 取消暂存 / 丢弃被禁用的原因。
nonisolated enum DiffLineStagingBlock: Sendable, Equatable {
    /// 忽略空白时 diff 的上下文取自新侧、行号区间也按忽略后的结果算，生成的补丁和真实内容对不上。
    case ignoringWhitespace

    static func reason(whitespace: GitDiffWhitespace) -> DiffLineStagingBlock? {
        whitespace == .none ? nil : .ignoringWhitespace
    }

    var message: String {
        switch self {
        case .ignoringWhitespace:
            String(localized: "忽略空白时不能按行暂存或丢弃：此 diff 的上下文与实际内容不一致，生成的补丁会应用失败。关闭「忽略空白」后再选择行。")
        }
    }
}

/// 等高行的几何：行号 ↔ y。绘制层与命中测试共用。
nonisolated struct DiffGeometry: Sendable, Equatable {
    var lineHeight: CGFloat
    /// 首行贴着凹槽顶边：首行常是带底色的折叠行 / hunk 头，留空会在它上面露出一条没底色的缝。
    var topInset: CGFloat = 0
    var bottomInset: CGFloat = 12

    func y(forRow row: Int) -> CGFloat {
        topInset + CGFloat(row) * lineHeight
    }

    func contentHeight(rowCount: Int) -> CGFloat {
        topInset + CGFloat(rowCount) * lineHeight + bottomInset
    }

    /// 落点 y 所在的行；在首行之上返回 0、末行之下返回最后一行（拖选时需要夹紧）。
    func row(atY y: CGFloat, rowCount: Int) -> Int? {
        guard rowCount > 0 else { return nil }
        let index = Int(((y - topInset) / lineHeight).rounded(.down))
        return min(max(index, 0), rowCount - 1)
    }

    /// 与 `[minY, maxY)` 相交的行。
    func rows(intersecting minY: CGFloat, _ maxY: CGFloat, rowCount: Int) -> Range<Int> {
        guard rowCount > 0, maxY > minY else { return 0..<0 }
        let first = max(0, Int(((minY - topInset) / lineHeight).rounded(.down)))
        let last = min(rowCount, Int(((maxY - topInset) / lineHeight).rounded(.up)))
        return first < last ? first..<last : 0..<0
    }
}
