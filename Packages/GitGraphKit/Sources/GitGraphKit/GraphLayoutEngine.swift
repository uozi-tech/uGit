import Foundation

/// 自上而下排泳道，每加载一批就接着往下排。
///
/// 每条泳道记着自己在等哪个提交。排到一个提交时：
/// 1. 等它的泳道都汇到其中最左的一条，节点放在那里；没有泳道等它（分支的最新提交）就占最左的空位。
/// 2. 第一个父提交接着用这条泳道和颜色；其余父提交已经有泳道在等就接过去，没有就另占一个空位、换一种颜色。
///
/// 泳道不左右移动，只在开头和汇合处换道。一行的结果只取决于它和上面的行，所以追加时旧的行里只有最后一行会变
/// （往下的那半截线补上了）。
public struct GraphLayoutEngine: Sendable {
    private struct Lane: Sendable {
        var awaited: String
        var colorIndex: Int
        /// 这条线在上一行从哪条泳道出发：合并另开的泳道从节点那里出来，其余就是它自己。
        var departure: Int
    }

    /// 合并接到已有泳道上的那条线。
    private struct Join: Sendable {
        var departure: Int
        var target: Int
    }

    private var lanes: [Lane?] = []
    private var joins: [Join] = []
    public private(set) var layout = GraphLayout()

    public init() {}

    public init(commits: [GraphCommitInput]) {
        append(commits)
    }

    public var rowCount: Int { layout.rowCount }

    /// 接着排一批提交。
    ///
    /// - Returns: 从哪一行起要重画；旧的行都没变时就是追加前的行数。
    @discardableResult
    public mutating func append(_ commits: [GraphCommitInput]) -> Int {
        let previousCount = rowCount
        guard !commits.isEmpty else { return previousCount }
        let lastRowChanges = !layout.continuations.isEmpty

        for commit in commits { place(commit) }
        layout.continuations = lanes.enumerated().compactMap { index, lane in
            lane.map { GraphContinuation(lane: index, row: rowCount - 1, colorIndex: $0.colorIndex) }
        }
        return lastRowChanges ? previousCount - 1 : previousCount
    }

    private mutating func place(_ commit: GraphCommitInput) {
        let row = rowCount
        let arriving = lanes.indices.filter { lanes[$0]?.awaited == commit.sha }
        let lane = arriving.first ?? firstFreeLane()
        let colorIndex = arriving.first.flatMap { lanes[$0]?.colorIndex } ?? unusedColor()

        connect(to: row, arriving: Set(arriving), nodeLane: lane)
        layout.segmentStarts.append(layout.segments.count)
        layout.vertices.append(GraphVertexLayout(lane: lane, colorIndex: colorIndex))
        layout.currentBranchTipRows.append(commit.isCurrentBranchTip)

        for index in arriving { lanes[index] = nil }
        joins.removeAll(keepingCapacity: true)
        layout.columnCount = max(layout.columnCount, lane + 1)

        // 坏数据里可能有重复的父提交或指向自己，跳过。
        var seen: Set<String> = [commit.sha]
        let parents = commit.parents.filter { seen.insert($0).inserted }
        if let first = parents.first {
            occupy(lane, with: Lane(awaited: first, colorIndex: colorIndex, departure: lane))
        }
        for parent in parents.dropFirst() {
            if let target = lanes.firstIndex(where: { $0?.awaited == parent }) {
                joins.append(Join(departure: lane, target: target))
            } else {
                occupy(firstFreeLane(), with: Lane(awaited: parent, colorIndex: unusedColor(), departure: lane))
            }
        }
        while let last = lanes.last, last == nil { lanes.removeLast() }
    }

    /// 画上一行到这一行的线：等着这个提交的汇到节点，其余直下。
    private mutating func connect(to row: Int, arriving: Set<Int>, nodeLane: Int) {
        func segment(from departure: Int, along index: Int, colorIndex: Int) -> GraphSegment {
            GraphSegment(from: GraphPoint(lane: departure, row: row - 1),
                         to: GraphPoint(lane: arriving.contains(index) ? nodeLane : index, row: row),
                         colorIndex: colorIndex)
        }
        for index in lanes.indices {
            guard let lane = lanes[index] else { continue }
            layout.segments.append(segment(from: lane.departure, along: index, colorIndex: lane.colorIndex))
            lanes[index]?.departure = index
        }
        for join in joins {
            guard let target = lanes[join.target] else { continue }
            layout.segments.append(segment(from: join.departure, along: join.target, colorIndex: target.colorIndex))
        }
    }

    private mutating func occupy(_ index: Int, with lane: Lane) {
        while lanes.count <= index { lanes.append(nil) }
        lanes[index] = lane
        layout.columnCount = max(layout.columnCount, index + 1)
    }

    private func firstFreeLane() -> Int {
        lanes.firstIndex { $0 == nil } ?? lanes.count
    }

    /// 眼下没有泳道在用的最小颜色序号：并排的线颜色不同，分支结束后颜色可以再用。
    private func unusedColor() -> Int {
        let used = Set(lanes.compactMap { $0?.colorIndex })
        return (0...used.count).first { !used.contains($0) } ?? used.count
    }
}
