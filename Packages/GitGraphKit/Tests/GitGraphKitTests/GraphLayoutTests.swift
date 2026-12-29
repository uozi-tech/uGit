import Foundation
import Testing
@testable import GitGraphKit

@Suite("Git Graph 布局")
struct GraphLayoutTests {
    private func lanes(_ layout: GraphLayout) -> [Int] { layout.vertices.map(\.lane) }
    private func colors(_ layout: GraphLayout) -> [Int] { layout.vertices.map(\.colorIndex) }

    @Test("线性历史：一条泳道、一种颜色、全是直线")
    func linear() {
        let layout = GraphLayout.build(GraphSamples.commits("a: b\nb: c\nc:"))
        #expect(lanes(layout) == [0, 0, 0])
        #expect(colors(layout) == [0, 0, 0])
        #expect(layout.columnCount == 1)
        #expect(layout.segments.count == 2)
        #expect(layout.segments.allSatisfy { !$0.isCurve })
        #expect(layout.continuations.isEmpty)
    }

    @Test("分支 + 合并：第二个父提交另开一条泳道换一种颜色，到分叉点汇回")
    func branchAndMerge() {
        let layout = GraphLayout.build(GraphSamples.commits("m: a f\na: r\nf: r\nr:"))
        #expect(lanes(layout) == [0, 0, 1, 0])
        #expect(colors(layout) == [0, 0, 1, 0])
        #expect(layout.segments.filter(\.isCurve) == [
            GraphSegment(from: GraphPoint(lane: 0, row: 0), to: GraphPoint(lane: 1, row: 1), colorIndex: 1),
            GraphSegment(from: GraphPoint(lane: 1, row: 2), to: GraphPoint(lane: 0, row: 3), colorIndex: 1),
        ])
    }

    @Test("章鱼合并：三个父提交各占一条泳道，颜色各不相同")
    func octopusMerge() {
        let layout = GraphLayout.build(GraphSamples.commits("m: a b c\na: r\nb: r\nc: r\nr:"))
        #expect(lanes(layout) == [0, 0, 1, 2, 0])
        #expect(Set(layout.segments.filter { $0.from.row == 0 }.map(\.colorIndex)) == [0, 1, 2])
        #expect(layout.columnCount == 3)
    }

    @Test("交叉合并：已有泳道在等的父提交直接接过去，不另开泳道")
    func crissCross() {
        let layout = GraphLayout.build(GraphSamples.commits("x: a b\ny: b a\na: r\nb: r\nr:"))
        #expect(layout.rowsReached(from: 0) == [2, 3])
        #expect(layout.rowsReached(from: 1) == [2, 3])
        // x 的两条加 y 自己的一条；y 的第二个父提交借用 x 那条。
        #expect(layout.columnCount == 3)
    }

    @Test("父提交不在已加载集合：线一直画到最后一行，并给出延伸标记")
    func parentsOutsideLoadedSet() {
        let layout = GraphLayout.build(GraphSamples.commits("a: gone\nb: c\nc:"))
        #expect(layout.segments.filter { $0.from.lane == 0 && $0.to.lane == 0 }.map(\.from.row) == [0, 1])
        #expect(layout.continuations == [GraphContinuation(lane: 0, row: 2, colorIndex: 0)])
    }

    @Test("合并的第二个父提交在集合外：另开一条泳道延伸出屏幕")
    func mergeWithOffscreenParent() {
        let layout = GraphLayout.build(GraphSamples.commits("m: a gone\na:"))
        #expect(layout.continuations == [GraphContinuation(lane: 1, row: 1, colorIndex: 1)])
    }

    @Test("分支结束后，泳道和颜色给下一条分支用")
    func colourReuseAfterBranchEnds() {
        let layout = GraphLayout.build(GraphSamples.commits("m: a f\nf: a\na: b g\ng: b\nb:"))
        #expect(lanes(layout) == [0, 1, 0, 1, 0])
        #expect(colors(layout) == [0, 1, 0, 1, 0])
        #expect(layout.columnCount == 2)
    }

    @Test("随机历史：每个提交顺着线正好走到它的父提交，不多不少", arguments: 0..<60)
    func linesConnectParents(seed: Int) {
        let commits = GraphSamples.random(seed: UInt64(seed), count: 60)
        let layout = GraphLayout.build(commits)
        for (row, commit) in commits.enumerated() {
            let expected = Set(commit.parents.compactMap { parent in commits.firstIndex { $0.sha == parent } })
            #expect(layout.rowsReached(from: row) == expected, "第 \(row) 行")
        }
    }

    @Test("随机历史：并排的泳道颜色不同，线不越界", arguments: 0..<20)
    func parallelLanesDiffer(seed: Int) {
        let layout = GraphLayout.build(GraphSamples.random(seed: UInt64(seed), count: 60))
        for (row, segments) in Dictionary(grouping: layout.segments, by: \.to.row) {
            let colorByLane = Dictionary(grouping: segments.filter { $0.to.lane != layout.vertices[row].lane }, by: \.to.lane)
                .mapValues { Set($0.map(\.colorIndex)) }
            #expect(colorByLane.values.allSatisfy { $0.count == 1 })
            #expect(Set(colorByLane.values).count == colorByLane.count, "第 \(row) 行有两条泳道同色")
        }
        #expect(layout.segments.allSatisfy { max($0.from.lane, $0.to.lane) < layout.columnCount })
    }

    @Test("颜色序号超过调色板时循环使用")
    func colourIndicesBeyondPalette() {
        let parents = (0..<12).map { "p\($0)" }.joined(separator: " ")
        let layout = GraphLayout.build(GraphSamples.commits("m: \(parents)\nz:"))
        #expect(Set(layout.continuations.map(\.colorIndex)) == Set(0..<12))
        #expect(layout.continuations.allSatisfy { $0.paletteIndex < GraphPalette.colorCount })
    }

    @Test("每条线段只跨相邻两行，按起点行升序")
    func segmentsSpanOneRow() {
        let layout = GraphLayout.build(GraphSamples.random(seed: 7, count: 200))
        #expect(layout.segments.allSatisfy { $0.to.row == $0.from.row + 1 })
        #expect(zip(layout.segments, layout.segments.dropFirst()).allSatisfy { $0.from.row <= $1.from.row })
    }

    @Test("行视图：进出本行的线段、节点、当前分支 tip；延伸标记只在最后一行")
    func rowView() {
        var commits = GraphSamples.random(seed: 3, count: 40)
        commits[0].isCurrentBranchTip = true
        let layout = GraphLayout.build(commits)
        for index in 0..<layout.rowCount {
            let row = layout.row(index)
            #expect(row.vertex == layout.vertices[index])
            #expect(row.segments == layout.segments.filter { $0.from.row == index || $0.to.row == index })
            #expect(row.isCurrentBranchTip == (index == 0))
            #expect(row.continuations == (index == 39 ? layout.continuations : []))
        }
    }

    @Test("最右泳道算上进出本行的线")
    func maxLaneCoversTouchingLines() {
        let layout = GraphLayout.build(GraphSamples.commits("m: a f\na: r\nf: r\nr:\nz:"))
        #expect((0..<5).map { layout.row($0).maxLane } == [1, 1, 1, 1, 0])
        #expect(GraphRowLayout(row: 0, vertex: nil).maxLane == nil)
    }

    @Test("空输入")
    func emptyInput() {
        let layout = GraphLayout.build([])
        #expect(layout.rowCount == 0)
        #expect(layout.columnCount == 0)
        #expect(layout.segments.isEmpty)
    }

    @Test("单独的根提交只放节点、不画线")
    func orphanRootDrawsNoLine() {
        let layout = GraphLayout.build(GraphSamples.commits("a:\nb:"))
        #expect(lanes(layout) == [0, 0])
        #expect(layout.segments.isEmpty)
        #expect(layout.continuations.isEmpty)
    }

    @Test("坏数据不卡死：父提交排在前面、指向自己、重复的父提交")
    func malformedInputTerminates() {
        let reversed = GraphLayout.build(GraphSamples.commits("b:\na: b"))
        #expect(reversed.continuations.count == 1)
        let looped = GraphLayout.build(GraphSamples.commits("a: a b b\nb:"))
        #expect(looped.segments == [GraphSegment(from: GraphPoint(lane: 0, row: 0), to: GraphPoint(lane: 0, row: 1), colorIndex: 0)])
    }
}
