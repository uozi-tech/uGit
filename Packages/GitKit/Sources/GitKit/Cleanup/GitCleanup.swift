import Foundation

// 分支与工作树清理的判定模型（设计见 docs/branch-cleanup.md §2）。
//
// 这里只放证据、结论和把证据变成结论的纯函数（`GitCleanupClassifier`）；跑 git 收集证据在
// `GitClient+Cleanup.swift`。原因码的 rawValue 是命令行 JSON 的一部分（机器读），已发布的值不要改。

// MARK: - 结论

/// 一项的清理结论。`Comparable` 按「越往后越该留」排：合并多个条件时取最大值。
public enum GitCleanupVerdict: String, Sendable, Codable, Comparable, CaseIterable {
    /// 有合并证据、删了不丢任何东西。
    case safe
    /// 大概率没用，但删了会丢东西（孤儿历史、未落地的改动……），要人确认，删前归档。
    case review
    /// 不该删：受保护、正在用、或者还有没合并的提交。
    case keep

    private var rank: Int {
        switch self {
        case .safe: 0
        case .review: 1
        case .keep: 2
        }
    }

    public static func < (lhs: Self, rhs: Self) -> Bool { lhs.rank < rhs.rank }
}

/// 结论的依据（机器码）。一项可以有多条：证据 + 附加信息。
public enum GitCleanupReason: String, Sendable, Codable, CaseIterable {
    // 提交已在 base 里
    /// tip 是 base 的祖先（普通合并 / 快进）。
    case mergedAncestor = "merged_ancestor"
    /// 每个独有提交在 base 里都有 patch-id 相同的提交（拣选 / 变基后合并）。
    case patchEquivalent = "patch_equivalent"
    /// 把分支合进 base 不会改变 base 的树（压缩合并、上下文变了的拣选）。
    case contentInBase = "content_in_base"
    /// 托管平台上 head 为这个提交的 PR 已合并。
    case pullRequestMerged = "pr_merged"

    // 提交没在 base 里
    /// 有 base 里没有的提交。
    case uniqueCommits = "unique_commits"
    /// 和 base 没有共同祖先（subtree split 之类）；删前要打 bundle。
    case orphanHistory = "orphan_history"
    /// 配置了上游，但上游分支已经被删（通常是 PR 合并后删了远端分支）。
    case upstreamGone = "upstream_gone"
    /// 最近有提交（附加信息）。
    case recentActivity = "recent_activity"

    // 工作树
    /// 记录失效（目录已经不在），`worktree prune` 就能清。
    case prunable
    /// 只剩被忽略的文件（构建产物、依赖目录），可以再生。
    case ignoredOnly = "ignored_only"
    /// 有未提交改动，但内容都已在 base 里。
    case uncommittedLanded = "uncommitted_landed"
    /// 有 base 里没有的未提交改动。
    case uncommittedUnlanded = "uncommitted_unlanded"

    // 保护
    /// 默认分支，或者就是 base 本身。
    case protectedDefault = "protected_default"
    /// 命中受保护的分支名模式。
    case protectedPattern = "protected_pattern"
    /// 主工作树当前检出的分支。
    case currentHead = "current_head"
    /// 检出在某个工作树里（分支跟着那个工作树的结论走）。
    case checkedOut = "checked_out"
    /// 主工作树，不删。
    case mainWorktree = "main_worktree"
    /// 工作树被 `git worktree lock` 锁住。
    case locked
    /// 托管平台上有这个分支的 open PR。
    case openPullRequest = "open_pr"
    /// 正在用（窗口里打开着、命令行调用方所在的目录）。
    case inUse = "in_use"
    /// 证据拿不到（命令失败、超时、路径无法表达）。
    case evidenceUnavailable = "evidence_unavailable"

    // 孤儿目录（约定放工作树的目录里、但不在 `worktree list` 里的子目录）
    /// 不属于任何已登记的工作树：AI 工具删记录没删目录、手工拷贝、残留。
    case orphanDirectory = "orphan_directory"
    /// 其实是别的仓库（自带 `.git` 目录，或 `.git` 文件指向别的仓库），不清理。
    case otherRepository = "other_repository"
}

// MARK: - 证据

/// 一个提交（分支 tip / 分离头指针）相对 base 的落地情况。由便宜到贵逐层判断，见 `GitClient.commitLanding`。
public enum GitCommitLanding: Sendable, Equatable {
    case mergedAncestor
    case patchEquivalent
    case contentInBase
    /// 没有共同祖先。
    case orphan
    /// 有独有提交：`commits` 是 `git cherry` 的 `+` 提交（旧的在前，最多 `GitCleanupScanner.uniqueCommitLimit` 个），`count` 是总数。
    case unique(commits: [String], count: Int)
    /// 判断不了（命令失败 / 超时）。
    case unknown

    /// 这个提交的内容已经在 base 里。
    public var isLanded: Bool {
        switch self {
        case .mergedAncestor, .patchEquivalent, .contentInBase: true
        case .orphan, .unique, .unknown: false
        }
    }

    var reason: GitCleanupReason {
        switch self {
        case .mergedAncestor: .mergedAncestor
        case .patchEquivalent: .patchEquivalent
        case .contentInBase: .contentInBase
        case .orphan: .orphanHistory
        case .unique: .uniqueCommits
        case .unknown: .evidenceUnavailable
        }
    }
}

/// 工作树里未提交的内容。
public struct GitWorktreeFiles: Sendable, Equatable {
    /// 未提交的改动有没有落地到 base。
    public enum Landing: Sendable, Equatable {
        /// 没有未提交的改动（可能有 ignored 文件）。
        case clean
        case landed
        case unlanded
        /// 判断不了：路径无法表达、未跟踪文件过多、命令失败。
        case unknown
    }

    /// 已跟踪文件的改动（暂存或未暂存，相对 HEAD）。
    public var trackedChanges: [String]
    /// 未跟踪、未忽略的路径（`status` 原样：整个未跟踪目录只报目录本身，以 `/` 结尾）。
    public var untracked: [String]
    /// 被忽略的路径（同上，整目录忽略时只报目录）。
    public var ignored: [String]
    public var landing: Landing

    public init(trackedChanges: [String] = [], untracked: [String] = [], ignored: [String] = [], landing: Landing = .clean) {
        self.trackedChanges = trackedChanges
        self.untracked = untracked
        self.ignored = ignored
        self.landing = landing
    }

    public var hasUncommittedChanges: Bool { !trackedChanges.isEmpty || !untracked.isEmpty }
}

/// 托管平台上的信号（App 从 HostingKit 查好再传进来；GitKit 不联网）。
public struct GitCleanupHostingSignal: Sendable, Equatable {
    /// 有这个分支的 open PR。
    public var hasOpenPullRequest: Bool
    /// 已合并 PR 的 head 提交（有多个时取最近合并的那个）。
    public var mergedPullRequestHead: String?

    public init(hasOpenPullRequest: Bool = false, mergedPullRequestHead: String? = nil) {
        self.hasOpenPullRequest = hasOpenPullRequest
        self.mergedPullRequestHead = mergedPullRequestHead
    }
}

// MARK: - 策略

/// 一次扫描的参数：基准、保护规则、外部信号。
public struct GitCleanupPolicy: Sendable {
    /// 对比的基准修订，通常是 `origin/<默认分支>`，没有 remote 时是本地默认分支。
    public var base: String
    /// 默认分支短名（`main`）：本地和各 remote 上的同名分支都受保护。
    public var defaultBranch: String
    /// 另外按默认分支保护的短名（原因同样是 `protected_default`）：用户另选了基准（`dev`）时，
    /// 自动认出的默认分支（`main`）也照旧保护，反之亦然。
    public var protectedDefaultNames: [String] = []
    /// 受保护的分支名模式（`fnmatch` 语法，匹配短名，如 `release/*`；远端分支也按去掉 remote 前缀的短名匹配）。
    /// 已经按默认分支保护的分支不再另记 `protected_pattern`。
    public var protectedBranchPatterns: [String]
    /// 正在用的工作树目录（窗口里打开着的、命令行调用方所在的），比较前做 realpath。
    public var inUsePaths: [String]
    /// 是否把远端分支列进结果。
    public var includeRemoteBranches: Bool
    /// 最后一个提交在这段时间内算「最近有活动」。
    public var recentActivityInterval: TimeInterval
    public var now: Date
    /// 按分支短名（远端分支即去掉 remote 前缀的名字；本地分支先查上游的名字、再查本地名）。
    public var hosting: [String: GitCleanupHostingSignal]
    /// 主工作树下约定放工作树的目录（相对路径）：它们的子目录不在 `worktree list` 里就算孤儿目录。
    public var orphanDirectoryContainers: [String]

    /// AI 工具与常见约定放工作树的位置。
    public static let defaultOrphanDirectoryContainers = [".claude/worktrees", ".codex/worktrees", ".cursor/worktrees", ".worktrees"]

    public init(
        base: String,
        defaultBranch: String,
        protectedBranchPatterns: [String] = [],
        inUsePaths: [String] = [],
        includeRemoteBranches: Bool = false,
        recentActivityInterval: TimeInterval = 3 * 24 * 3600,
        now: Date = Date(),
        hosting: [String: GitCleanupHostingSignal] = [:],
        orphanDirectoryContainers: [String] = GitCleanupPolicy.defaultOrphanDirectoryContainers
    ) {
        self.base = base
        self.defaultBranch = defaultBranch
        self.protectedBranchPatterns = protectedBranchPatterns
        self.inUsePaths = inUsePaths
        self.includeRemoteBranches = includeRemoteBranches
        self.recentActivityInterval = recentActivityInterval
        self.now = now
        self.hosting = hosting
        self.orphanDirectoryContainers = orphanDirectoryContainers
    }
}

// MARK: - 结果

/// 一个分支的判定。
public struct GitBranchCleanupItem: Sendable, Equatable, Identifiable {
    public var branch: GitBranch
    public var landing: GitCommitLanding
    /// 检出这个分支的工作树目录（`worktree list` 原样）。
    public var checkedOutWorktree: String?
    public var verdict: GitCleanupVerdict
    public var reasons: [GitCleanupReason]
    /// 执行前复核用的指纹：base、tip 变了就不一样。
    public var token: String

    public var id: String { branch.refName }
}

/// 一个工作树的判定。
public struct GitWorktreeCleanupItem: Sendable, Equatable, Identifiable {
    public var worktree: GitWorktree
    /// HEAD 的落地情况；主工作树、失效的工作树为 `nil`。
    public var landing: GitCommitLanding?
    /// 未提交的内容；没检查（主工作树、失效、锁定、正在用）时为 `nil`。
    public var files: GitWorktreeFiles?
    public var verdict: GitCleanupVerdict
    public var reasons: [GitCleanupReason]
    /// 执行前复核用的指纹：base、HEAD、status 输出变了就不一样。
    public var token: String

    public var id: String { worktree.path }
}

/// 一个孤儿目录的判定（约定放工作树的目录里、不在 `worktree list` 里的子目录）。
public struct GitDirectoryCleanupItem: Sendable, Equatable, Identifiable {
    public enum Kind: String, Sendable, Equatable {
        /// 空目录（`.DS_Store` 不算）。
        case empty
        /// 有内容、没有 `.git`：残留的文件。
        case leftover
        /// `.git` 文件指向本仓库 `worktrees/` 下、但已经没登记的工作树记录（记录被 prune 了，目录还在）。
        case staleCheckout = "stale_checkout"
        /// 别的仓库：自带 `.git` 目录，或 `.git` 文件指向别处。
        case otherRepository = "other_repository"
    }

    public var path: String
    public var kind: Kind
    /// 顶层条目数（不含 `.DS_Store`）。
    public var entryCount: Int
    public var verdict: GitCleanupVerdict
    public var reasons: [GitCleanupReason]
    /// 执行前复核用的指纹：路径、种类、顶层条目、修改时间。
    public var token: String

    public var id: String { path }
}

/// 一个仓库的扫描结果。
public struct GitCleanupScan: Sendable, Equatable {
    /// 调用方给的基准，以及它解析到的提交。
    public var base: String
    public var baseSHA: String
    public var branches: [GitBranchCleanupItem]
    public var worktrees: [GitWorktreeCleanupItem]
    public var directories: [GitDirectoryCleanupItem] = []
}

// MARK: - 判定（纯函数）

/// 把证据变成结论。规则见 docs/branch-cleanup.md §2.3，测试在 `GitCleanupClassifierTests`。
public enum GitCleanupClassifier {
    /// 提交本身的结论（不看保护、工作树）。
    static func commitVerdict(_ landing: GitCommitLanding, sha: String, hosting: GitCleanupHostingSignal?, upstreamGone: Bool) -> (GitCleanupVerdict, [GitCleanupReason]) {
        if landing.isLanded { return (.safe, [landing.reason]) }
        if let head = hosting?.mergedPullRequestHead, head.caseInsensitiveCompare(sha) == .orderedSame {
            return (.safe, [.pullRequestMerged])
        }
        switch landing {
        case .orphan:
            return (.review, [.orphanHistory])
        case .unique:
            return upstreamGone ? (.review, [.uniqueCommits, .upstreamGone]) : (.keep, [.uniqueCommits])
        case .unknown, .mergedAncestor, .patchEquivalent, .contentInBase:
            return (.keep, [.evidenceUnavailable])
        }
    }

    /// 分支自身的保护（不含「检出在工作树里」，那个由扫描器合并工作树结论时加）。
    static func branchProtections(_ branch: GitBranch, baseRefs: Set<String>, policy: GitCleanupPolicy, hosting: GitCleanupHostingSignal?) -> [GitCleanupReason] {
        var reasons: [GitCleanupReason] = []
        if branch.name == policy.defaultBranch || policy.protectedDefaultNames.contains(branch.name) || baseRefs.contains(branch.refName) {
            reasons.append(.protectedDefault)
        } else if policy.protectedBranchPatterns.contains(where: { matches(pattern: $0, name: branch.name) }) {
            // 已经按默认分支保护的不再重复写「受保护的分支」（同一件事两个原因）。
            reasons.append(.protectedPattern)
        }
        if hosting?.hasOpenPullRequest == true {
            reasons.append(.openPullRequest)
        }
        return reasons
    }

    /// 分支的结论：保护优先，其余看提交证据。
    public static func classify(
        branch: GitBranch,
        landing: GitCommitLanding,
        baseRefs: Set<String>,
        policy: GitCleanupPolicy,
        hosting: GitCleanupHostingSignal?
    ) -> (verdict: GitCleanupVerdict, reasons: [GitCleanupReason]) {
        let upstreamGone = branch.tracking == .gone
        var (verdict, reasons) = commitVerdict(landing, sha: branch.sha, hosting: hosting, upstreamGone: upstreamGone)
        let protections = branchProtections(branch, baseRefs: baseRefs, policy: policy, hosting: hosting)
        if !protections.isEmpty {
            verdict = .keep
            reasons = protections + reasons
        }
        if upstreamGone, !reasons.contains(.upstreamGone) { reasons.append(.upstreamGone) }
        if verdict != .safe, isRecent(branch.committerDate, policy: policy) { reasons.append(.recentActivity) }
        return (verdict, reasons)
    }

    /// 工作树的结论。`branchProtections` 是它检出的分支的保护原因（分离头指针时为空）。
    public static func classify(
        worktree: GitWorktree,
        landing: GitCommitLanding?,
        files: GitWorktreeFiles?,
        branchProtections: [GitCleanupReason],
        hosting: GitCleanupHostingSignal?,
        inUse: Bool
    ) -> (verdict: GitCleanupVerdict, reasons: [GitCleanupReason]) {
        if worktree.isMain { return (.keep, [.mainWorktree]) }
        if worktree.isLocked { return (.keep, [.locked]) }
        if worktree.isPrunable { return (.safe, [.prunable]) }
        if inUse { return (.keep, [.inUse]) }

        var verdict = GitCleanupVerdict.safe
        var reasons: [GitCleanupReason] = []
        if let landing, let head = worktree.head {
            let commit = commitVerdict(landing, sha: head, hosting: hosting, upstreamGone: false)
            verdict = commit.0
            reasons = commit.1
        } else {
            verdict = .keep
            reasons = [.evidenceUnavailable]
        }
        if !branchProtections.isEmpty {
            verdict = .keep
            reasons = branchProtections + reasons
        }

        switch files?.landing {
        case .clean?:
            if files?.ignored.isEmpty == false { reasons.append(.ignoredOnly) }
        case .landed?:
            reasons.append(.uncommittedLanded)
        case .unlanded?:
            reasons.append(.uncommittedUnlanded)
            verdict = max(verdict, .review)
        case .unknown?, nil:
            if !reasons.contains(.evidenceUnavailable) { reasons.append(.evidenceUnavailable) }
            verdict = max(verdict, .review)
        }
        return (verdict, reasons)
    }

    /// 孤儿目录的结论：别的仓库保留；正在用的保留；空目录可清理；其余（残留文件、记录已没的检出）需确认，
    /// 执行时移到废纸篓（git 找不回目录里的内容）。
    public static func classify(directory kind: GitDirectoryCleanupItem.Kind, inUse: Bool) -> (verdict: GitCleanupVerdict, reasons: [GitCleanupReason]) {
        switch kind {
        case .otherRepository: return (.keep, [.otherRepository])
        case _ where inUse: return (.keep, [.orphanDirectory, .inUse])
        case .empty: return (.safe, [.orphanDirectory])
        case .leftover, .staleCheckout: return (.review, [.orphanDirectory])
        }
    }

    static func isRecent(_ date: Date?, policy: GitCleanupPolicy) -> Bool {
        guard let date else { return false }
        return policy.now.timeIntervalSince(date) < policy.recentActivityInterval
    }

    /// `fnmatch` 语义（`*` 可以跨 `/`，与 git 的 `branch --list` 一致）。
    static func matches(pattern: String, name: String) -> Bool {
        SystemFiles.matches(pattern, name)
    }
}

// MARK: - 指纹

/// 执行前复核用的指纹：FNV-1a 64 位，十六进制。只用来发现「判定后状态变了」，不是安全用途。
enum GitCleanupToken {
    static func make(_ parts: [String]) -> String {
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for part in parts {
            for byte in part.utf8 {
                hash ^= UInt64(byte)
                hash = hash &* 0x0000_0100_0000_01b3
            }
            hash ^= 0x1f  // 分隔符，避免 ["ab","c"] 与 ["a","bc"] 相同
            hash = hash &* 0x0000_0100_0000_01b3
        }
        return String(format: "%016llx", hash)
    }

    static func make(_ parts: [String], data: Data) -> String {
        make(parts + [String(decoding: data, as: UTF8.self)])
    }
}
