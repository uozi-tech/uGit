import Foundation

/// 已结束的 PR 看哪一类。
public enum EndedPullRequestState: String, Sendable, Hashable, Codable, CaseIterable {
    case merged
    /// 关闭但没有合并。
    case closed

    public var pullRequestState: HostingPullRequest.State {
        switch self {
        case .merged: .merged
        case .closed: .closed
        }
    }
}

/// 分页读到的一页 PR。
public struct HostingPullRequestPage: Sendable, Hashable {
    /// 可能为空而后面还有（Gitea 一页里没有要的那一类）：到没到底只看 `nextCursor`。
    public var pullRequests: [HostingPullRequest]
    /// 下一页的游标，原样传回同一个客户端；nil 表示到底了。
    public var nextCursor: String?

    public init(pullRequests: [HostingPullRequest], nextCursor: String? = nil) {
        self.pullRequests = pullRequests
        self.nextCursor = nextCursor
    }
}
