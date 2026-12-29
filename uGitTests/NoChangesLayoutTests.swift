import Foundation
import GitKit
import Testing
@testable import uGit

/// 「没有本地改动」页的版式判据（纯值）：竖向居中偏上、最近提交按栏高放几条、历史没读到时占位。
@Suite("没有本地改动的版式")
struct NoChangesLayoutTests {
    @Test("最近提交按栏高放 0…5 条：矮栏不放（只留建议），越高越多，建议越多越少")
    func recentCommitLimit() {
        #expect(NoChangesLayout.recentCommitLimit(height: 0, suggestionCount: 3) == 0, "还没量到栏高")
        #expect(NoChangesLayout.recentCommitLimit(height: 300, suggestionCount: 3) == 0)
        #expect(NoChangesLayout.recentCommitLimit(height: 2_000, suggestionCount: 5) == NoChangesLayout.maxRecentCommits)
        var previous = 0
        for height in stride(from: 200, through: 1_200, by: 20) {
            let limit = NoChangesLayout.recentCommitLimit(height: CGFloat(height), suggestionCount: 4)
            #expect(limit >= previous, "栏变高时条数不该变少（\(height)）")
            #expect((0...NoChangesLayout.maxRecentCommits).contains(limit))
            previous = limit
        }
        #expect(previous == NoChangesLayout.maxRecentCommits)
        for height in [460, 520, 600, 700] as [CGFloat] {
            #expect(NoChangesLayout.recentCommitLimit(height: height, suggestionCount: 5)
                    <= NoChangesLayout.recentCommitLimit(height: height, suggestionCount: 3))
        }
        // 放得下几条，估算的总高就不超过栏高（不靠滚动硬塞）。
        for count in 2...5 {
            for height in stride(from: 300, through: 900, by: 30) {
                let limit = NoChangesLayout.recentCommitLimit(height: CGFloat(height), suggestionCount: count)
                guard limit > 0 else { continue }
                let total = NoChangesLayout.verticalPadding * 2 + NoChangesLayout.headerHeight
                    + (NoChangesLayout.sectionSpacing + NoChangesLayout.sectionLabelHeight) * 2
                    + CGFloat(count) * NoChangesLayout.suggestionRowHeight + CGFloat(limit) * NoChangesLayout.commitRowHeight
                #expect(total <= CGFloat(height))
            }
        }
    }

    @Test("最近提交的状态：没提交 → 不显示；历史没读到 → 占位；读到 → 取前 5 条；读失败（空）→ 不显示")
    func recentCommitsState() {
        let commits = CommitFactory.commits(8)
        #expect(NoChangesRecentCommits.resolve(hasCommits: false, commits: commits, hasLoaded: true) == .hidden)
        #expect(NoChangesRecentCommits.resolve(hasCommits: true, commits: [], hasLoaded: false) == .loading)
        #expect(NoChangesRecentCommits.resolve(hasCommits: true, commits: [], hasLoaded: true) == .hidden)
        #expect(NoChangesRecentCommits.resolve(hasCommits: true, commits: commits, hasLoaded: true)
                == .loaded(Array(commits.prefix(5))))
        // 刷新中（旧列表还在）：继续显示旧的，不闪占位。
        #expect(NoChangesRecentCommits.resolve(hasCommits: true, commits: Array(commits.prefix(2)), hasLoaded: false)
                == .loaded(Array(commits.prefix(2))))
    }
}
