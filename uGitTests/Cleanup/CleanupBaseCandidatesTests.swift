import Foundation
import GitKit
import Testing
@testable import uGit

/// 基准下拉的候选排序（`CleanupBaseCandidates`）：像主干的在前，功能分支在后。
@Suite("清理的基准候选排序")
struct CleanupBaseCandidatesTests {
    private static func local(_ name: String, age: TimeInterval) -> GitBranch {
        GitBranch(refName: "refs/heads/\(name)", name: name, kind: .local, sha: "a",
                  committerDate: Date(timeIntervalSince1970: 1_000_000 - age))
    }

    private static func remote(_ name: String, remote: String = "origin", age: TimeInterval) -> GitBranch {
        GitBranch(refName: "refs/remotes/\(remote)/\(name)", name: name, kind: .remote(remote), sha: "b",
                  committerDate: Date(timeIntervalSince1970: 1_000_000 - age))
    }

    private static let remotes = [GitRemote(name: "upstream", url: "u"), GitRemote(name: "origin", url: "o")]

    @Test("约定名：默认分支的常用名在前（复用分支下拉的清单），再是长期开发分支的名字")
    func trunkNames() {
        #expect(CleanupBaseCandidates.trunkNames == ["main", "master", "develop", "dev", "trunk"])
        #expect(Array(CleanupBaseCandidates.trunkNames.prefix(2)) == BranchPickerFilter.conventionalDefaultNames)
    }

    @Test("最近有提交的功能分支不再排在主干前面：主干组在前，远端版本与本地版本挨着、优先的 remote 在前")
    func trunkFirst() {
        let branches = [
            Self.local("feature/search", age: 1), Self.remote("feature/search", age: 1),
            Self.local("_split_docs", age: 2),
            Self.local("dev", age: 50), Self.remote("dev", age: 40),
            Self.local("main", age: 100), Self.remote("main", age: 100), Self.remote("main", remote: "upstream", age: 100),
            Self.remote("wip", age: 3),
        ]
        let ordered = CleanupBaseCandidates.order(branches, remotes: Self.remotes, defaultName: nil)
        #expect(ordered.candidates == [
            "origin/main", "main", "upstream/main", "origin/dev", "dev",
            // 其余：优先的 remote → 本地 → 别的 remote，组内最近有提交的在前。
            "origin/feature/search", "origin/wip", "feature/search", "_split_docs",
        ])
        #expect(ordered.trunkCount == 5)
    }

    @Test("认出的默认分支排在最前，即使它不是约定名")
    func defaultNameFirst() {
        let branches = [Self.local("release", age: 10), Self.remote("release", age: 10), Self.local("main", age: 5), Self.local("topic", age: 1)]
        let ordered = CleanupBaseCandidates.order(branches, remotes: Self.remotes, defaultName: "release")
        #expect(ordered.candidates == ["origin/release", "release", "main", "topic"])
        #expect(ordered.trunkCount == 3)
    }

    @Test("没有像主干的分支：主干组为空，其余顺序不变")
    func noTrunk() {
        let branches = [Self.local("a", age: 2), Self.local("b", age: 1)]
        let ordered = CleanupBaseCandidates.order(branches, remotes: [], defaultName: nil)
        #expect(ordered.candidates == ["b", "a"])
        #expect(ordered.trunkCount == 0)
    }
}
