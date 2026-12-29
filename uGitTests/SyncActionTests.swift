import GitKit
import Testing
@testable import uGit

/// 同步按钮主操作的状态表（纯函数），照 GitHub Desktop 的 push-pull-button 与 `getCurrentBranchForcePushState`。
@Suite("同步按钮的主操作")
struct SyncActionTests {
    private func resolve(
        remotes: Bool = true, branch: String? = "main", upstream: Bool = true, defaultRemote: String? = "origin",
        ahead: Int? = nil, behind: Int? = nil, rewrote: Bool = false
    ) -> SyncAction? {
        let tracking = ahead.map { GitBranchStatus.AheadBehind(ahead: $0, behind: behind ?? 0) }
        return SyncAction.resolve(
            hasRemotes: remotes, branch: branch, hasUpstream: upstream, defaultRemote: defaultRemote,
            aheadBehind: tracking,
            forcePush: ForcePushState.resolve(aheadBehind: tracking, rewroteUpstream: rewrote)
        )
    }

    @Test("没有 remote / 分离头指针：没有主操作；没有上游：发布到默认 remote")
    func unavailableAndPublish() {
        #expect(resolve(remotes: false) == nil)
        #expect(resolve(branch: nil) == nil)
        #expect(resolve(upstream: false) == .publish(remote: "origin"))
        #expect(resolve(upstream: false, defaultRemote: nil) == nil)
    }

    @Test("同步：获取；只领先：推送；只落后：拉取（只显示 ↓）")
    func simpleStates() {
        #expect(resolve() == .fetch)
        #expect(resolve(ahead: 0, behind: 0) == .fetch)
        #expect(resolve(ahead: 2, behind: 0) == .push(ahead: 2))
        #expect(resolve(ahead: 0, behind: 3) == .pull(behind: 3, ahead: 0))
    }

    @Test("分叉且看不出是本地改写：拉取并带两边计数；是本地改写：强制推送")
    func diverged() {
        #expect(resolve(ahead: 2, behind: 3) == .pull(behind: 3, ahead: 2))
        #expect(resolve(ahead: 2, behind: 3, rewrote: true) == .forcePush(ahead: 2))
    }

    @Test("ForcePushState：只有分叉才可用；reflog 证据决定是否推荐；上游不存在（gone）不可用")
    func forcePushState() {
        func state(_ ahead: Int, _ behind: Int, _ rewrote: Bool) -> ForcePushState {
            ForcePushState.resolve(aheadBehind: GitBranchStatus.AheadBehind(ahead: ahead, behind: behind), rewroteUpstream: rewrote)
        }
        #expect(ForcePushState.resolve(aheadBehind: nil, rewroteUpstream: true) == .notAvailable)
        #expect(state(1, 0, true) == .notAvailable)
        #expect(state(0, 1, true) == .notAvailable)
        #expect(state(1, 1, false) == .available)
        #expect(state(1, 1, true) == .recommended)
    }
}
