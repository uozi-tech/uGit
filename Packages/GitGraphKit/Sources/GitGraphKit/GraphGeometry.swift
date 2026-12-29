import Foundation

/// 行内坐标，原点在这一行的左上角，y 向下。
public struct GraphCoordinate: Sendable, Hashable {
    public var x: Double
    public var y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }
}

public enum GraphPathShape: Sendable, Hashable {
    case line(from: GraphCoordinate, to: GraphCoordinate)
    case curve(from: GraphCoordinate, control1: GraphCoordinate, control2: GraphCoordinate, to: GraphCoordinate)
}

/// 图谱的尺寸，以及从网格（泳道、行）到行内坐标的换算。
public struct GraphGeometry: Sendable, Hashable {
    public var rowHeight: Double = 34
    public var laneSpacing: Double = 16
    /// 第一条泳道的中心离左边多远。
    public var leftPadding: Double = 16
    /// 最右泳道的中心到文字的距离。
    public var textGap: Double = 18
    /// 第一条到最后一条泳道最多占这么宽；泳道再多就收窄间距，给文字留位置。
    public var maximumLanesWidth: Double = 288
    public var lineWidth: Double = 2
    public var nodeRadius: Double = 5
    /// 节点外圈挖空的宽度，以圆周为中线。
    public var nodeStrokeWidth: Double = 2.5
    public var currentBranchRingRadius: Double = 6
    public var currentBranchRingWidth: Double = 1.5

    public init() {}

    public static let standard = GraphGeometry()

    public func spacing(columnCount: Int) -> Double {
        guard columnCount > 1 else { return laneSpacing }
        return min(laneSpacing, maximumLanesWidth / Double(columnCount - 1))
    }

    public func x(lane: Int, columnCount: Int) -> Double {
        leftPadding + Double(lane) * spacing(columnCount: columnCount)
    }

    public func nodeCenter(_ vertex: GraphVertexLayout, columnCount: Int) -> GraphCoordinate {
        GraphCoordinate(x: x(lane: vertex.lane, columnCount: columnCount), y: rowHeight / 2)
    }

    /// 线段在 `rowIndex` 这一行坐标里的形状；一半在行外，由绘制时裁掉。
    ///
    /// 换道画成 S 形：两头竖直，在两行交界处走到中间，和上下的直线接得平顺。
    public func path(for segment: GraphSegment, inRow rowIndex: Int, columnCount: Int) -> GraphPathShape {
        func coordinate(_ point: GraphPoint) -> GraphCoordinate {
            GraphCoordinate(x: x(lane: point.lane, columnCount: columnCount), y: (Double(point.row - rowIndex) + 0.5) * rowHeight)
        }
        let from = coordinate(segment.from), to = coordinate(segment.to)
        guard segment.isCurve else { return .line(from: from, to: to) }
        let middle = (from.y + to.y) / 2
        return .curve(from: from, control1: GraphCoordinate(x: from.x, y: middle), control2: GraphCoordinate(x: to.x, y: middle), to: to)
    }

    /// 没接到父提交的线：从行中间画到行底。
    public func path(for continuation: GraphContinuation, columnCount: Int) -> GraphPathShape {
        let x = x(lane: continuation.lane, columnCount: columnCount)
        return .line(from: GraphCoordinate(x: x, y: rowHeight / 2), to: GraphCoordinate(x: x, y: rowHeight))
    }

    /// 一行文字的起点。
    public func descriptionLeadingPadding(for row: GraphRowLayout, columnCount: Int) -> Double {
        x(lane: row.maxLane ?? 0, columnCount: columnCount) + textGap
    }
}
