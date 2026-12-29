import Foundation

/// 当前账号对仓库的权限。
public struct HostingRepositoryPermissions: Sendable, Hashable, Codable {
    public var admin: Bool
    public var push: Bool
    public var pull: Bool

    public init(admin: Bool = false, push: Bool = false, pull: Bool = true) {
        self.admin = admin
        self.push = push
        self.pull = pull
    }
}

/// 托管平台上的仓库。
public struct HostingRepository: Sendable, Hashable, Codable {
    public var owner: HostingUser
    public var name: String
    /// `owner/name`。
    public var fullName: String
    /// HTTPS 克隆地址。
    public var cloneURL: URL?
    /// SSH 克隆地址，形如 `git@host:owner/name.git` 或 `ssh://git@host:2222/owner/name.git`（不一定是合法 URL，保留原文）。
    public var sshURL: String?
    public var htmlURL: URL?
    public var defaultBranch: String
    public var isPrivate: Bool
    public var isFork: Bool
    public var isArchived: Bool
    public var hasIssues: Bool
    /// 最近一次推送；平台没给时退回最近更新时间。
    public var pushedAt: Date?
    /// 当前账号的权限；列表接口不一定返回。
    public var permissions: HostingRepositoryPermissions?
    /// 仓库允许的 PR 合并方式（只有详情接口返回，且通常要有推送权限才看得到）；不知道时为 nil。
    public var mergeMethods: [PullRequestMergeMethod]?

    // 递归结构体需要装箱。只有仓库详情接口才返回 parent，parent 自身不再带 parent。
    private var parentBox: Box?

    /// fork 的上游仓库（仅详情接口返回）。
    public var parent: HostingRepository? {
        get { parentBox?.value }
        set { parentBox = newValue.map(Box.init) }
    }

    public init(
        owner: HostingUser,
        name: String,
        fullName: String? = nil,
        cloneURL: URL? = nil,
        sshURL: String? = nil,
        htmlURL: URL? = nil,
        defaultBranch: String = "main",
        isPrivate: Bool = false,
        isFork: Bool = false,
        isArchived: Bool = false,
        hasIssues: Bool = true,
        pushedAt: Date? = nil,
        permissions: HostingRepositoryPermissions? = nil,
        mergeMethods: [PullRequestMergeMethod]? = nil,
        parent: HostingRepository? = nil
    ) {
        self.owner = owner
        self.name = name
        self.fullName = fullName ?? "\(owner.login)/\(name)"
        self.cloneURL = cloneURL
        self.sshURL = sshURL
        self.htmlURL = htmlURL
        self.defaultBranch = defaultBranch
        self.isPrivate = isPrivate
        self.isFork = isFork
        self.isArchived = isArchived
        self.hasIssues = hasIssues
        self.pushedAt = pushedAt
        self.permissions = permissions
        self.mergeMethods = mergeMethods
        self.parentBox = parent.map(Box.init)
    }

    private final class Box: Sendable, Hashable, Codable {
        let value: HostingRepository
        init(_ value: HostingRepository) { self.value = value }
        static func == (lhs: Box, rhs: Box) -> Bool { lhs.value == rhs.value }
        func hash(into hasher: inout Hasher) { hasher.combine(value) }
        init(from decoder: any Decoder) throws { value = try HostingRepository(from: decoder) }
        func encode(to encoder: any Encoder) throws { try value.encode(to: encoder) }
    }

    private enum CodingKeys: String, CodingKey {
        case owner, name, fullName, cloneURL, sshURL, htmlURL, defaultBranch, isPrivate, isFork, isArchived
        case hasIssues, pushedAt, permissions, mergeMethods
        case parentBox = "parent"
    }
}

/// 发布（新建）仓库的参数。
public struct CreateRepositoryRequest: Sendable, Hashable {
    public var name: String
    public var description: String
    public var isPrivate: Bool
    /// 建在哪个组织下；nil 表示当前用户名下。
    public var organization: String?

    public init(name: String, description: String = "", isPrivate: Bool = true, organization: String? = nil) {
        self.name = name
        self.description = description
        self.isPrivate = isPrivate
        self.organization = organization
    }
}
