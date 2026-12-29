import Foundation
import HostingKit

/// PR 的评审人一览：「已请求、还没审」的人 + 对话里审查过的人各自最新的结论。纯值，可单测。
///
/// 谁还没审看 PR 的 `requestedReviewers`，审过的结论从审查记录里读：
/// - 同一个人多次审查，取最后一次「批准 / 要求修改 / 已撤销」；只留过评论的（含只有行内评论、没写总结的），
///   在没有更明确的结论时才算「评论过」。
/// - 审过之后又被请求（重新请求审查）的人，按「等待审查」显示。
/// - 名单可能混着审查过的人时（Gitea，见 `requestedReviewersMayIncludeReviewed`），有结论的以结论为准；
///   审查记录还没读到就是「未知」，不先说成「等待审查」。
/// - PR 作者自己的审查不算（平台也不允许请作者审查）。
/// 顺序：先审查过的人（按第一次审查的先后），再是只被请求的人（按平台给的顺序）。
nonisolated struct PullRequestReviewer: Equatable, Identifiable, Sendable {
    enum Status: Equatable, Sendable {
        case requested
        case approved
        case changesRequested
        case commented
        case dismissed
        /// 审查记录还没读到，不知道审没审。
        case unknown
    }

    var user: HostingUser
    var status: Status

    var id: String { user.login.lowercased() }

    var isRequested: Bool { status == .requested }

    static func summarize(
        requested: [HostingUser],
        mayIncludeReviewed: Bool = false,
        comments: [HostingComment],
        reviewsLoaded: Bool = true,
        author: String?
    ) -> [PullRequestReviewer] {
        let authorKey = author?.lowercased()
        var order: [String] = []
        var latest: [String: PullRequestReviewer] = [:]
        for comment in comments {
            guard let user = comment.author else { continue }
            let status: Status
            switch comment.kind {
            case .comment: continue
            case .review(.approved): status = .approved
            case .review(.changesRequested): status = .changesRequested
            case .review(.dismissed): status = .dismissed
            case .review(.commented), .reviewComment: status = .commented
            }
            let key = user.login.lowercased()
            guard !key.isEmpty, key != authorKey else { continue }
            if let current = latest[key] {
                // 只评论不改变已有的明确结论。
                if status == .commented, current.status != .commented { continue }
            } else {
                order.append(key)
            }
            latest[key] = PullRequestReviewer(user: user, status: status)
        }
        for user in requested {
            let key = user.login.lowercased()
            guard !key.isEmpty else { continue }
            if latest[key] == nil {
                order.append(key)
            } else if mayIncludeReviewed {
                continue
            }
            latest[key] = PullRequestReviewer(user: user, status: mayIncludeReviewed && !reviewsLoaded ? .unknown : .requested)
        }
        return order.compactMap { latest[$0] }
    }
}
