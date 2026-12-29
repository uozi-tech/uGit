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
    /// 只放整数：泳道每行都要过一遍，几百条时比较字符串、增减引用计数会占掉大半时间。
    private struct Lane: Sendable {
        /// 在等的提交的编号（`awaitedIDs`），空位为 -1。
        var awaited: Int
        var colorIndex: Int
        /// 这条线在上一行从哪条泳道出发：合并另开的泳道从节点那里出来，其余就是它自己。
        var departure: Int

        static let free = Lane(awaited: -1, colorIndex: 0, departure: 0)
        var isFree: Bool { awaited < 0 }
    }

    /// 合并接到已有泳道上的那条线。
    private struct Join: Sendable {
        var departure: Int
        var target: Int
    }

    private var lanes: [Lane] = []
    private var joins: [Join] = []
    /// 有泳道在等的提交 → 编号；排到它时移除。
    private var awaitedIDs: [String: Int] = [:]
    private var nextID = 0
    /// 每种颜色有几条泳道在用。
    private var colorUses: [Int] = []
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
        layout.continuations = lanes.indices.filter { !lanes[$0].isFree }.map {
            GraphContinuation(lane: $0, row: rowCount - 1, colorIndex: lanes[$0].colorIndex)
        }
        return lastRowChanges ? previousCount - 1 : previousCount
    }

    private mutating func place(_ commit: GraphCommitInput) {
        let row = rowCount
        let id = awaitedIDs.removeValue(forKey: commit.sha)
        let arrival = id.flatMap { id in lanes.firstIndex { $0.awaited == id } }
        let lane = arrival ?? firstFreeLane()
        let colorIndex = arrival.map { lanes[$0].colorIndex } ?? unusedColor()

        connect(to: row, id: id, nodeLane: lane)
        layout.segmentStarts.append(layout.segments.count)
        layout.vertices.append(GraphVertexLayout(lane: lane, colorIndex: colorIndex))
        layout.currentBranchTipRows.append(commit.isCurrentBranchTip)
        layout.columnCount = max(layout.columnCount, lane + 1)

        var placed = 0
        for (index, parent) in commit.parents.enumerated() {
            // 坏数据里可能有重复的父提交或指向自己，跳过。
            if parent == commit.sha || commit.parents[..<index].contains(parent) { continue }
            defer { placed += 1 }
            let known = awaitedIDs[parent]
            if placed == 0 {
                occupy(lane, awaiting: known ?? register(parent), colorIndex: colorIndex, departure: lane)
            } else if let known, let target = lanes.firstIndex(where: { $0.awaited == known }) {
                joins.append(Join(departure: lane, target: target))
            } else {
                occupy(firstFreeLane(), awaiting: register(parent), colorIndex: unusedColor(), departure: lane)
            }
        }
        while let last = lanes.last, last.isFree { lanes.removeLast() }
    }

    /// 画上一行到这一行的线：等着这个提交的汇到节点并腾出泳道，其余直下。
    private mutating func connect(to row: Int, id: Int?, nodeLane: Int) {
        func segment(from departure: Int, to lane: Int, colorIndex: Int) -> GraphSegment {
            GraphSegment(from: GraphPoint(lane: departure, row: row - 1), to: GraphPoint(lane: lane, row: row), colorIndex: colorIndex)
        }
        // 先算接过去的线：下面会腾出泳道。
        let joined = joins.map { join in
            let target = lanes[join.target]
            return segment(from: join.departure, to: target.awaited == id ? nodeLane : join.target, colorIndex: target.colorIndex)
        }
        joins.removeAll(keepingCapacity: true)
        for index in lanes.indices {
            let lane = lanes[index]
            if lane.isFree { continue }
            if lane.awaited == id {
                layout.segments.append(segment(from: lane.departure, to: nodeLane, colorIndex: lane.colorIndex))
                colorUses[lane.colorIndex] -= 1
                lanes[index] = .free
            } else {
                layout.segments.append(segment(from: lane.departure, to: index, colorIndex: lane.colorIndex))
                lanes[index].departure = index
            }
        }
        layout.segments.append(contentsOf: joined)
    }

    private mutating func register(_ sha: String) -> Int {
        defer { nextID += 1 }
        awaitedIDs[sha] = nextID
        return nextID
    }

    private mutating func occupy(_ index: Int, awaiting id: Int, colorIndex: Int, departure: Int) {
        while lanes.count <= index { lanes.append(.free) }
        while colorUses.count <= colorIndex { colorUses.append(0) }
        lanes[index] = Lane(awaited: id, colorIndex: colorIndex, departure: departure)
        colorUses[colorIndex] += 1
        layout.columnCount = max(layout.columnCount, index + 1)
    }

    private func firstFreeLane() -> Int {
        lanes.firstIndex { $0.isFree } ?? lanes.count
    }

    /// 眼下没有泳道在用的最小颜色序号：并排的线颜色不同，分支结束后颜色可以再用。
    private func unusedColor() -> Int {
        colorUses.firstIndex(of: 0) ?? colorUses.count
    }
}
