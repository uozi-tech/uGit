import Foundation
import GitKit
import Testing
@testable import uGit

/// 并排视图的行对齐（M6）：删除 / 新增成段配对、多出的一侧留空位、头与折叠行横跨两列；点左列 = 删除行、
/// 右列 = 新增行，拖选只收这一侧。
@Suite("并排版式")
struct DiffSplitLayoutTests {
    /// 统一行：
    /// 0 `@@ -1,6 +1,6 @@` · 1 ` a` · 2 `-b` · 3 `-c` · 4 `-d` · 5 `+B` · 6 ` e` · 7 `-f` · 8 `+F` · 9 `+G` · 10 `+H`
    /// 11 `@@ -20,1 +22,2 @@` · 12 ` x` · 13 `+y`
    static let diff = """
        diff --git a/f.txt b/f.txt
        index 1111111..2222222 100644
        --- a/f.txt
        +++ b/f.txt
        @@ -1,6 +1,6 @@
         a
        -b
        -c
        -d
        +B
         e
        -f
        +F
        +G
        +H
        @@ -20,1 +22,2 @@
         x
        +y

        """

    static func layout(_ text: String = diff, options: DiffLayout.Options = .init()) throws -> DiffLayout {
        DiffLayout(file: try #require(try GitDiffParser.parse(text).first), options: options)
    }

    @Test("对齐：3 删 1 增 → 3 对（第 1 对左右都有，后 2 对右边空位）；1 删 3 增 → 3 对（左边空位）；头 / 上下文左右同一行")
    func pairing() throws {
        let layout = try Self.layout()
        let split = DiffSplitLayout(layout)
        let pairs = split.pairs.map { [Int($0.left), Int($0.right)] }
        #expect(pairs == [
            [0, 0],      // hunk 头
            [1, 1],      // a
            [2, 5],      // -b / +B
            [3, -1],     // -c / 空位
            [4, -1],     // -d / 空位
            [6, 6],      // e
            [7, 8],      // -f / +F
            [-1, 9],     // 空位 / +G
            [-1, 10],    // 空位 / +H
            [11, 11],    // hunk 头
            [12, 12],    // x
            [-1, 13],    // 空位 / +y
        ])
        // 反查：每个统一行都落在它出现的那一对上。
        for (pairIndex, pair) in split.pairs.enumerated() {
            if pair.left >= 0 { #expect(split.pairOfRow[Int(pair.left)] == Int32(pairIndex)) }
            if pair.right >= 0 { #expect(split.pairOfRow[Int(pair.right)] == Int32(pairIndex)) }
        }
        #expect(split.isSpanning(0, in: layout))
        #expect(!split.isSpanning(1, in: layout))
        #expect(!split.isSpanning(2, in: layout))
    }

    @Test("新增在前、删除在后（`+a -b`）也各自成对，不把后面的删除配给前面的新增")
    func addedBeforeRemoved() throws {
        let layout = try Self.layout("""
            diff --git a/g b/g
            --- a/g
            +++ b/g
            @@ -1,2 +1,2 @@
            +A
            -a
            +X
            -x

            """)
        let pairs = DiffSplitLayout(layout).pairs.map { [Int($0.left), Int($0.right)] }
        #expect(pairs == [[0, 0], [-1, 1], [2, 3], [4, -1]])
    }

    @Test("点击：左列 = 删除行、右列 = 新增行、空位什么都不选、上下文两侧同一行、hunk 头整块")
    func clickRows() throws {
        let layout = try Self.layout()
        let split = DiffSplitLayout(layout)
        #expect(split.rowsForClick(pair: 2, side: .left, in: layout) == IndexSet(integer: 2))
        #expect(split.rowsForClick(pair: 2, side: .right, in: layout) == IndexSet(integer: 5))
        #expect(split.rowsForClick(pair: 3, side: .right, in: layout).isEmpty)
        #expect(split.rowsForClick(pair: 1, side: .left, in: layout) == IndexSet(integer: 1))
        #expect(split.rowsForClick(pair: 1, side: .right, in: layout) == IndexSet(integer: 1))
        #expect(split.rowsForClick(pair: 0, side: .left, in: layout) == IndexSet(integersIn: 0...10))
        #expect(split.rowsForClick(pair: 99, side: .left, in: layout).isEmpty)
    }

    @Test("拖选：只收这一侧的行，跨过 hunk 头不带上另一块；按行暂存得到的是这一侧的改动行")
    func dragRows() throws {
        let layout = try Self.layout()
        let split = DiffSplitLayout(layout)
        // 左列从 -b 拖到 -f：b c d e f（上下文 e 也在，暂存时被忽略）。
        let left = split.rowsForRange(from: 2, to: 6, side: .left, in: layout)
        #expect(left == IndexSet([2, 3, 4, 6, 7]))
        #expect(layout.lineIDs(forRows: left) == Set([1, 2, 3, 6].map { GitDiffLineID(hunk: 0, line: $0) }))
        // 右列反向拖：B e F G H，空位跳过。
        let right = split.rowsForRange(from: 8, to: 2, side: .right, in: layout)
        #expect(right == IndexSet([5, 6, 8, 9, 10]))
        #expect(layout.lineIDs(forRows: right) == Set([4, 7, 8, 9].map { GitDiffLineID(hunk: 0, line: $0) }))
        // 跨过第二个 hunk 头：头不算，只要这一侧的行。
        let across = split.rowsForRange(from: 8, to: 11, side: .right, in: layout)
        #expect(across == IndexSet([10, 12, 13]))
        // 起止同一对 = 单击。
        #expect(split.rowsForRange(from: 0, to: 0, side: .left, in: layout) == IndexSet(integersIn: 0...10))
    }

    @Test("折叠行横跨两列、点它不选行；展开的上下文两侧同一行")
    func gapsSpan() throws {
        let layout = try Self.layout(options: DiffLayout.Options(expandable: true))
        // 第一个 hunk 从第 1 行开始：前面没有折叠；两块之间（新侧 8..<22）一段；末尾一段（行数未知）。
        let gapRows = layout.rows.indices.filter { layout.rows[$0].kind == .gap }
        #expect(gapRows.count == 2)
        let split = DiffSplitLayout(layout)
        for row in gapRows {
            let pair = Int(split.pairOfRow[row])
            #expect(split.isSpanning(pair, in: layout))
            #expect(split.rowsForClick(pair: pair, side: .left, in: layout).isEmpty)
        }
        let source = DiffSourceLines(lines: (1...30).map { "line \($0)" })
        let expanded = layout.expanded(source: source, revealed: IndexSet(integersIn: 8...9))
        let expandedSplit = DiffSplitLayout(expanded)
        let expandedRows = expanded.rows.indices.filter { expanded.rows[$0].kind == .expanded }
        #expect(expandedRows.count == 2)
        for row in expandedRows {
            let pair = expandedSplit.pairs[Int(expandedSplit.pairOfRow[row])]
            #expect(pair.left == pair.right)
        }
    }
}
