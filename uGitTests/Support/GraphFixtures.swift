import Foundation
import GitGraphKit
import GitKit
import Observation
import SwiftUI
@testable import uGit

/// 图谱测试的合成数据：按 topo 序（子在父前）生成提交，带合并、分支芯片、tag。
enum GraphFixtures {
    static let signature = GitSignature(name: "Graph Tests", email: "graph@ugit.invalid",
                                        date: Date(timeIntervalSince1970: 1_767_225_600), timeZone: .gmt)

    /// `count` 个提交：主线 c0 → c1 → …；每 10 个有一个合并（第二父提交在 5 行之后，画出一段并行的泳道）；
    /// 每 50 个挂一个本地分支芯片，每 120 个挂一个 tag；c0 是当前分支 tip。
    static func commits(_ count: Int) -> [GitCommit] {
        (0..<count).map { index in
            var parents: [String] = []
            if index + 1 < count { parents.append("c\(index + 1)") }
            if index % 10 == 0, index + 5 < count { parents.append("c\(index + 5)") }
            var refs: [GitRef] = []
            if index == 0 { refs.append(.localBranch(name: "main", isHead: true)) }
            if index > 0, index % 50 == 0 { refs.append(.localBranch(name: "feature/\(index)", isHead: false)) }
            if index % 120 == 7 { refs.append(.tag("v\(index)")) }
            if index == 3 { refs.append(.remoteBranch(remote: "origin", branch: "main")) }
            return GitCommit(sha: "c\(index)", parents: parents, author: signature, committer: signature, refs: refs,
                             subject: "Commit number \(index) with a reasonably long subject line", body: "")
        }
    }

    static func snapshot(_ commits: [GitCommit], generation: Int = 1) -> GraphSnapshot {
        GraphSnapshot(commits: commits, layout: GraphLayout.build(commits.map(GraphModel.input)), generation: generation, firstAffectedRow: 0)
    }

    /// 把一份提交列表拆成「第一批 + 追加」两份快照（同一 generation，第二份由增量引擎追加得来）。
    static func batchedSnapshots(_ commits: [GitCommit], firstBatch: Int) -> (GraphSnapshot, GraphSnapshot) {
        var engine = GraphLayoutEngine(commits: commits.prefix(firstBatch).map(GraphModel.input))
        let first = GraphSnapshot(commits: Array(commits.prefix(firstBatch)), layout: engine.layout, generation: 1, firstAffectedRow: 0)
        let affected = engine.append(commits.dropFirst(firstBatch).map(GraphModel.input))
        let second = GraphSnapshot(commits: commits, layout: engine.layout, generation: 1, firstAffectedRow: affected)
        return (first, second)
    }
}

/// 驱动 `GraphTableView` 的宿主：换 `snapshot` 就像模型追加 / 重载。
@Observable
final class GraphTableHolder {
    var snapshot: GraphSnapshot
    var selectedSHA: String?
    var hidden = false
    var selections: [String] = []
    var needMoreCount = 0
    var activated: [String] = []
    @ObservationIgnored var menu: (GraphHitTarget) -> NSMenu? = { _ in nil }

    init(snapshot: GraphSnapshot) {
        self.snapshot = snapshot
    }
}

struct GraphTableHost: View {
    let holder: GraphTableHolder

    var body: some View {
        GraphTableView(
            snapshot: holder.snapshot,
            selectedSHA: holder.selectedSHA,
            onSelect: { holder.selections.append($0); holder.selectedSHA = $0 },
            onNeedMore: { holder.needMoreCount += 1 },
            menu: { holder.menu($0) },
            onActivate: { target in
                switch target {
                case .commit(let commit): holder.activated.append(commit.sha)
                case .ref(let ref, _): holder.activated.append(ref.displayName)
                case .worktree(let tip, _): holder.activated.append(tip.path)
                }
            }
        )
        .environment(\.appKitScreenHidden, holder.hidden)
    }
}
