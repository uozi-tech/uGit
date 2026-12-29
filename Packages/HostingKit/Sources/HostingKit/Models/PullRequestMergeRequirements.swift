import Foundation

/// PR 合并前要满足的条件：审查、必需检查、合并权限、自动合并。两个平台的说法不同，在这里对齐成一份：
///
/// - GitHub：GraphQL 的 `reviewDecision`（只在分支要求审查时有值）、`latestOpinionatedReviews`（每个有写权限的人
///   最新一次表态）、head 提交上每项检查的 `isRequired`、`autoMergeRequest` 与 `viewerCanEnableAutoMerge`。
///   需要几个批准读不到（分支保护规则只有管理员能读），`requiredApprovals` 为 nil。
/// - Gitea：目标分支的 `GET branches/{name}`（`required_approvals`、`enable_status_check` + `status_check_contexts`、
///   `user_can_merge`，有读权限就能看，不像 `branch_protections` 要管理员）、`pulls/{n}/reviews`（只数 `official`、
///   没被驳回的批准）、head 提交的 commit status、时间线里最后一条「安排 / 取消自动合并」。
public struct PullRequestMergeRequirements: Sendable, Hashable {
    /// 审查结论（对齐 GitHub 的 `reviewDecision`）。
    public enum ReviewDecision: String, Sendable, Hashable {
        /// 满足审查要求。
        case approved
        /// 还差批准。
        case reviewRequired
        /// 有人请求修改，且平台据此拦着合并。
        case changesRequested
    }

    /// 一项必需的检查及它在 head 提交上的结论；还没上报为 nil。
    public struct RequiredCheck: Sendable, Hashable {
        public var name: String
        public var state: CommitCheckState?

        public init(name: String, state: CommitCheckState?) {
            self.name = name
            self.state = state
        }
    }

    /// 已开启的自动合并（条件都满足后由平台合并）。
    public struct AutoMerge: Sendable, Hashable {
        public var method: PullRequestMergeMethod?
        public var enabledBy: HostingUser?
        public var enabledAt: Date?

        public init(method: PullRequestMergeMethod? = nil, enabledBy: HostingUser? = nil, enabledAt: Date? = nil) {
            self.method = method
            self.enabledBy = enabledBy
            self.enabledAt = enabledAt
        }
    }

    /// 分支不要求审查、或平台没说时为 nil。
    public var reviewDecision: ReviewDecision?
    /// 需要几个批准；读不到（GitHub）或不要求时为 nil。
    public var requiredApprovals: Int?
    /// 算数的批准（Gitea：官方、未驳回；GitHub：有写权限的人的最新表态）。
    public var approvals: [HostingUser]
    /// 请求修改、还没撤回的人。不一定拦着合并（Gitea 要分支开了「被拒绝的审查阻止合并」），拦不拦看 `reviewDecision`。
    public var changesRequestedBy: [HostingUser]
    /// 必需的检查（Gitea 开了状态检查的分支、GitHub `isRequired`）；不要求时为空。
    public var requiredChecks: [RequiredCheck]
    /// 当前账号能不能合并进目标分支（Gitea `user_can_merge`）；不知道为 nil。
    public var viewerCanMerge: Bool?
    /// 自动合并；没开为 nil。
    public var autoMerge: AutoMerge?
    /// 当前账号能不能开启自动合并（GitHub 还要求仓库允许自动合并）；不知道为 nil。
    public var viewerCanEnableAutoMerge: Bool?

    public init(
        reviewDecision: ReviewDecision? = nil,
        requiredApprovals: Int? = nil,
        approvals: [HostingUser] = [],
        changesRequestedBy: [HostingUser] = [],
        requiredChecks: [RequiredCheck] = [],
        viewerCanMerge: Bool? = nil,
        autoMerge: AutoMerge? = nil,
        viewerCanEnableAutoMerge: Bool? = nil
    ) {
        self.reviewDecision = reviewDecision
        self.requiredApprovals = requiredApprovals
        self.approvals = approvals
        self.changesRequestedBy = changesRequestedBy
        self.requiredChecks = requiredChecks
        self.viewerCanMerge = viewerCanMerge
        self.autoMerge = autoMerge
        self.viewerCanEnableAutoMerge = viewerCanEnableAutoMerge
    }

    /// 必需检查的总结论：有失败为 failure，有没跑完或没上报的为 pending，全过为 success；不要求时为 nil。
    public var requiredChecksState: CommitCheckState? {
        guard !requiredChecks.isEmpty else { return nil }
        return requiredChecks.map { $0.state ?? .pending }.max()
    }
}

/// 开启自动合并的结果。
public enum AutoMergeOutcome: Sendable, Hashable {
    /// 已安排，条件满足后平台合并。
    case scheduled
    /// 条件已经都满足，平台直接合并了（Gitea）。
    case merged
}

extension PullRequestMergeRequirements {
    /// Gitea 分支保护的 `status_check_contexts` 是 glob（`*`、`?`、`[…]`）；GitHub 的必需检查直接按名字给。
    static func matches(pattern: String, context: String) -> Bool {
        #if os(Windows)
        // 没有 fnmatch。这里只给 App 用，Windows 上的内核不会走到；认 `*` 就够编译和测试。
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map { NSRegularExpression.escapedPattern(for: String($0)) }
        return context.range(of: "^" + parts.joined(separator: ".*") + "$", options: .regularExpression) != nil
        #else
        return fnmatch(pattern, context, 0) == 0
        #endif
    }
}
