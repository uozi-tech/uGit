import Foundation
import Testing
@testable import GitGraphKit

@Suite("Git Graph 过滤与搜索")
struct GraphFilterTests {
    /// main: m → a → r；feature: f → r；release 标签挂在 a 上。
    private var history: [GraphCommitInput] {
        [
            GraphCommitInput(
                sha: "f00d", parents: ["0001"],
                refs: [GraphRef(kind: .head, name: "feature/Login", fullName: "refs/heads/feature/Login")],
                summary: "Add login form", authorName: "Alice"
            ),
            GraphCommitInput(
                sha: "aaaa", parents: ["bbbb"],
                refs: [
                    GraphRef(kind: .head, name: "main", fullName: "refs/heads/main"),
                    GraphRef(kind: .remote, name: "origin/main", fullName: "refs/remotes/origin/main"),
                ],
                summary: "Fix crash", authorName: "Bob"
            ),
            GraphCommitInput(
                sha: "bbbb", parents: ["0001"],
                refs: [GraphRef(kind: .tag, name: "v1.0", fullName: "refs/tags/v1.0")],
                summary: "Release prep", authorName: "Bob"
            ),
            GraphCommitInput(sha: "0001", parents: ["outside"], summary: "Initial", authorName: "Carol"),
        ]
    }

    @Test("分支过滤：命中的提交加上全部祖先，不含兄弟分支")
    func branchFilterKeepsAncestors() {
        #expect(GraphFilter.branchVisibleSHAs(in: history, branchFilter: "main") == ["aaaa", "bbbb", "0001"])
        #expect(GraphFilter.branchVisibleSHAs(in: history, branchFilter: "feature") == ["f00d", "0001"])
    }

    @Test("分支过滤是不区分大小写的子串匹配，也匹配 tag 和远端分支，且忽略首尾空白")
    func branchFilterMatching() {
        #expect(GraphFilter.branchVisibleSHAs(in: history, branchFilter: "  LOGIN ") == ["f00d", "0001"])
        #expect(GraphFilter.branchVisibleSHAs(in: history, branchFilter: "v1") == ["bbbb", "0001"])
        #expect(GraphFilter.branchVisibleSHAs(in: history, branchFilter: "origin/") == ["aaaa", "bbbb", "0001"])
        #expect(GraphFilter.branchVisibleSHAs(in: history, branchFilter: "nothing") == [])
    }

    @Test("分支过滤为空时不过滤")
    func emptyBranchFilter() {
        #expect(GraphFilter.branchVisibleSHAs(in: history, branchFilter: "   ") == nil)
        #expect(GraphFilter.visibleCommits(history, searchText: "", branchFilter: "").map(\.sha) == ["f00d", "aaaa", "bbbb", "0001"])
    }

    @Test("搜索：SHA、标题、作者、引用名，不区分大小写")
    func searchFields() {
        let commit = history[1]
        #expect(GraphFilter.matchesSearch(commit, query: "AAA"))
        #expect(GraphFilter.matchesSearch(commit, query: "crash"))
        #expect(GraphFilter.matchesSearch(commit, query: "bob"))
        #expect(GraphFilter.matchesSearch(commit, query: "origin"))
        #expect(!GraphFilter.matchesSearch(commit, query: "alice"))
        // 引用的完整名不参与搜索。
        #expect(!GraphFilter.matchesSearch(commit, query: "refs/heads"))
        #expect(GraphFilter.matchesSearch(commit, query: " \n"))
    }

    @Test("搜索与分支过滤取交集并保持顺序")
    func combinedFilters() {
        let visible = GraphFilter.visibleCommits(history, searchText: "bob", branchFilter: "main")
        #expect(visible.map(\.sha) == ["aaaa", "bbbb"])
        let none = GraphFilter.visibleCommits(history, searchText: "alice", branchFilter: "main")
        #expect(none.isEmpty)
    }

    @Test("过滤后重新布局：被滤掉的父提交画成延伸出屏幕")
    func layoutAfterFiltering() {
        let visible = GraphFilter.visibleCommits(history, searchText: "bob", branchFilter: "")
        let layout = GraphLayout.build(visible)
        #expect(layout.rowCount == 2)
        #expect(layout.continuations == [GraphContinuation(lane: 0, row: 1, colorIndex: 0)])
    }
}
