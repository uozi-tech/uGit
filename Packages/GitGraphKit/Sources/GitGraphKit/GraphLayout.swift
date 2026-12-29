import Foundation

/// 网格上的一个点：第几条泳道、第几行。
public struct GraphPoint: Sendable, Hashable {
    public var lane: Int
    public var row: Int

    public init(lane: Int, row: Int) {
        self.lane = lane
        self.row = row
    }
}

/// 相邻两行之间的一段线：`to.row == from.row + 1`。
public struct GraphSegment: Sendable, Hashable {
    public var from: GraphPoint
    public var to: GraphPoint
    public var colorIndex: Int

    public init(from: GraphPoint, to: GraphPoint, colorIndex: Int) {
        self.from = from
        self.to = to
        self.colorIndex = colorIndex
    }

    /// 换道的一段画成曲线。
    public var isCurve: Bool { from.lane != to.lane }
    public var paletteIndex: Int { GraphPalette.paletteIndex(for: colorIndex) }
}

/// 最后一行往下还没接到父提交的线（父提交没加载，或被过滤掉了）。
public struct GraphContinuation: Sendable, Hashable {
    public var lane: Int
    public var row: Int
    public var colorIndex: Int

    public init(lane: Int, row: Int, colorIndex: Int) {
        self.lane = lane
        self.row = row
        self.colorIndex = colorIndex
    }

    public var paletteIndex: Int { GraphPalette.paletteIndex(for: colorIndex) }
}

/// 一个提交的节点画在哪条泳道、什么颜色。
public struct GraphVertexLayout: Sendable, Hashable {
    public var lane: Int
    public var colorIndex: Int

    public init(lane: Int, colorIndex: Int) {
        self.lane = lane
        self.colorIndex = colorIndex
    }

    public var paletteIndex: Int { GraphPalette.paletteIndex(for: colorIndex) }
}

/// 画一行要用的全部内容。
public struct GraphRowLayout: Sendable, Hashable {
    public var row: Int
    public var vertex: GraphVertexLayout?
    public var isCurrentBranchTip: Bool
    /// 从上一行进来的和往下一行出去的线段，各有一半落在本行。
    public var segments: [GraphSegment]
    public var continuations: [GraphContinuation]

    public init(row: Int, vertex: GraphVertexLayout?, isCurrentBranchTip: Bool = false,
                segments: [GraphSegment] = [], continuations: [GraphContinuation] = []) {
        self.row = row
        self.vertex = vertex
        self.isCurrentBranchTip = isCurrentBranchTip
        self.segments = segments
        self.continuations = continuations
    }

    /// 本行的节点和线碰到的最右泳道，文字从它右边开始；什么都没有时为 `nil`。
    public var maxLane: Int? {
        var lanes = continuations.map(\.lane)
        if let vertex { lanes.append(vertex.lane) }
        for segment in segments { lanes.append(max(segment.from.lane, segment.to.lane)) }
        return lanes.max()
    }
}

/// 一批提交的布局结果，由 `GraphLayoutEngine` 逐行写入。
public struct GraphLayout: Sendable, Equatable {
    /// 每行一个节点，下标即行号。
    public internal(set) var vertices: [GraphVertexLayout] = []
    public internal(set) var currentBranchTipRows: [Bool] = []
    /// 按起点所在行升序。
    public internal(set) var segments: [GraphSegment] = []
    /// 都在最后一行。
    public internal(set) var continuations: [GraphContinuation] = []
    /// 用到过的泳道数。
    public internal(set) var columnCount = 0
    /// 每行往下出去的第一条线段在 `segments` 里的下标，取一行时不用扫全部线段。
    var segmentStarts: [Int] = []

    public var rowCount: Int { vertices.count }

    public static func build(_ commits: [GraphCommitInput]) -> GraphLayout {
        GraphLayoutEngine(commits: commits).layout
    }

    public func row(_ row: Int) -> GraphRowLayout {
        let isLast = row == rowCount - 1
        let start = segmentStarts[max(row - 1, 0)]
        let end = isLast ? segments.count : segmentStarts[row + 1]
        return GraphRowLayout(row: row, vertex: vertices[row], isCurrentBranchTip: currentBranchTipRows[row],
                              segments: Array(segments[start..<end]), continuations: isLast ? continuations : [])
    }
}
