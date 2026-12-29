import Foundation

/// 仓库的一个标签（Issue 上显示、筛选、编辑）。
public struct HostingLabel: Sendable, Hashable, Codable {
    /// 平台上的标签 id（Gitea 改 Issue 的标签要用它；GitHub 按名字改，可能为 nil）。
    public var id: Int64?
    public var name: String
    /// 6 位小写十六进制颜色（不带 `#`）；平台没给或格式不对时为 nil。
    public var color: String?
    public var description: String?

    public init(id: Int64? = nil, name: String, color: String? = nil, description: String? = nil) {
        self.id = id
        self.name = name
        self.color = Self.normalizedColor(color)
        self.description = description.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// `#E11D21` / `e11d21` → `e11d21`；不是 6 位十六进制就是 nil。
    static func normalizedColor(_ raw: String?) -> String? {
        guard var text = raw?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        if text.hasPrefix("#") { text.removeFirst() }
        guard text.count == 6, text.allSatisfy(\.isHexDigit) else { return nil }
        return text
    }
}

/// 仓库的一个里程碑。
public struct HostingMilestone: Sendable, Hashable, Codable {
    /// 改 Issue 时用的标识：GitHub 是里程碑的 `number`，Gitea 是 `id`。
    public var id: Int64
    public var title: String
    public var isOpen: Bool
    public var dueOn: Date?

    public init(id: Int64, title: String, isOpen: Bool = true, dueOn: Date? = nil) {
        self.id = id
        self.title = title
        self.isOpen = isOpen
        self.dueOn = dueOn
    }
}

/// 一个 Issue（不含 PR：GitHub 的 issues 接口会混进 PR，客户端已经滤掉）。
public struct HostingIssue: Sendable, Hashable, Codable {
    public enum State: String, Sendable, Hashable, Codable {
        case open
        case closed
    }

    /// 关闭的原因（GitHub 的 `state_reason`；Gitea 没有，恒为 nil）。
    public enum CloseReason: String, Sendable, Hashable, Codable {
        /// 已完成。
        case completed
        /// 不计划处理。
        case notPlanned = "not_planned"
        /// 与别的 Issue 重复。
        case duplicate
    }

    public var number: Int
    public var title: String
    /// Markdown 原文。
    public var body: String
    public var state: State
    /// 已关闭时的原因；进行中、平台不支持或没给时为 nil。
    public var closeReason: CloseReason?
    public var author: HostingUser?
    public var labels: [HostingLabel]
    /// 负责跟进的人。
    public var assignees: [HostingUser]
    public var milestone: HostingMilestone?
    /// 评论数（列表接口给的计数，不含正文）。
    public var commentCount: Int
    public var htmlURL: URL?
    public var createdAt: Date?
    public var updatedAt: Date?
    public var closedAt: Date?

    public init(
        number: Int,
        title: String,
        body: String = "",
        state: State = .open,
        closeReason: CloseReason? = nil,
        author: HostingUser? = nil,
        labels: [HostingLabel] = [],
        assignees: [HostingUser] = [],
        milestone: HostingMilestone? = nil,
        commentCount: Int = 0,
        htmlURL: URL? = nil,
        createdAt: Date? = nil,
        updatedAt: Date? = nil,
        closedAt: Date? = nil
    ) {
        self.number = number
        self.title = title
        self.body = body
        self.state = state
        self.closeReason = state == .closed ? closeReason : nil
        self.author = author
        self.labels = labels
        self.assignees = assignees
        self.milestone = milestone
        self.commentCount = commentCount
        self.htmlURL = htmlURL
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.closedAt = closedAt
    }
}

/// 读 Issue 列表的条件。两边平台都支持的部分：状态、标签（都要有）、负责人、作者、关键字。
public struct IssueListQuery: Sendable, Hashable {
    public var state: HostingIssue.State
    /// 标签名；列出的都要有。
    public var labels: [String]
    /// 指派给这个 login 的。
    public var assignee: String?
    /// 这个 login 创建的。
    public var author: String?
    /// 标题 / 正文里的关键字（GitHub 走搜索接口，Gitea 是 `q`）。
    public var text: String

    public init(state: HostingIssue.State = .open, labels: [String] = [], assignee: String? = nil, author: String? = nil, text: String = "") {
        self.state = state
        self.labels = labels
        self.assignee = assignee
        self.author = author
        self.text = text
    }

    var trimmedText: String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// Issue 列表的一页。
public struct HostingIssuePage: Sendable, Hashable {
    public var issues: [HostingIssue]
    /// 平台上还有下一页。按平台返回的原始条数判断（GitHub 一页里滤掉的 PR 也算），不按滤后的条数。
    public var hasMore: Bool

    public init(issues: [HostingIssue], hasMore: Bool) {
        self.issues = issues
        self.hasMore = hasMore
    }
}

/// 新建 Issue 的参数。标签、负责人、里程碑可以一起给（对仓库没有写权限时平台会忽略或拒绝）。
public struct CreateIssueRequest: Sendable, Hashable {
    public var title: String
    public var body: String
    public var labels: [HostingLabel]
    /// 负责人的 login。
    public var assignees: [String]
    /// 里程碑（`HostingMilestone.id`）。
    public var milestone: Int64?

    public init(title: String, body: String = "", labels: [HostingLabel] = [], assignees: [String] = [], milestone: Int64? = nil) {
        self.title = title
        self.body = body
        self.labels = labels
        self.assignees = assignees
        self.milestone = milestone
    }
}

/// 改 Issue 的参数：为 nil 的字段不发，平台上保持原样。标签、负责人给的是改后的完整集合。
public struct UpdateIssueRequest: Sendable, Hashable {
    public enum MilestoneChange: Sendable, Hashable {
        case set(Int64)
        case clear
    }

    public var title: String?
    public var body: String?
    /// true 重新打开，false 关闭。
    public var isOpen: Bool?
    /// 关闭的原因（只在 `isOpen == false` 时发；Gitea 忽略）。
    public var closeReason: HostingIssue.CloseReason?
    public var labels: [HostingLabel]?
    public var assignees: [String]?
    public var milestone: MilestoneChange?

    public init(
        title: String? = nil,
        body: String? = nil,
        isOpen: Bool? = nil,
        closeReason: HostingIssue.CloseReason? = nil,
        labels: [HostingLabel]? = nil,
        assignees: [String]? = nil,
        milestone: MilestoneChange? = nil
    ) {
        self.title = title
        self.body = body
        self.isOpen = isOpen
        self.closeReason = closeReason
        self.labels = labels
        self.assignees = assignees
        self.milestone = milestone
    }

    /// 除标签外还有要 `PATCH issues/{n}` 的字段。
    var patchesIssue: Bool {
        title != nil || body != nil || isOpen != nil || assignees != nil || milestone != nil
    }
}
