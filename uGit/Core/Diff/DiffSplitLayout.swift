import Foundation

/// 并排视图里的一侧：左 = 旧（删除行），右 = 新（新增行）。
nonisolated enum DiffSide: Sendable, Equatable {
    case left
    case right
}

/// 并排（side-by-side）视图的版式：把统一版式（`DiffLayout.rows`）的行配成左右两列的「行对」。
///
/// - hunk 头、折叠行横跨两列（左右都指向同一个统一行）；
/// - 上下文 / 展开的上下文两列同一行（各自显示旧 / 新行号）；
/// - 一段连续的增删（中间没有上下文）里，删除行依次放左列、新增行依次放右列，第 i 个删除与第 i 个
///   新增同一行；多出来的那侧另一边留空位（`-1`）。
///
/// 只存统一行下标（每对 8 字节），文本、行号、选区都回到统一版式上取：并排模式下的选区仍是
/// `DiffSelection` 里的统一行集合，按行暂存走同一套 `lineIDs(forRows:)` → `GitPatchBuilder`。
nonisolated struct DiffSplitLayout: Sendable {
    struct Pair: Sendable, Equatable {
        /// 左列的统一行下标；`-1` 为空位。
        var left: Int32
        /// 右列的统一行下标；`-1` 为空位。
        var right: Int32

        func row(on side: DiffSide) -> Int? {
            let value = side == .left ? left : right
            return value >= 0 ? Int(value) : nil
        }
    }

    /// 对应的统一版式 id。
    let layoutID: UUID
    let pairs: [Pair]
    /// 统一行 → 所在行对。
    let pairOfRow: [Int32]

    init(_ layout: DiffLayout) {
        layoutID = layout.id
        var pairs: [Pair] = []
        pairs.reserveCapacity(layout.rowCount)
        var pairOfRow = [Int32](repeating: 0, count: layout.rowCount)
        var removed: [Int32] = []
        var added: [Int32] = []

        func flush() {
            let count = max(removed.count, added.count)
            for index in 0..<count {
                let left = index < removed.count ? removed[index] : -1
                let right = index < added.count ? added[index] : -1
                let pairIndex = Int32(pairs.count)
                if left >= 0 { pairOfRow[Int(left)] = pairIndex }
                if right >= 0 { pairOfRow[Int(right)] = pairIndex }
                pairs.append(Pair(left: left, right: right))
            }
            removed.removeAll(keepingCapacity: true)
            added.removeAll(keepingCapacity: true)
        }

        for (index, row) in layout.rows.enumerated() {
            switch row.kind {
            case .removed:
                // 删除跟在新增后面（`+a -b`，少见）：上一段配对结束，另起一段。
                if !added.isEmpty { flush() }
                removed.append(Int32(index))
            case .added:
                added.append(Int32(index))
            case .context, .expanded, .hunkHeader, .gap:
                flush()
                pairOfRow[index] = Int32(pairs.count)
                pairs.append(Pair(left: Int32(index), right: Int32(index)))
            }
        }
        flush()
        self.pairs = pairs
        self.pairOfRow = pairOfRow
    }

    var count: Int { pairs.count }

    /// 横跨两列的行对（hunk 头 / 折叠行）。
    func isSpanning(_ pair: Int, in layout: DiffLayout) -> Bool {
        let value = pairs[pair]
        guard value.left == value.right, value.left >= 0 else { return false }
        let kind = layout.rows[Int(value.left)].kind
        return kind == .hunkHeader || kind == .gap
    }

    /// 单击 `pair` 的 `side` 一侧选中的统一行：hunk 头 = 整块，上下文 = 这一行（两侧同一行），
    /// 增删行 = 这一侧的那行，空位 / 折叠行 = 空。
    func rowsForClick(pair: Int, side: DiffSide, in layout: DiffLayout) -> IndexSet {
        guard pair >= 0, pair < pairs.count else { return IndexSet() }
        let value = pairs[pair]
        if value.left == value.right, value.left >= 0 {
            let row = Int(value.left)
            switch layout.rows[row].kind {
            case .hunkHeader:
                return layout.rowRange(ofHunkAt: row).map { IndexSet(integersIn: $0) } ?? IndexSet(integer: row)
            case .gap:
                return IndexSet()
            default:
                return IndexSet(integer: row)
            }
        }
        return value.row(on: side).map { IndexSet(integer: $0) } ?? IndexSet()
    }

    /// 在 `side` 一侧从行对 `a` 拖到 `b` 选中的统一行：只收这一侧的行（左 = 删除 / 上下文，
    /// 右 = 新增 / 上下文），跨过的 hunk 头和折叠行不算（并排时拖过块头不该把另一侧整块带上）。
    func rowsForRange(from a: Int, to b: Int, side: DiffSide, in layout: DiffLayout) -> IndexSet {
        guard !pairs.isEmpty else { return IndexSet() }
        let lower = max(0, min(a, b))
        let upper = min(pairs.count - 1, max(a, b))
        guard lower <= upper else { return IndexSet() }
        if lower == upper { return rowsForClick(pair: lower, side: side, in: layout) }
        var rows = IndexSet()
        for index in lower...upper {
            guard let row = pairs[index].row(on: side) else { continue }
            let kind = layout.rows[row].kind
            if kind == .hunkHeader || kind == .gap { continue }
            rows.insert(row)
        }
        return rows
    }
}
