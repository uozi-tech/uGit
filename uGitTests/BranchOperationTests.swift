import Foundation
import GitKit
import Testing
@testable import uGit

@Suite("合并 / 压缩合并 / 变基前的选分支")
struct BranchOperationTests {
    @Test("合并预览文案：已是最新不能开始；干净 / 快进 / 冲突 / 判断不了 / 没有共同历史")
    func mergeSummary() {
        func describe(_ ahead: Int, _ behind: Int, _ mergeability: GitMergeability?) -> BranchOperationSummary {
            BranchOperationSummary.describe(.merge, preview: GitBranchPreview(ahead: ahead, behind: behind, mergeability: mergeability),
                                            current: "main", target: "feature")
        }
        let upToDate = describe(3, 0, nil)
        #expect(upToDate.text.contains("已是最新"))
        #expect(!upToDate.canStart)

        #expect(describe(1, 2, .clean) == BranchOperationSummary(text: "将把 2 个提交合并进 main，不会有冲突", tone: .success, canStart: true))
        #expect(describe(0, 2, .clean).text == "将把 2 个提交合并进 main（快进）")
        #expect(describe(1, 2, .conflicts(["a.txt"])) == BranchOperationSummary(text: "将把 2 个提交合并进 main，会有冲突：a.txt", tone: .warning, canStart: true))
        #expect(describe(1, 2, .conflicts(["a.txt", "b.txt"])).text == "将把 2 个提交合并进 main，会有冲突：2 个文件")
        // git < 2.38 或 merge-tree 失败：只给计数。
        #expect(describe(1, 2, .unknown) == BranchOperationSummary(text: "将把 2 个提交合并进 main", tone: .neutral, canStart: true))
        let unrelated = describe(1, 2, .unrelatedHistories)
        #expect(unrelated.tone == .warning)
        #expect(!unrelated.canStart)
    }

    @Test("压缩合并与变基的文案")
    func squashAndRebaseSummary() {
        let squash = BranchOperationSummary.describe(.squashMerge, preview: GitBranchPreview(ahead: 0, behind: 4, mergeability: .clean),
                                                     current: "main", target: "feature")
        #expect(squash.text == "将把 4 个提交压缩合并进 main，不会有冲突")

        func rebase(_ ahead: Int, _ behind: Int) -> BranchOperationSummary {
            BranchOperationSummary.describe(.rebase, preview: GitBranchPreview(ahead: ahead, behind: behind), current: "feature", target: "main")
        }
        #expect(!rebase(2, 0).canStart)
        #expect(rebase(0, 3).text == "将把 feature 快进 3 个提交，与 main 一致")
        #expect(rebase(2, 3).text == "将把 feature 的 2 个提交放到 main 之上（main 有 3 个新提交）")
        #expect(rebase(2, 3).canStart)
        #expect(BranchOperation.rebase.checksConflicts == false)
        #expect(BranchOperation.merge.checksConflicts && BranchOperation.squashMerge.checksConflicts)
    }

    private static func local(_ name: String, head: Bool = false, upstream: String? = nil) -> GitBranch {
        GitBranch(refName: "refs/heads/\(name)", name: name, kind: .local, sha: "a", isHead: head, upstream: upstream)
    }

    private static func remote(_ name: String) -> GitBranch {
        GitBranch(refName: "refs/remotes/origin/\(name)", name: name, kind: .remote("origin"), sha: "b")
    }

    @Test("候选：去掉当前分支；从分支行发起时目标即使被分组藏起来也列出并预选；过滤照常生效")
    func candidates() {
        let branches = [
            Self.local("main", upstream: "origin/main"),
            Self.local("feature", head: true, upstream: "origin/feature"),
            Self.remote("main"),
            Self.remote("feature"),
        ]
        let plain = ChooseBranchCandidates.make(branches: branches, recentNames: [], defaultName: "main", preselected: nil, query: "")
        #expect(plain.defaultBranch?.refName == "refs/heads/main")
        #expect(plain.other.map(\.displayName) == ["origin/feature"])  // 当前分支的上游没有别的本地分支跟踪，照常列出
        #expect(ChooseBranchCandidates.initialSelection(preselected: nil, result: plain)?.refName == "refs/heads/main")

        // origin/main 有本地跟踪分支，分组规则会藏起来；从它的行发起时要能选到。
        let target = Self.remote("main")
        let fromRow = ChooseBranchCandidates.make(branches: branches, recentNames: [], defaultName: "main", preselected: target, query: "")
        #expect(fromRow.other.first?.refName == "refs/remotes/origin/main")
        #expect(ChooseBranchCandidates.initialSelection(preselected: target, result: fromRow)?.refName == "refs/remotes/origin/main")
        let filtered = ChooseBranchCandidates.make(branches: branches, recentNames: [], defaultName: "main", preselected: target, query: "zzz")
        #expect(filtered.isEmpty)

        // 当前分支就是默认分支：不预选任何分支。
        let onMain = [Self.local("main", head: true), Self.local("topic")]
        let result = ChooseBranchCandidates.make(branches: onMain, recentNames: [], defaultName: "main", preselected: nil, query: "")
        #expect(result.defaultBranch == nil)
        #expect(result.other.map(\.name) == ["topic"])
        #expect(ChooseBranchCandidates.initialSelection(preselected: nil, result: result) == nil)
    }
}
