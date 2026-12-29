import Foundation
import GitKit

/// 行内逐词高亮（P2，对照 GitHub Desktop 的 `changed-range.ts` 与 `side-by-side-diff.tsx` 的 `getModifiedRows`）。
///
/// - **配对**：hunk 里一段连续的增删（中间没有上下文）里，删除行数与新增行数相等时第 i 个删除配第 i 个新增，
///   否则这段都不配（同 Desktop / github.com）。超大的 hunk（`maxHunkLines`）不配。
/// - **区间**：两行按「词」切 token（ASCII 字母数字下划线连成一个词、空白连成一段、CJK / emoji / 标点各自
///   一个；组合符、变体选择符、肤色、ZWJ 连着的 emoji、国旗都贴在前一个 token 上，不会从代理对或字形簇中间
///   断开），先去掉公共前后缀（Desktop 的做法），中段再做一次规模受限（`maxLCSCells`）的 token 级 LCS，
///   没进 LCS 的 token 就是改动；超过规模就整段中段算改动。两个改动之间只隔空白的并成一段。除空白外没有任何
///   公共部分时不标（整行都变了，行底色已经够了）。超长行（`maxLineUTF16`，同 Desktop 的 1024）不算。
///
/// 输入是显示文本（制表符已按设置展开），输出的区间是这份文本里的 UTF-16 偏移，直接拿去算 `CTLine` 坐标。
/// 计算是惰性的：只为画到的行算，结果缓存在 `DiffInlineHighlights` 里。
nonisolated enum DiffInlineChanges {
    /// 超过这么多 UTF-16 单元的行不算（原始文本，未展开制表符）。
    static let maxLineUTF16 = 1024
    /// hunk 超过这么多行不配对（整块改写时逐词高亮只是噪音）。
    static let maxHunkLines = 20_000
    /// token 级 LCS 的规模上限（两侧中段 token 数之积）；超过就整段中段算改动。
    static let maxLCSCells = 40_000

    /// hunk 内每行的配对行（hunk 内行下标）；没有配对为 -1。
    static func partners(in lines: [GitDiffLine]) -> [Int32] {
        var result = [Int32](repeating: -1, count: lines.count)
        guard lines.count <= maxHunkLines else { return result }
        var removed: [Int32] = []
        var added: [Int32] = []
        func flush() {
            if removed.count == added.count {
                for (old, new) in zip(removed, added) {
                    result[Int(old)] = new
                    result[Int(new)] = old
                }
            }
            removed.removeAll(keepingCapacity: true)
            added.removeAll(keepingCapacity: true)
        }
        for (index, line) in lines.enumerated() {
            switch line.kind {
            case .context: flush()
            case .removed: removed.append(Int32(index))
            case .added: added.append(Int32(index))
            }
        }
        flush()
        return result
    }

    /// 两行的改动区间（各自文本里的 UTF-16 偏移，升序、不重叠）。完全相同或没有可比的公共部分时两边都为空。
    static func ranges(old: String, new: String) -> (old: [NSRange], new: [NSRange]) {
        let a = Array(old.utf16), b = Array(new.utf16)
        guard a != b else { return ([], []) }
        // 先按 UTF-16 量公共前后缀，再退到前后缀里一个确定的 token 边界（两边都是 ASCII、且不是同一类可连成
        // 一个 token 的字符），只切边界之间的那一段——两侧逐字相同的头尾不用切 token，结果与整行切一样。
        let limit = min(a.count, b.count)
        var prefix = 0
        while prefix < limit, a[prefix] == b[prefix] { prefix += 1 }
        var suffix = 0
        while suffix < limit - prefix, a[a.count - 1 - suffix] == b[b.count - 1 - suffix] { suffix += 1 }
        var head = max(prefix - 1, 0)
        while head > 0, !isBoundary(a[head - 1], a[head]) { head -= 1 }
        var tail = max(suffix - 1, 0)
        while tail > 0, !isBoundary(a[a.count - tail - 1], a[a.count - tail]) { tail -= 1 }
        let commonOutside = a[..<head].contains { $0 != 0x20 && $0 != 0x09 }
            || a[(a.count - tail)...].contains { $0 != 0x20 && $0 != 0x09 }
        let windowA = Array(a[head..<(a.count - tail)]), windowB = Array(b[head..<(b.count - tail)])
        guard let result = windowRanges(windowA, windowB, commonOutside: commonOutside) else { return ([], []) }
        func shift(_ ranges: [NSRange]) -> [NSRange] { ranges.map { NSRange(location: $0.location + head, length: $0.length) } }
        return (shift(result.old), shift(result.new))
    }

    /// `k` 处（`left` 与 `right` 之间）一定是 token 边界：两个都是 ASCII（不会是代理对、组合符），且不是
    /// 两个词字符、两个空白（会连成一个 token）。
    private static func isBoundary(_ left: UInt16, _ right: UInt16) -> Bool {
        guard left < 0x80, right < 0x80 else { return false }
        let leftClass = charClass(UInt32(left)), rightClass = charClass(UInt32(right))
        return leftClass == .single || rightClass == .single || leftClass != rightClass
    }

    /// 词级比较（前后缀 + 受限 LCS）；`nil` = 除空白外没有公共部分，不标。
    private static func windowRanges(_ a: [UInt16], _ b: [UInt16], commonOutside: Bool) -> (old: [NSRange], new: [NSRange])? {
        let ta = tokens(a), tb = tokens(b)
        func equal(_ i: Int, _ j: Int) -> Bool {
            let x = ta[i], y = tb[j]
            guard x.hash == y.hash, x.end - x.start == y.end - y.start else { return false }
            return a[x.start..<x.end] == b[y.start..<y.end]
        }
        var prefix = 0
        while prefix < ta.count, prefix < tb.count, equal(prefix, prefix) { prefix += 1 }
        var suffix = 0
        while suffix < ta.count - prefix, suffix < tb.count - prefix, equal(ta.count - 1 - suffix, tb.count - 1 - suffix) {
            suffix += 1
        }
        let middleA = prefix..<(ta.count - suffix)
        let middleB = prefix..<(tb.count - suffix)
        // true = 没变（在 LCS 里）。下标相对中段起点。
        var keptA = [Bool](repeating: false, count: middleA.count)
        var keptB = [Bool](repeating: false, count: middleB.count)
        if !middleA.isEmpty, !middleB.isEmpty, middleA.count * middleB.count <= maxLCSCells {
            lcs(middleA, middleB, equal: equal, keptA: &keptA, keptB: &keptB)
        }
        // 除空白外一点公共部分都没有：整行都变了，不标。
        let commonEdges = ta[..<prefix].contains { !$0.isSpace } || ta[(ta.count - suffix)...].contains { !$0.isSpace }
        let commonInside = zip(middleA, keptA).contains { $1 && !ta[$0].isSpace }
        guard commonOutside || commonEdges || commonInside else { return nil }
        return (changedRanges(ta, middleA, &keptA), changedRanges(tb, middleB, &keptB))
    }

    // MARK: - token

    struct Token: Equatable {
        var start: Int
        var end: Int
        var hash: Int
        var isSpace: Bool
    }

    private enum CharClass { case space, word, single }

    /// 按词切 token（见类型注释）。
    static func tokens(_ units: [UInt16]) -> [Token] {
        var tokens: [Token] = []
        tokens.reserveCapacity(units.count / 3 + 1)
        var index = 0
        var joinNext = false  // 上一个是 ZWJ：下一个码点贴上来
        var previousRegional = false
        var lastClass = CharClass.single  // 最后一个 token 的字符类
        while index < units.count {
            let (scalar, length) = scalarAt(units, index)
            let end = index + length
            let regional = scalar >= 0x1F1E6 && scalar <= 0x1F1FF
            if !tokens.isEmpty, joinNext || isExtender(scalar) || (regional && previousRegional) {
                tokens[tokens.count - 1].end = end
                joinNext = scalar == 0x200D
                previousRegional = false  // 国旗两个一组
                index = end
                continue
            }
            joinNext = scalar == 0x200D
            previousRegional = regional
            let kind = charClass(scalar)
            if kind != .single, !tokens.isEmpty, lastClass == kind {
                tokens[tokens.count - 1].end = end
            } else {
                tokens.append(Token(start: index, end: end, hash: 0, isSpace: kind == .space))
                lastClass = kind
            }
            index = end
        }
        for i in tokens.indices {
            var hash = 14_695_981_039_346_656_037 as UInt64
            for unit in units[tokens[i].start..<tokens[i].end] {
                hash = (hash ^ UInt64(unit)) &* 1_099_511_628_211
            }
            tokens[i].hash = Int(truncatingIfNeeded: hash)
        }
        return tokens
    }

    private static func scalarAt(_ units: [UInt16], _ index: Int) -> (scalar: UInt32, length: Int) {
        let unit = units[index]
        if unit >= 0xD800, unit <= 0xDBFF, index + 1 < units.count {
            let low = units[index + 1]
            if low >= 0xDC00, low <= 0xDFFF {
                return (0x10000 + ((UInt32(unit) - 0xD800) << 10) + (UInt32(low) - 0xDC00), 2)
            }
        }
        return (UInt32(unit), 1)
    }

    private static func charClass(_ scalar: UInt32) -> CharClass {
        if scalar == 0x20 || scalar == 0x09 || scalar == 0x3000 { return .space }
        if scalar < 0x80 {
            let isWord = (scalar >= 0x30 && scalar <= 0x39) || (scalar >= 0x41 && scalar <= 0x5A)
                || (scalar >= 0x61 && scalar <= 0x7A) || scalar == 0x5F
            return isWord ? .word : .single
        }
        // 拉丁扩展、希腊、西里尔、亚美尼亚、希伯来、阿拉伯等有空格分词的文字连成词；CJK、emoji、符号各自一个。
        if (scalar >= 0xC0 && scalar <= 0x24F && scalar != 0xD7 && scalar != 0xF7) || (scalar >= 0x370 && scalar <= 0x6FF) {
            return .word
        }
        return .single
    }

    /// 贴在前一个字符上的码点：组合符、变体选择符、ZWJ、肤色、键帽、标签字符。
    private static func isExtender(_ scalar: UInt32) -> Bool {
        (scalar >= 0x300 && scalar <= 0x36F) || (scalar >= 0x1AB0 && scalar <= 0x1AFF) || (scalar >= 0x1DC0 && scalar <= 0x1DFF)
            || (scalar >= 0x20D0 && scalar <= 0x20FF) || (scalar >= 0xFE00 && scalar <= 0xFE0F) || (scalar >= 0xFE20 && scalar <= 0xFE2F)
            || scalar == 0x200D || (scalar >= 0x1F3FB && scalar <= 0x1F3FF) || (scalar >= 0xE0020 && scalar <= 0xE007F)
            || (scalar >= 0xE0100 && scalar <= 0xE01EF)
    }

    // MARK: - LCS

    private static func lcs(_ a: Range<Int>, _ b: Range<Int>, equal: (Int, Int) -> Bool, keptA: inout [Bool], keptB: inout [Bool]) {
        let n = a.count, m = b.count
        let width = m + 1
        // table[i][j] = a[i...] 与 b[j...] 的 LCS 长度（从后往前填，回溯时从前往后走）。
        var table = [Int32](repeating: 0, count: (n + 1) * width)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                table[i * width + j] = equal(a.lowerBound + i, b.lowerBound + j)
                    ? table[(i + 1) * width + j + 1] + 1
                    : max(table[(i + 1) * width + j], table[i * width + j + 1])
            }
        }
        var i = 0, j = 0
        while i < n, j < m {
            if equal(a.lowerBound + i, b.lowerBound + j) {
                keptA[i] = true
                keptB[j] = true
                i += 1
                j += 1
            } else if table[(i + 1) * width + j] >= table[i * width + j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
    }

    /// 中段里没保留的 token 合成区间；两个改动之间只隔空白的空白也算改动（并成一段）。
    private static func changedRanges(_ tokens: [Token], _ middle: Range<Int>, _ kept: inout [Bool]) -> [NSRange] {
        guard !middle.isEmpty else { return [] }
        var index = 0
        while index < kept.count {
            guard kept[index], tokens[middle.lowerBound + index].isSpace else { index += 1; continue }
            var end = index
            while end < kept.count, kept[end], tokens[middle.lowerBound + end].isSpace { end += 1 }
            if index > 0, end < kept.count, !kept[index - 1], !kept[end] {
                for k in index..<end { kept[k] = false }
            }
            index = end
        }
        var ranges: [NSRange] = []
        var runStart: Int?
        for offset in 0...kept.count {
            let changed = offset < kept.count && !kept[offset]
            if changed, runStart == nil { runStart = offset }
            if !changed, let start = runStart {
                let from = tokens[middle.lowerBound + start].start
                let to = tokens[middle.lowerBound + offset - 1].end
                ranges.append(NSRange(location: from, length: to - from))
                runStart = nil
            }
        }
        return ranges
    }
}

/// 一份版式的行内高亮缓存：配对按 hunk 惰性算（整数扫描），区间按行惰性算（只为画到的行），都缓存。
/// 绘制层每换一份版式建一个新的。
final class DiffInlineHighlights {
    let layoutID: UUID
    private var partnersByHunk: [Int: [Int32]] = [:]
    private var rangesByRow: [Int: [NSRange]] = [:]
    /// 行缓存上限：超过就整个清掉（同 `DiffDocumentView` 的行缓存）。
    static let rowCacheLimit = 2000
    static let hunkCacheLimit = 256
    /// 探针 / 测试用：算过配对的 hunk 数、算过区间的行对数（累计）。
    private(set) var pairedHunks = 0
    private(set) var computedPairs = 0

    init(layoutID: UUID) {
        self.layoutID = layoutID
    }

    /// 统一行 `index` 的改动区间（显示文本里的 UTF-16 偏移）；不是配上对的增删行时为空。
    func ranges(forRow index: Int, in layout: DiffLayout) -> [NSRange] {
        if let cached = rangesByRow[index] { return cached }
        guard index >= 0, index < layout.rowCount else { return [] }
        let row = layout.rows[index]
        guard row.kind == .added || row.kind == .removed else { return [] }
        if rangesByRow.count >= Self.rowCacheLimit { rangesByRow.removeAll(keepingCapacity: true) }
        let hunk = Int(row.hunk)
        let partners = partners(ofHunk: hunk, in: layout)
        let line = Int(row.line)
        guard line < partners.count, partners[line] >= 0,
              let partnerRow = layout.row(forHunk: hunk, line: Int(partners[line]))
        else {
            rangesByRow[index] = []
            return []
        }
        let oldRow = row.kind == .removed ? index : partnerRow
        let newRow = row.kind == .removed ? partnerRow : index
        let oldText = layout.text(at: oldRow), newText = layout.text(at: newRow)
        guard oldText.utf16.count < DiffInlineChanges.maxLineUTF16, newText.utf16.count < DiffInlineChanges.maxLineUTF16 else {
            rangesByRow[oldRow] = []
            rangesByRow[newRow] = []
            return []
        }
        let tabWidth = layout.options.tabWidth
        let result = DiffInlineChanges.ranges(old: DiffLayout.displayText(oldText, tabWidth: tabWidth),
                                              new: DiffLayout.displayText(newText, tabWidth: tabWidth))
        computedPairs += 1
        rangesByRow[oldRow] = result.old
        rangesByRow[newRow] = result.new
        return row.kind == .removed ? result.old : result.new
    }

    private func partners(ofHunk hunk: Int, in layout: DiffLayout) -> [Int32] {
        if let cached = partnersByHunk[hunk] { return cached }
        if partnersByHunk.count >= Self.hunkCacheLimit { partnersByHunk.removeAll(keepingCapacity: true) }
        let partners = DiffInlineChanges.partners(in: layout.file.hunks[hunk].lines)
        partnersByHunk[hunk] = partners
        pairedHunks += 1
        return partners
    }
}
