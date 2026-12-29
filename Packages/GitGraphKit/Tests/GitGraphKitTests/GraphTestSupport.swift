import Foundation
@testable import GitGraphKit

/// 固定种子的随机数（SplitMix64），失败时能重现。
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    init(seed: UInt64) { state = seed }

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
}

enum GraphSamples {
    /// `"a: b c"` 一行一个提交：冒号后面是父提交。
    static func commits(_ text: String) -> [GraphCommitInput] {
        text.split(separator: "\n").map { line in
            let parts = line.split(separator: ":", omittingEmptySubsequences: false)
            return GraphCommitInput(sha: parts[0].trimmingCharacters(in: .whitespaces),
                                    parents: parts.count > 1 ? parts[1].split(separator: " ").map(String.init) : [])
        }
    }

    /// 随机历史，子提交在父提交之前；约一成的父提交不在集合里，带合并、章鱼合并和多个根。
    static func random(seed: UInt64, count: Int) -> [GraphCommitInput] {
        var generator = SeededGenerator(seed: seed)
        return (0..<count).map { row in
            let roll = Int.random(in: 0..<20, using: &generator)
            let parentCount = roll == 0 ? 0 : roll < 14 ? 1 : roll < 19 ? 2 : 3
            let parents = (0..<parentCount).map { _ in
                Int.random(in: 0..<10, using: &generator) == 0 ? "missing\(Int.random(in: 0..<5, using: &generator))"
                    : "c\(row + Int.random(in: 1...8, using: &generator))"
            }
            return GraphCommitInput(sha: "c\(row)", parents: parents)
        }
    }
}

extension GraphLayout {
    /// 从一个节点顺着线往下走，碰到节点就停，返回到达的行；走到最后一行还没碰到节点的不算。
    func rowsReached(from row: Int) -> Set<Int> {
        var reached = Set<Int>()
        var points = Set([vertices[row].lane])
        var current = row
        while !points.isEmpty, current < rowCount - 1 {
            let next = segments.filter { $0.from.row == current && points.contains($0.from.lane) }.map(\.to.lane)
            current += 1
            points = Set(next)
            if points.remove(vertices[current].lane) != nil { reached.insert(current) }
        }
        return reached
    }
}
