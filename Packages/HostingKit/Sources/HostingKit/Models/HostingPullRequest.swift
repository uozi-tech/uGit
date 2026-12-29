import Foundation

/// PR 的一端（head 或 base）。
public struct HostingPullRequestRef: Sendable, Hashable, Codable {
    /// 分支名。
    public var ref: String
    /// PR 这一端的提交。已结束的 PR 是它**结束时**的提交，不是分支现在的 tip（Gitea 的接口给的是后者，
    /// `GiteaClient` 会换掉）：head 是 PR 的头提交，base 是分叉点。平台给不出时为空字符串。
    public var sha: String
    /// 分支所在仓库；fork 被删除时为 nil。
    public var repository: HostingRepository?

    public init(ref: String, sha: String, repository: HostingRepository? = nil) {
        self.ref = ref
        self.sha = sha
        self.repository = repository
    }
}

/// 一个 Pull Request（Gitea 里也叫合并请求）。
public struct HostingPullRequest: Sendable, Hashable, Codable {
    public enum State: String, Sendable, Hashable, Codable {
        case open
        case closed
        case merged
    }

    /// 平台判断的「现在能不能合并」。
    public enum Mergeability: String, Sendable, Hashable, Codable {
        case mergeable
        /// 与目标分支有冲突。
        case conflicting
        /// 分支保护的条件没满足（需要审查、必需的检查没过等）。
        case blocked
        /// 落后于目标分支，分支保护要求先更新。
        case behind
        /// 能合并，但有检查没通过或还在跑（非必需检查）。
        case unstable
        /// 草稿 PR。
        case draft
        /// 平台还在后台计算，稍后再查。
        case unknown
    }

    public var number: Int
    public var title: String
    public var body: String
    public var state: State
    public var isDraft: Bool
    public var author: HostingUser?
    public var head: HostingPullRequestRef
    public var base: HostingPullRequestRef
    public var htmlURL: URL?
    public var createdAt: Date?
    public var updatedAt: Date?
    public var mergedAt: Date?
    /// 能不能合并；列表接口不一定给（GitHub 只在单个 PR 的详情里返回），没给时为 nil。
    public var mergeability: Mergeability?
    /// 已请求、还没给出审查的评审人（平台的 `requested_reviewers`），团队评审人不在这里。审查过的人的结论在对话里的审查记录。
    ///
    /// GitHub 在审完后把人移走；Gitea 不移，审查过的人也在里面。读单个 PR 时 `GiteaClient` 会对着审查记录筛掉他们；
    /// 列表接口给的、或审查记录读不到时没筛过，`requestedReviewersMayIncludeReviewed` 为 true。
    public var requestedReviewers: [HostingUser]
    /// `requestedReviewers` 里可能混着已经审查过的人：有审查结论的人以结论为准。
    public var requestedReviewersMayIncludeReviewed: Bool

    public init(
        number: Int,
        title: String,
        body: String = "",
        state: State = .open,
        isDraft: Bool = false,
        author: HostingUser? = nil,
        head: HostingPullRequestRef,
        base: HostingPullRequestRef,
        htmlURL: URL? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        mergedAt: Date? = nil,
        mergeability: Mergeability? = nil,
        requestedReviewers: [HostingUser] = [],
        requestedReviewersMayIncludeReviewed: Bool = false
    ) {
        self.number = number
        self.title = title
        self.body = body
        self.state = state
        self.isDraft = isDraft
        self.author = author
        self.head = head
        self.base = base
        self.htmlURL = htmlURL
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.mergedAt = mergedAt
        self.mergeability = mergeability
        self.requestedReviewers = requestedReviewers
        self.requestedReviewersMayIncludeReviewed = requestedReviewersMayIncludeReviewed
    }
}

/// 创建 PR 的参数。原版 Gitea 直接用分支名当标题、正文为空；新版由应用内表单填写。
public struct CreatePullRequestRequest: Sendable, Hashable {
    /// 目标分支。
    public var base: String
    /// 源分支；跨 fork 时写 `owner:branch`。
    public var head: String
    public var title: String
    public var body: String
    /// 仅 GitHub 支持草稿 PR；Gitea 忽略。
    public var isDraft: Bool

    public init(base: String, head: String, title: String, body: String = "", isDraft: Bool = false) {
        self.base = base
        self.head = head
        self.title = title
        self.body = body
        self.isDraft = isDraft
    }
}

/// 改 PR 的参数：为 nil 的字段不发，平台上保持原样。
public struct UpdatePullRequestRequest: Sendable, Hashable {
    public var title: String?
    public var body: String?

    public init(title: String? = nil, body: String? = nil) {
        self.title = title
        self.body = body
    }
}
