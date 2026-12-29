import Foundation
import GitKit

/// 建 PR 前的「源分支相对目标分支有没有新提交」。没有就不让建：GitHub 会拒绝（No commits between …），
/// Gitea 会建出一个空 PR。
///
/// PR 比的是远端上的两个分支，所以两边都用远端跟踪分支比：源 = 当前分支的上游（`origin/dev`，fork 流程里是
/// 推到的那个 remote），目标 = 托管仓库那个 remote 上的目标分支（`upstream/main`）。数字来自上次 fetch / push，
/// 本地缺哪一边（没 fetch 过目标分支）就返回 nil：不知道，交给平台判断。
enum PullRequestBranchDiff {
    /// `headRef` 上有、`baseRef` 上没有的提交数；比不了为 nil。
    static func commitsAhead(headRef: String, baseRef: String, client: GitClient, repository: URL) async -> Int? {
        guard !headRef.isEmpty, !baseRef.isEmpty else { return nil }
        return try? await client.aheadBehind(ours: headRef, theirs: baseRef, in: repository).ahead
    }

    /// 目标 remote 上的分支（`<remote>/<branch>`）。
    static func remoteRef(_ remote: String, _ branch: String) -> String {
        "\(remote)/\(branch)"
    }

    static func noChangesMessage(head: String, base: String) -> String {
        String(localized: "\(head) 相对 \(base) 没有新的提交，没有可以合并的内容，不能创建 PR。")
    }
}

extension RepositoryHostingModel {
    /// 当前分支（已推送的上游）相对目标分支 `base` 的新提交数；没有上游、本地缺目标分支等比不了时为 nil。
    func currentBranchCommitsAhead(of base: String) async -> Int? {
        guard let repository, let context, let upstream = repository.status?.branch.upstream else { return nil }
        return await PullRequestBranchDiff.commitsAhead(
            headRef: upstream,
            baseRef: PullRequestBranchDiff.remoteRef(context.target.remoteName, base),
            client: repository.client,
            repository: repository.root
        )
    }
}
