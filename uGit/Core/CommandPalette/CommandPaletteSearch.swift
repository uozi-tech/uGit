import Foundation

/// ⌘K 的匹配与排序（纯函数，可单测；在后台线程跑）。
///
/// 每个候选有几段可搜索的文字（`CommandPaletteKey`，带权重），查询不区分大小写，按下面的档位打分：
/// 完全相同 > 前缀 > 词首（`/ - _ . 空格` 之后）> 包含 > 子序列（只对两个字符以上的 ASCII 查询）。
/// 得分 = 档位 × 权重 × 100，一项取各段的最高分。
/// 每组按得分取前 `limit` 项，同分按 `tieBreak`（文件：路径短的在前），再保持候选原来的顺序（分支按最近提交、提交按时间）；
/// 组的先后按各组最高分，同分按 `CommandPaletteGroup.allCases` 的顺序。
nonisolated enum CommandPaletteSearch {
    /// 0 = 不匹配。
    static func score(_ query: [UInt8], asciiQuery: Bool, in key: CommandPaletteKey) -> Int {
        let text = key.bytes
        guard !query.isEmpty, query.count <= text.count else { return 0 }
        let tier: Int
        if text.starts(with: query) {
            tier = text.count == query.count ? 6 : 5
        } else if key.mode == .prefixOnly {
            return 0
        } else if let boundary = occurrence(of: query, in: text) {
            tier = boundary ? 4 : 3
        } else if key.mode != .contiguous, asciiQuery, query.count >= 2, isSubsequence(query, of: text) {
            tier = 1
        } else {
            return 0
        }
        return tier * key.weight * 100
    }

    static func score(_ query: [UInt8], asciiQuery: Bool, in entry: CommandPaletteEntry) -> Int {
        var best = 0
        for key in entry.keys {
            best = max(best, score(query, asciiQuery: asciiQuery, in: key))
        }
        return best
    }

    /// 查询在文字里出现（不在开头）时：有一处在词首返回 true，只在词中间返回 false；不出现返回 nil。
    private static func occurrence(of query: [UInt8], in text: [UInt8]) -> Bool? {
        let first = query[0]
        let last = text.count - query.count
        guard last >= 1 else { return nil }
        var found = false
        var index = 1
        while index <= last {
            if text[index] == first {
                var matched = true
                var offset = 1
                while offset < query.count {
                    if text[index + offset] != query[offset] { matched = false; break }
                    offset += 1
                }
                if matched {
                    if isSeparator(text[index - 1]) { return true }
                    found = true
                }
            }
            index += 1
        }
        return found ? false : nil
    }

    private static func isSeparator(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "/"), UInt8(ascii: "-"), UInt8(ascii: "_"), UInt8(ascii: "."), UInt8(ascii: " "),
             UInt8(ascii: ":"), UInt8(ascii: "#"), UInt8(ascii: "("), UInt8(ascii: "["): true
        default: false
        }
    }

    private static func isSubsequence(_ query: [UInt8], of text: [UInt8]) -> Bool {
        var position = 0
        for byte in text where byte == query[position] {
            position += 1
            if position == query.count { return true }
        }
        return false
    }

    /// 在若干候选集里搜索；任务被取消时返回 nil。
    ///
    /// - Parameter unlimited: 不受每组上限约束的组（没打开仓库时的仓库列表，行为同以前的切换器）。
    static func search(_ query: String, in corpora: [[CommandPaletteEntry]],
                       unlimited: Set<CommandPaletteGroup> = []) -> CommandPaletteResults? {
        let needle = Array(query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().utf8)
        guard !needle.isEmpty else { return .empty }
        let ascii = needle.allSatisfy { $0 < 0x80 }

        var buckets: [CommandPaletteGroup: TopEntries] = [:]
        var visited = 0
        for corpus in corpora {
            for entry in corpus {
                visited += 1
                if visited & 0xFFF == 0, Task.isCancelled { return nil }
                let score = score(needle, asciiQuery: ascii, in: entry)
                guard score > 0 else { continue }
                let limit = unlimited.contains(entry.group) ? Int.max : entry.group.limit
                buckets[entry.group, default: TopEntries(limit: limit)].insert(entry, score: score)
            }
        }
        let order = Dictionary(uniqueKeysWithValues: CommandPaletteGroup.allCases.enumerated().map { ($1, $0) })
        let sections = buckets
            .sorted { lhs, rhs in
                lhs.value.best != rhs.value.best ? lhs.value.best > rhs.value.best : order[lhs.key, default: 0] < order[rhs.key, default: 0]
            }
            .map { CommandPaletteSection(group: $0.key, entries: $0.value.entries) }
        return CommandPaletteResults(sections: sections)
    }

    /// 按（得分降序、tieBreak 升序、原顺序）保留前 `limit` 项；上限小（≤ 8）时插入排序比整体排序便宜得多。
    struct TopEntries {
        let limit: Int
        private var items: [(entry: CommandPaletteEntry, score: Int)] = []

        init(limit: Int) { self.limit = limit }

        var best: Int { items.first?.score ?? 0 }
        var entries: [CommandPaletteEntry] { items.map(\.entry) }

        /// 候选按原顺序依次插入，所以「同分同 tieBreak 时先来的在前」不用另记序号。
        mutating func insert(_ entry: CommandPaletteEntry, score: Int) {
            if items.count >= limit, let last = items.last, !Self.ranks(score, entry.tieBreak, before: last) { return }
            var index = items.count
            while index > 0, Self.ranks(score, entry.tieBreak, before: items[index - 1]) { index -= 1 }
            items.insert((entry, score), at: index)
            if items.count > limit { items.removeLast() }
        }

        private static func ranks(_ score: Int, _ tieBreak: Int, before other: (entry: CommandPaletteEntry, score: Int)) -> Bool {
            score != other.score ? score > other.score : tieBreak < other.entry.tieBreak
        }
    }
}
