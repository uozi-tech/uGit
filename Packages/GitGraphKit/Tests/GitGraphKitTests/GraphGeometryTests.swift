import Foundation
import Testing
@testable import GitGraphKit

@Suite("Git Graph 几何与配色")
struct GraphGeometryTests {
    private let geometry = GraphGeometry.standard

    @Test("泳道等距排开；太多时收窄间距，总宽不超过上限")
    func laneX() {
        #expect(geometry.x(lane: 0, columnCount: 1) == geometry.leftPadding)
        #expect(geometry.x(lane: 2, columnCount: 3) == geometry.leftPadding + 2 * geometry.laneSpacing)
        #expect(abs(geometry.x(lane: 199, columnCount: 200) - geometry.leftPadding - geometry.maximumLanesWidth) < 0.001)
    }

    @Test("同泳道画直线，从上一行中心到下一行中心")
    func straightLine() {
        let segment = GraphSegment(from: GraphPoint(lane: 1, row: 4), to: GraphPoint(lane: 1, row: 5), colorIndex: 0)
        let x = geometry.x(lane: 1, columnCount: 2), height = geometry.rowHeight
        #expect(geometry.path(for: segment, inRow: 4, columnCount: 2)
            == .line(from: GraphCoordinate(x: x, y: height / 2), to: GraphCoordinate(x: x, y: height * 1.5)))
        #expect(geometry.path(for: segment, inRow: 5, columnCount: 2)
            == .line(from: GraphCoordinate(x: x, y: -height / 2), to: GraphCoordinate(x: x, y: height / 2)))
    }

    @Test("换道画曲线：两头竖直，控制点在两行交界处")
    func curve() {
        let segment = GraphSegment(from: GraphPoint(lane: 0, row: 0), to: GraphPoint(lane: 1, row: 1), colorIndex: 0)
        let left = geometry.x(lane: 0, columnCount: 2), right = geometry.x(lane: 1, columnCount: 2), height = geometry.rowHeight
        #expect(geometry.path(for: segment, inRow: 0, columnCount: 2) == .curve(
            from: GraphCoordinate(x: left, y: height / 2), control1: GraphCoordinate(x: left, y: height),
            control2: GraphCoordinate(x: right, y: height), to: GraphCoordinate(x: right, y: height * 1.5)))
    }

    @Test("延伸标记从行中间画到行底")
    func continuationPath() {
        let path = geometry.path(for: GraphContinuation(lane: 0, row: 9, colorIndex: 0), columnCount: 1)
        #expect(path == .line(from: GraphCoordinate(x: geometry.leftPadding, y: geometry.rowHeight / 2),
                              to: GraphCoordinate(x: geometry.leftPadding, y: geometry.rowHeight)))
    }

    @Test("文字起点跟着本行最右的泳道")
    func descriptionPadding() {
        let near = GraphRowLayout(row: 0, vertex: GraphVertexLayout(lane: 0, colorIndex: 0))
        let far = GraphRowLayout(row: 0, vertex: GraphVertexLayout(lane: 0, colorIndex: 0),
                                 continuations: [GraphContinuation(lane: 2, row: 0, colorIndex: 1)])
        #expect(geometry.descriptionLeadingPadding(for: near, columnCount: 3) == geometry.leftPadding + geometry.textGap)
        #expect(geometry.descriptionLeadingPadding(for: far, columnCount: 3) == geometry.x(lane: 2, columnCount: 3) + geometry.textGap)
    }

    @Test("调色板：颜色互不相同，序号循环")
    func palette() {
        #expect(Set(GraphPalette.hexColors).count == GraphPalette.colorCount)
        #expect(GraphPalette.paletteIndex(for: GraphPalette.colorCount + 1) == 1)
    }
}
