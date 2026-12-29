import Foundation
import UControlKit

/// 本机 IPC 的动作集（计划 §6.2）。外部 agent 本来就能直接跑 git，所以这里只给 **app 独有的上下文和能力**：
/// 已管理的仓库、带着 app 里账号凭据的 PR / CI、用 app 配置的模型写提交信息、让用户在界面里看与审阅。
///
/// 线上的 `rawValue` 随 `ugitctl` 与技能文档发版，不能改。
nonisolated enum ControlAction: String, Codable, Sendable, CaseIterable {
    /// 探活 + 报告开关状态。
    case ping
    /// 已管理的仓库（别名、分组、worktree 关系）。
    case repos
    /// 已登录的托管账号（不含令牌）。
    case accounts
    /// 仓库的 open PR。
    case prList = "pr-list"
    /// 一个 PR 的详情。
    case prView = "pr-view"
    /// 用 app 里的账号新建 PR（写操作）。
    case prCreate = "pr-create"
    /// 某个 ref（缺省当前分支）的 CI 汇总。
    case ciStatus = "ci-status"
    /// 用 app 配置的模型与提示词，根据暂存区（或指定路径）写提交信息。不提交。
    case draftMessage = "draft-message"
    /// 在 uGit 里打开仓库，定位到某个提交或文件的 diff。
    case reveal
    /// 把一次提交（说明 + 要提交的路径）推到 uGit 界面，等用户确认后提交（写操作）。
    case review
    /// 扫描分支与工作树，给出清理结论（docs/branch-cleanup.md）。只读；`fetch` 会更新远端跟踪分支。
    case cleanupScan = "cleanup-scan"
    /// 清理扫描结果里的项（`id` + `token`）：复核后在 uGit 弹审阅面板，用户确认才删（写操作）。
    case cleanupApply = "cleanup-apply"
    /// 清理记录（删了什么、删前的 sha、归档位置）。
    case cleanupLog = "cleanup-log"
    /// 按清理记录恢复分支（写操作）。
    case cleanupUndo = "cleanup-undo"
}

nonisolated struct ControlRequest: Codable, Sendable {
    var id: String?
    var action: ControlAction
    /// 仓库：路径（绝对路径，或仓库里的任意子目录 / 文件），或已管理仓库的别名 / 目录名。
    /// **必须落在 uGit 已管理的仓库里**（uGit 不开沙盒，没有沙盒替我们拦）。
    var repository: String?
    /// PR 编号（`pr-view`）。
    var number: Int?
    /// `pr-create`：标题 / 正文 / 源分支 / 目标分支 / 草稿。
    var title: String?
    var body: String?
    var head: String?
    var base: String?
    var draft: Bool?
    /// `ci-status`：分支、tag 或 sha；缺省当前分支。`reveal`：要定位的提交。
    var ref: String?
    /// `reveal`：要定位的文件（相对仓库根，或仓库里的绝对路径）。
    var path: String?
    /// `review`：提交标题与详细说明。
    var summary: String?
    var description: String?
    /// `review` / `draft-message`：要一起提交（先 `git add --all`）的路径；缺省只看已暂存的改动。
    var paths: [String]?
    /// `draft-message`：按 amend 描述（相对 HEAD^）。
    var amend: Bool?
    /// `review`：最多等用户多少秒（缺省 900，上限 3600）。
    var timeout: Int?
    /// `cleanup-scan`：扫描全部已管理的仓库（不看 `repository`）。
    var all: Bool?
    /// `cleanup-scan`：先 `fetch --all --prune`（用 app 里的账号凭据，不弹窗）。
    var fetch: Bool?
    /// `cleanup-scan`：把远端分支也列进结果。
    var includeRemote: Bool?
    /// 调用方的当前目录（`cleanup-scan`：它所在的工作树一律保留，agent 不会把自己脚下的目录清掉）。
    var cwd: String?
    /// `cleanup-apply`：要清的项（来自 `cleanup-scan` 的结果）。
    var cleanupItems: [ControlCleanupSelection]?
    /// `cleanup-undo`：清理记录的 id。
    var entries: [String]?
    /// `cleanup-log`：最多返回几条（缺省 50）。
    var limit: Int?
    /// `cleanup-scan`：顺带量能清的工作树 / 孤儿目录占用的磁盘空间（要遍历目录，大仓库会慢一些）。
    var sizes: Bool?
    /// `cleanup-apply`：无论设置里是否允许免确认，都要在 uGit 里弹审阅面板。给代表用户行事的外部应用（tolo）用。
    var requireReview: Bool?

    init(id: String? = nil, action: ControlAction, repository: String? = nil, number: Int? = nil, title: String? = nil,
         body: String? = nil, head: String? = nil, base: String? = nil, draft: Bool? = nil, ref: String? = nil,
         path: String? = nil, summary: String? = nil, description: String? = nil, paths: [String]? = nil,
         amend: Bool? = nil, timeout: Int? = nil, all: Bool? = nil, fetch: Bool? = nil, includeRemote: Bool? = nil,
         cwd: String? = nil, cleanupItems: [ControlCleanupSelection]? = nil, entries: [String]? = nil, limit: Int? = nil,
         sizes: Bool? = nil, requireReview: Bool? = nil) {
        self.id = id
        self.action = action
        self.repository = repository
        self.number = number
        self.title = title
        self.body = body
        self.head = head
        self.base = base
        self.draft = draft
        self.ref = ref
        self.path = path
        self.summary = summary
        self.description = description
        self.paths = paths
        self.amend = amend
        self.timeout = timeout
        self.all = all
        self.fetch = fetch
        self.includeRemote = includeRemote
        self.cwd = cwd
        self.cleanupItems = cleanupItems
        self.entries = entries
        self.limit = limit
        self.sizes = sizes
        self.requireReview = requireReview
    }
}

nonisolated struct ControlResponse: Codable, Sendable {
    var id: String?
    var ok: Bool
    var code: String
    var message: String
    var app: ControlAppInfo?
    var repositories: [ControlRepositorySnapshot]?
    var accounts: [ControlAccountSnapshot]?
    var pullRequests: [ControlPullRequestSnapshot]?
    var pullRequest: ControlPullRequestSnapshot?
    var ciStatus: ControlCIStatus?
    var commitMessage: ControlCommitMessage?
    var review: ControlReviewResult?
    var cleanup: ControlCleanupReport?
    var cleanupApply: ControlCleanupApplyResult?
    var cleanupLog: [ControlCleanupLogEntry]?

    static func success(id: String?, message: String, code: String = "ok") -> ControlResponse {
        ControlResponse(id: id, ok: true, code: code, message: message)
    }

    static func failure(id: String?, code: String, message: String) -> ControlResponse {
        ControlResponse(id: id, ok: false, code: code, message: message)
    }
}

nonisolated struct ControlAppInfo: Codable, Sendable, Equatable {
    var name: String
    var version: String
    var build: String
    var socket: String
    /// 主开关（设置 › 命令行与技能）。关掉时除 `ping` 外一律拒绝。
    var controlEnabled: Bool
    /// 写开关。关掉时 `pr-create` / `review` 拒绝。
    var writesEnabled: Bool
    /// 当前打开着的仓库路径。
    var openRepositories: [String]
    /// 这一版支持的可选能力。请求里不认识的字段会被忽略，所以调用方依赖新字段之前先看这里。
    var capabilities: [String]?
}

nonisolated struct ControlRepositorySnapshot: Codable, Sendable, Equatable {
    var path: String
    var name: String
    var alias: String?
    /// 欢迎页上的分组（托管 owner 或父目录）。
    var group: String?
    var remoteURL: String?
    /// 这是另一个仓库的 linked worktree 时，主仓库的 git 目录（`common dir`）。
    var worktreeOf: String?
    /// 仓库级只读（内置助手与命令行都不能经它写）。
    var readOnly: Bool
    var open: Bool
}

nonisolated struct ControlAccountSnapshot: Codable, Sendable, Equatable {
    var platform: String
    var login: String
    var name: String?
    var endpoint: String
    var web: String
    /// 钥匙串里找不到令牌，要在 uGit 里重新登录。
    var needsReauthentication: Bool
}

nonisolated struct ControlPullRequestSnapshot: Codable, Sendable, Equatable {
    var number: Int
    var title: String
    var body: String?
    var state: String
    var draft: Bool
    var author: String?
    var head: String
    var base: String
    var url: String?
    var updatedAt: String?
}

nonisolated struct ControlCIStatus: Codable, Sendable, Equatable {
    nonisolated struct Check: Codable, Sendable, Equatable {
        var name: String
        var state: String
        var description: String?
        var url: String?
    }

    var ref: String
    /// `success` / `pending` / `failure`；没有任何检查时为 `none`。
    var state: String
    var checks: [Check]
}

nonisolated struct ControlCommitMessage: Codable, Sendable, Equatable {
    var title: String
    var description: String?
}

nonisolated struct ControlReviewResult: Codable, Sendable, Equatable {
    var id: String
    /// `committed` / `rejected` / `withdrawn`（等待超时或客户端断开）。
    var decision: String
    var commit: String?
    /// 用户在界面里可能改过说明：这是最终提交用的标题。
    var summary: String?
    var description: String?
}

enum ControlProtocol {
    /// uGit 在本机 IPC 里的身份。**uGit 不开沙盒**（Debug / Release 都不开）：socket 默认在
    /// `~/Library/Application Support/uGit/`，放不进 `sun_path` 时退到 `confstr(_CS_DARWIN_USER_TEMP_DIR)`，
    /// 客户端（`scripts/ugitctl`）用同一个系统调用算出同一条路径。
    nonisolated static let identity = ControlAppIdentity(
        appName: "uGit",
        bundleIdentifier: "com.uozi.uGit",
        directoryName: "uGit",
        ctlName: "ugitctl",
        isSandboxed: false
    )

    #if DEBUG
    /// Debug 与 Release 的 socket 文件名分开；CLI 默认只找 Release 的（调试用 `UGIT_CONTROL_SOCKET` 指过去）。
    nonisolated static let socketFilename = "dev.sock"
    #else
    nonisolated static let socketFilename = "control.sock"
    #endif

    nonisolated static let location = ControlSocketLocation(identity: identity, filename: socketFilename)

    nonisolated static var socketURL: URL { location.socketURL }

    /// 开关的 defaults key（与 uTable 同名）。`ugitctl` 按 `control.enabled` 读主开关。
    nonisolated static let defaultsKeys = ControlGateSettings.Keys(
        enabled: DefaultsKey.controlEnabled, allowMutations: DefaultsKey.controlAllowWrites)

    /// 仓库级只读拒绝时的码（`review` / `pr-create` 落在只读仓库上）。
    nonisolated static let repositoryReadOnlyCode = "repository_readonly"

    nonisolated static let dispatchPolicy = ControlDispatcher<ControlRequest, ControlResponse>.Policy(
        notReady: ControlFailure(code: ControlFailureCode.appNotReady, message: "uGit 尚未完成启动"),
        controlDisabled: ControlFailure(
            code: ControlFailureCode.controlDisabled,
            message: "命令行接口未启用：请在 uGit「设置 › 命令行与技能」中开启「启用命令行接口」"
        ),
        mutationDenied: ControlFailure(
            code: "writes_disabled",
            message: "写操作未启用：请在 uGit「设置 › 命令行与技能」中开启「允许命令行写入」"
        )
    )

    /// `review` / `cleanup-scan` / `cleanup-apply` 要一直挂着：占长连接槽位，服务端的静默预算靠等待期间的 `ControlActivity.touch()` 续期。
    nonisolated static let serverLimits = ControlSocketServer<ControlRequest, ControlResponse>.Limits(
        maxActiveClients: 16, maxLongLivedClients: 4)
}

// MARK: - 接入 UControlKit

nonisolated extension ControlAction: ControlActionKind {
    /// 门禁矩阵（`ControlGateTests` 钉死）：`ping` 不看开关；读类要主开关；`pr-create` / `review` 还要写开关。
    /// 仓库级只读在 handler 里判（要先解析出是哪个仓库）。
    var gate: ControlGate {
        switch self {
        case .ping: .always
        case .repos, .accounts, .prList, .prView, .ciStatus, .draftMessage, .reveal, .cleanupScan, .cleanupLog: .enabled
        case .prCreate, .review, .cleanupApply, .cleanupUndo: .mutation
        }
    }

    var occupancy: ControlOccupancy {
        switch self {
        // 扫全部仓库（还可能先 fetch）要几十秒到几分钟，同样占长连接槽位，靠每判完一项 touch 续期。
        case .review, .cleanupScan, .cleanupApply: .longLived
        case .ping, .repos, .accounts, .prList, .prView, .prCreate, .ciStatus, .draftMessage, .reveal, .cleanupLog, .cleanupUndo: .short
        }
    }

    /// 会经 `repository` 这个仓库写东西（受仓库级只读约束）。`cleanup-apply` 的每一项可以各带仓库、
    /// `cleanup-undo` 的仓库来自每条记录，都由 handler 逐个判只读。
    var writesRepository: Bool {
        switch self {
        case .prCreate, .review, .cleanupApply: true
        case .ping, .repos, .accounts, .prList, .prView, .ciStatus, .draftMessage, .reveal, .cleanupScan, .cleanupLog, .cleanupUndo: false
        }
    }
}

nonisolated extension ControlRequest: ControlRequestEnvelope {}

nonisolated extension ControlResponse: ControlResponseEnvelope {
    static func controlFailure(id: String?, code: String, message: String) -> ControlResponse {
        .failure(id: id, code: code, message: message)
    }
}
