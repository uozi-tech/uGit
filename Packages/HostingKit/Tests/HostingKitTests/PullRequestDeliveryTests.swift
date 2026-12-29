import Testing
@testable import HostingKit

/// 按分支交付 PR。和 tolo 原来做法的逐项对照在 tolo 的 `TestKernelDeliveryMatchesGo`。
@Suite("按分支交付 PR")
struct PullRequestDeliveryTests {
    @Test("草稿前缀的识别与去除")
    func draftPrefixes() {
        #expect("draft: a".isGitLabDraftTitle && "[Draft] a".isGitLabDraftTitle && "WIP a".isGitLabDraftTitle && !"Drafting".isGitLabDraftTitle)
        #expect("[wip] a".withoutDraftPrefix(gitLab: false) == "a")
        #expect("Draft: a".withoutDraftPrefix(gitLab: false) == "Draft: a", "Gitea 不认 Draft:")
        #expect("Draft: a".withoutDraftPrefix(gitLab: true) == "a")
        #expect("feat/a b".queryEscaped == "feat%2Fa+b")
    }

    @Test("检查结论：失败优先，其次等待")
    func checks() {
        var delivery = PullRequestDelivery(provider: "gitea", number: 1, url: "", title: "", state: "open", checksStatus: "", reviewDecision: "", updatedAt: "")
        delivery.settleChecks(pending: 0)
        #expect(delivery.checksStatus == "passing")
        delivery.settleChecks(pending: 1)
        #expect(delivery.checksStatus == "pending")
        delivery.failedChecks = [.init(name: "a", conclusion: "error", detailsUrl: "")]
        delivery.settleChecks(pending: 1)
        #expect(delivery.checksStatus == "failing")
    }
}
