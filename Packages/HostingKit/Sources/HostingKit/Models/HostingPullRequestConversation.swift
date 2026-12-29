import Foundation

/// Issue / PR 对话里的一条：普通评论（Issue 只有这一种），或 PR 的审查结论、代码行上的审查评论。
public struct HostingComment: Sendable, Hashable, Codable, Identifiable {
    public enum ReviewState: String, Sendable, Hashable, Codable {
        case approved
        case changesRequested
        /// 只留了评论，没有批准 / 要求修改。
        case commented
        case dismissed
    }

    public enum Kind: Sendable, Hashable, Codable {
        /// 普通评论（Issue 与 PR 共用的 issue comment）。
        case comment
        /// 一次审查的结论（可能带总结正文）。
        case review(ReviewState)
        /// 审查里针对某个文件某一行的评论；`line` 平台没给（改动已过期）时为 nil。
        case reviewComment(path: String, line: Int?)
    }

    /// 三类评论各有一套平台 id，这里加前缀拼成对话内唯一的 id（`comment-12`、`review-3`、`review-comment-7`）。
    public var id: String
    public var kind: Kind
    public var author: HostingUser?
    /// Markdown 原文。
    public var body: String
    public var createdAt: Date?
    public var htmlURL: URL?

    public init(
        id: String,
        kind: Kind = .comment,
        author: HostingUser? = nil,
        body: String,
        createdAt: Date? = nil,
        htmlURL: URL? = nil
    ) {
        self.id = id
        self.kind = kind
        self.author = author
        self.body = body
        self.createdAt = createdAt
        self.htmlURL = htmlURL
    }

    /// 按时间先后排（时间相同或缺失时保持原顺序）。
    static func chronological(_ comments: [HostingComment]) -> [HostingComment] {
        comments.enumerated().sorted { left, right in
            let leftDate = left.element.createdAt ?? .distantPast
            let rightDate = right.element.createdAt ?? .distantPast
            return leftDate == rightDate ? left.offset < right.offset : leftDate < rightDate
        }.map(\.element)
    }
}

/// 合并 PR 的方式。
public enum PullRequestMergeMethod: String, Sendable, Hashable, Codable, CaseIterable {
    /// 创建合并提交。
    case merge
    /// 压缩成一个提交。
    case squash
    /// 变基后快进。
    case rebase
}

/// 合并 PR 的参数。
public struct MergePullRequestRequest: Sendable, Hashable {
    public var method: PullRequestMergeMethod
    /// 期望的 head 提交：平台上的 head 已经不是它（有人又推了提交）时拒绝合并，避免合进没看过的改动。
    public var expectedHeadSHA: String?

    public init(method: PullRequestMergeMethod = .merge, expectedHeadSHA: String? = nil) {
        self.method = method
        self.expectedHeadSHA = expectedHeadSHA
    }
}
