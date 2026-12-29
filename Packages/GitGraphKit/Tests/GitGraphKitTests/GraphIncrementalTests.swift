import Foundation
import Testing
@testable import GitGraphKit

@Suite("Git Graph 增量布局")
struct GraphIncrementalTests {
    @Test("任意切分点分批追加 == 一次性布局", arguments: 0..<20)
    func appendMatchesFullBuild(seed: Int) {
        let commits = GraphSamples.random(seed: UInt64(seed), count: 40)
        let full = GraphLayout.build(commits)
        for cut in 0...commits.count {
            var engine = GraphLayoutEngine(commits: Array(commits.prefix(cut)))
            engine.append(Array(commits.dropFirst(cut)))
            #expect(engine.layout == full, "切在 \(cut)")
        }
        var oneByOne = GraphLayoutEngine()
        for commit in commits { oneByOne.append([commit]) }
        #expect(oneByOne.layout == full)
    }

    @Test("返回的行之前逐行不变", arguments: 0..<20)
    func rowsBeforeFirstAffectedRowAreStable(seed: Int) {
        let commits = GraphSamples.random(seed: UInt64(seed), count: 40)
        for cut in 1..<commits.count {
            var engine = GraphLayoutEngine(commits: Array(commits.prefix(cut)))
            let before = engine.layout
            let affected = engine.append(Array(commits.dropFirst(cut)))
            #expect(affected == cut || affected == cut - 1)
            for row in 0..<affected { #expect(engine.layout.row(row) == before.row(row), "切在 \(cut)，第 \(row) 行") }
        }
    }

    @Test("父提交随下一批加载进来：延伸标记消失，线接到父提交")
    func offscreenParentResolvedByNextBatch() {
        var engine = GraphLayoutEngine(commits: GraphSamples.commits("a: b"))
        #expect(engine.layout.continuations.count == 1)
        #expect(engine.append(GraphSamples.commits("b:")) == 0)
        #expect(engine.layout.continuations.isEmpty)
        #expect(engine.layout.rowsReached(from: 0) == [1])
    }

    @Test("一行等着两个分批到来的父提交；同一个父提交被多行等着")
    func parentsArriveInSeparateBatches() {
        var engine = GraphLayoutEngine(commits: GraphSamples.commits("m: a b\nn: b"))
        engine.append(GraphSamples.commits("a:"))
        #expect(engine.layout.rowsReached(from: 0) == [2])
        engine.append(GraphSamples.commits("b:"))
        #expect(engine.layout.rowsReached(from: 0) == [2, 3])
        #expect(engine.layout.rowsReached(from: 1) == [3])
    }

    @Test("后面的批次里出现重复 SHA：线接到先出现的那一行，重复的只放节点，不崩溃")
    func duplicateAcrossBatches() {
        var engine = GraphLayoutEngine(commits: GraphSamples.commits("a: b\nb:"))
        engine.append(GraphSamples.commits("b:"))
        #expect(engine.rowCount == 3)
        #expect(engine.layout.rowsReached(from: 0) == [1])
    }

    @Test("没有未接上的线时，追加不影响旧的行")
    func closedHistoryOnlyAffectsTail() {
        var engine = GraphLayoutEngine(commits: GraphSamples.commits("a: b\nb:"))
        #expect(engine.append(GraphSamples.commits("c:")) == 2)
    }

    @Test("追加空批次不改变布局")
    func appendingNothing() {
        var engine = GraphLayoutEngine(commits: GraphSamples.commits("a: b"))
        let before = engine.layout
        #expect(engine.append([]) == 1)
        #expect(engine.layout == before)
    }

    @Test("当前分支 tip 标记随批次保留")
    func tipFlagsSurviveAppend() {
        var engine = GraphLayoutEngine(commits: [GraphCommitInput(sha: "a", parents: ["b"], isCurrentBranchTip: true)])
        engine.append(GraphSamples.commits("b:"))
        #expect(engine.layout.currentBranchTipRows == [true, false])
    }
}
