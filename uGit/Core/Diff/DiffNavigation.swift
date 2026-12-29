import Foundation

// MARK: - 显示文本

nonisolated extension DiffLayout {
    /// 超长行只画（也只在里面查找）前这么多个 UTF-16 单元。
    static let maxDrawnUTF16 = 4000

    /// 画出来的文本：制表符展开、超长截断加「…」、CRLF 行尾的 `\r` 去掉。绘制与查找用同一份，
    /// 查找结果的区间才能直接拿去算高亮位置。
    func displayText(at index: Int) -> String {
        Self.displayText(text(at: index), tabWidth: options.tabWidth)
    }

    static func displayText(_ raw: String, tabWidth: Int = DiffLayout.tabWidth) -> String {
        var text = expandingTabs(raw, tabWidth: tabWidth)
        if text.utf16.count > maxDrawnUTF16 {
            let end = text.utf16.index(text.utf16.startIndex, offsetBy: maxDrawnUTF16)
            text = String(text[..<end]) + "…"
        }
        if text.hasSuffix("\r") { text.removeLast() }
        return text
    }
}

// MARK: - hunk 跳转

nonisolated extension DiffLayout {
    /// `row` 之后（不含）的下一个 hunk 头；没有为 `nil`。`row` 为 `nil` 时取第一个。
    func nextHunkHeader(after row: Int?) -> Int? {
        guard let row else { return hunkHeaderRows.first }
        // hunkHeaderRows 升序：二分找第一个 > row 的。
        var low = 0, high = hunkHeaderRows.count
        while low < high {
            let mid = (low + high) / 2
            if hunkHeaderRows[mid] <= row { low = mid + 1 } else { high = mid }
        }
        return low < hunkHeaderRows.count ? hunkHeaderRows[low] : nil
    }

    /// `row` 所在 hunk 的头之前的那个 hunk 头（在 hunk 中间按「上一个」先回到本块的头）；没有为 `nil`。
    func previousHunkHeader(before row: Int?) -> Int? {
        guard let row else { return hunkHeaderRows.last }
        var low = 0, high = hunkHeaderRows.count
        while low < high {
            let mid = (low + high) / 2
            if hunkHeaderRows[mid] < row { low = mid + 1 } else { high = mid }
        }
        return low > 0 ? hunkHeaderRows[low - 1] : nil
    }
}

// MARK: - 展开上下文

/// 点折叠行的动作。
nonisolated enum DiffExpandAction: Sendable, Equatable {
    /// 从上一个 hunk 往下展开 `count` 行（折叠区开头）。
    case down(gap: Int, count: Int)
    /// 从下一个 hunk 往上展开 `count` 行（折叠区结尾）。
    case up(gap: Int, count: Int)
    /// 整段展开。
    case all(gap: Int)

    /// 一次展开的行数（同 GitHub Desktop）。
    static let step = 20

    var gap: Int {
        switch self {
        case .down(let gap, _), .up(let gap, _), .all(let gap): gap
        }
    }

    /// 动作要露出的新侧行号。`sourceLineCount` 是补读到的全文行数，用来补上尾段未知的上界。
    func revealedLines(in layout: DiffLayout, sourceLineCount: Int) -> Range<Int>? {
        guard gap >= 0, gap < layout.gaps.count else { return nil }
        let info = layout.gaps[gap]
        let upper = min(info.upper ?? (sourceLineCount + 1), sourceLineCount + 1)
        guard info.lower < upper else { return nil }
        switch self {
        case .down(_, let count): return info.lower..<min(info.lower + count, upper)
        case .up(_, let count): return max(upper - count, info.lower)..<upper
        case .all: return info.lower..<upper
        }
    }
}

nonisolated extension DiffLayout {
    /// 可以对 `gap` 做的展开动作（界面按这个画按钮 / 算点击区）：行数未知或不超过一步时只有「全部」；
    /// 否则挨着上一个 hunk 的给「向下」，挨着下一个 hunk 的给「向上」，再加「全部」。
    func expandActions(forGap gap: Int) -> [DiffExpandAction] {
        guard gap >= 0, gap < gaps.count else { return [] }
        let info = gaps[gap]
        guard let count = info.count else {
            return [.down(gap: gap, count: DiffExpandAction.step), .all(gap: gap)]
        }
        if count <= DiffExpandAction.step { return [.all(gap: gap)] }
        var actions: [DiffExpandAction] = []
        if info.followsHunk { actions.append(.down(gap: gap, count: DiffExpandAction.step)) }
        if info.precedesHunk { actions.append(.up(gap: gap, count: DiffExpandAction.step)) }
        actions.append(.all(gap: gap))
        return actions
    }
}

// MARK: - 查找

/// 一处匹配：统一行下标 + 在显示文本（`displayText(at:)`）里的 UTF-16 区间。
nonisolated struct DiffFindMatch: Sendable, Equatable {
    var row: Int
    var range: NSRange
}

nonisolated enum DiffFinder {
    /// 匹配数上限：超过就停（界面显示「n+」），10 万行的 diff 里搜单个字母也不会卡。
    static let maxMatches = 20_000

    /// 不区分大小写、按显示文本找全部匹配（同一行可以有多处）。折叠行没有文本，跳过；hunk 头也查。
    static func search(_ query: String, in layout: DiffLayout, isCancelled: () -> Bool = { false }) -> (matches: [DiffFindMatch], truncated: Bool) {
        guard !query.isEmpty else { return ([], false) }
        var matches: [DiffFindMatch] = []
        for index in 0..<layout.rowCount {
            if index % 4096 == 0, isCancelled() { return (matches, false) }
            if layout.rows[index].kind == .gap { continue }
            // 先在原文里快速筛（多数行没有），命中了再在显示文本里定位。
            let raw = layout.text(at: index)
            guard raw.range(of: query, options: [.caseInsensitive]) != nil else { continue }
            let display = layout.displayText(at: index) as NSString
            var searchRange = NSRange(location: 0, length: display.length)
            while searchRange.length > 0 {
                let found = display.range(of: query, options: [.caseInsensitive], range: searchRange)
                guard found.location != NSNotFound, found.length > 0 else { break }
                matches.append(DiffFindMatch(row: index, range: found))
                if matches.count >= maxMatches { return (matches, true) }
                let next = found.location + found.length
                searchRange = NSRange(location: next, length: display.length - next)
            }
        }
        return (matches, false)
    }

    /// 从 `row` 往后（`forward`）或往前找最近的匹配下标，到头回绕。
    static func nearest(in matches: [DiffFindMatch], from row: Int, forward: Bool) -> Int? {
        guard !matches.isEmpty else { return nil }
        if forward {
            return matches.firstIndex { $0.row >= row } ?? 0
        }
        return matches.lastIndex { $0.row <= row } ?? matches.count - 1
    }

    /// 第一处落在 `rows` 里的匹配下标（绘制可见行的高亮时用，二分）。
    static func firstMatch(atOrAfter row: Int, in matches: [DiffFindMatch]) -> Int {
        var low = 0, high = matches.count
        while low < high {
            let mid = (low + high) / 2
            if matches[mid].row < row { low = mid + 1 } else { high = mid }
        }
        return low
    }
}
