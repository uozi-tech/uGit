import Foundation

/// 「没有本地改动」页的一条建议（照 GitHub Desktop `app/src/ui/changes/no-changes.tsx`）。
///
/// 远端相关的至多一条（发布仓库 / 发布分支 / 拉取 / 推送 / 创建 PR / 查看 PR），排在最前并突出显示；
/// 当前分支有储藏时接着是「查看储藏」（Desktop 的 View stash）；之后固定是「在编辑器中打开」「在 Finder 中显示」，
/// 有托管网页时再加「在 GitHub / Gitea 查看」。
enum NoChangesSuggestion: Equatable, Identifiable {
    /// 没有 remote：去 PR 页发布到 GitHub / Gitea。
    case publishRepository
    /// 当前分支还没有上游：push `--set-upstream`。
    case publishBranch(remote: String, branch: String)
    case pull(remote: String, branch: String, behind: Int)
    case push(remote: String, branch: String, ahead: Int)
    /// 托管仓库上、已发布、与上游同步、不是默认分支、还没有打开的 PR。
    case createPullRequest(branch: String, platform: String)
    /// 当前分支已有打开的 PR。
    case viewPullRequest(number: Int, title: String, platform: String)
    /// 当前分支上有储藏（`count` 个，`message` 是最近那个的说明）：去储藏页查看 / 恢复。
    case viewStash(count: Int, message: String)
    /// `editor == nil`：没有可用的外部编辑器（说明里提示去设置 › 集成）。
    case openInEditor(editor: String?)
    case revealInFinder
    case viewOnWeb(platform: String)

    var id: String {
        switch self {
        case .publishRepository: "publish-repository"
        case .publishBranch: "publish-branch"
        case .pull: "pull"
        case .push: "push"
        case .createPullRequest: "create-pull-request"
        case .viewPullRequest: "view-pull-request"
        case .viewStash: "view-stash"
        case .openInEditor: "open-in-editor"
        case .revealInFinder: "reveal-in-finder"
        case .viewOnWeb: "view-on-web"
        }
    }

    /// 远端相关的那一条：突出显示（强调色图标、主按钮；不给整行铺色）。
    var isPrimary: Bool {
        switch self {
        case .publishRepository, .publishBranch, .pull, .push, .createPullRequest, .viewPullRequest: true
        case .viewStash, .openInEditor, .revealInFinder, .viewOnWeb: false
        }
    }

    /// 会跑 git 写操作 / 网络操作：仓库忙时置灰。打开编辑器、Finder、网页不受影响。
    var needsIdleRepository: Bool {
        switch self {
        case .publishBranch, .pull, .push: true
        default: false
        }
    }

    /// 「菜单在哪 + 快捷键」提示（快捷键与 `UGitCommands` / `BranchCommands` / `ExternalOpenMenuItems` 里的一致）：
    /// 快捷键画成按钮旁的键帽，菜单路径（`menuPath`）是没有说明的那几条的第二行、也是键帽的悬停提示。
    struct MenuHint: Equatable {
        var menu: String
        var item: String
        var shortcut: String?
    }

    var menuHint: MenuHint {
        let repositoryMenu = String(localized: "仓库")
        switch self {
        case .publishRepository, .viewPullRequest:
            return MenuHint(menu: repositoryMenu, item: String(localized: "PR 与发布…"), shortcut: nil)
        case .publishBranch, .push:
            return MenuHint(menu: repositoryMenu, item: String(localized: "推送"), shortcut: "⌘P")
        case .pull:
            return MenuHint(menu: repositoryMenu, item: String(localized: "拉取"), shortcut: "⇧⌘P")
        case .createPullRequest:
            return MenuHint(menu: String(localized: "分支"), item: String(localized: "新建 PR…"), shortcut: "⌥⌘R")
        case .viewStash:
            return MenuHint(menu: repositoryMenu, item: String(localized: "储藏"), shortcut: "⌘4")
        case .openInEditor:
            return MenuHint(menu: repositoryMenu, item: String(localized: "在编辑器中打开"), shortcut: "⇧⌘A")
        case .revealInFinder:
            return MenuHint(menu: repositoryMenu, item: String(localized: "在 Finder 中显示"), shortcut: "⇧⌘F")
        case .viewOnWeb(let platform):
            return MenuHint(menu: repositoryMenu, item: String(localized: "在 \(platform) 查看"), shortcut: "⌥⌘G")
        }
    }

    /// 「「仓库」菜单 › 推送」。
    var menuPath: String {
        let hint = menuHint
        return String(localized: "「\(hint.menu)」菜单 › \(hint.item)")
    }

    var title: String {
        switch self {
        case .publishRepository: String(localized: "把仓库发布到 GitHub / Gitea")
        case .publishBranch: String(localized: "发布当前分支")
        case .pull(let remote, _, let behind): String(localized: "从 \(remote) 拉取 \(behind) 个提交")
        case .push(let remote, _, let ahead): String(localized: "推送 \(ahead) 个提交到 \(remote)")
        case .createPullRequest: String(localized: "为当前分支创建 PR")
        case .viewPullRequest(let number, _, _): String(localized: "查看当前分支的 PR #\(number)")
        case .viewStash(let count, _):
            count > 1 ? String(localized: "当前分支有 \(count) 个储藏的改动") : String(localized: "当前分支有储藏的改动")
        case .openInEditor: String(localized: "在外部编辑器中打开仓库")
        case .revealInFinder: String(localized: "在 Finder 中查看仓库文件")
        case .viewOnWeb(let platform): String(localized: "在浏览器中打开 \(platform) 上的仓库页面")
        }
    }

    var detail: String? {
        switch self {
        case .publishRepository:
            String(localized: "此仓库目前只在本机。发布到 GitHub 或 Gitea 后即可分享并与他人协作。")
        case .publishBranch(let remote, let branch):
            String(localized: "分支 \(branch) 尚未发布到 \(remote)。发布后他人才能看到它，也才能为它创建 PR。")
        case .pull(_, let branch, _):
            String(localized: "分支 \(branch) 落后上游，先拉取远端的新提交再继续工作。")
        case .push(_, let branch, _):
            String(localized: "分支 \(branch) 上有未推送的本地提交，推送后他人才能看到。")
        case .createPullRequest(let branch, let platform):
            String(localized: "分支 \(branch) 已发布到 \(platform)，可以发起 PR 请他人审阅与合并。")
        case .viewPullRequest(_, let title, _):
            title
        case .viewStash(let count, let message):
            count > 1
                ? String(localized: "最近的一个是「\(message)」。在「储藏」页查看内容后，再决定恢复还是删除。")
                : String(localized: "「\(message)」。在「储藏」页查看内容后，再决定恢复还是删除。")
        case .openInEditor(let editor):
            editor.map { String(localized: "用 \($0) 打开（可在「设置 › 集成」中更换）。") }
                ?? String(localized: "没有可用的外部编辑器，请在「设置 › 集成」中选择。")
        case .revealInFinder, .viewOnWeb:
            nil
        }
    }

    var actionTitle: String {
        switch self {
        case .publishRepository: String(localized: "发布仓库")
        case .publishBranch: String(localized: "发布分支")
        case .pull(let remote, _, _): String(localized: "拉取 \(remote)")
        case .push(let remote, _, _): String(localized: "推送 \(remote)")
        case .createPullRequest: String(localized: "新建 PR")
        case .viewPullRequest: String(localized: "查看 PR")
        case .viewStash: String(localized: "查看储藏")
        case .openInEditor(let editor): editor.map { String(localized: "在 \($0) 中打开") } ?? String(localized: "在编辑器中打开")
        case .revealInFinder: String(localized: "在 Finder 中显示")
        case .viewOnWeb(let platform): String(localized: "在 \(platform) 查看")
        }
    }

    /// 行首图标（圆角小方块里）的 SF Symbol。
    var systemImage: String {
        switch self {
        case .publishRepository, .publishBranch: "icloud.and.arrow.up"
        case .pull: "arrow.down.circle"
        case .push: "arrow.up.circle"
        case .createPullRequest, .viewPullRequest: "arrow.triangle.pull"
        case .viewStash: "tray.full"
        case .openInEditor: "chevron.left.forwardslash.chevron.right"
        case .revealInFinder: "folder"
        case .viewOnWeb: "safari"
        }
    }
}

/// 挑选建议卡片用到的仓库状态（纯值，可单测；视图从 `RepositoryModel` 与托管模型拼出来）。
struct NoChangesContext: Equatable {
    /// 当前本地分支；分离头指针时为 nil。
    var branch: String?
    /// HEAD 已有提交（新仓库还没提交时为 false）。
    var hasCommits: Bool
    var hasRemotes: Bool
    /// 同步按钮的主操作（`RepositoryModel.syncAction`）。
    var syncAction: SyncAction?
    /// 上游所在的 remote；没有上游时用默认 remote（推送 / 发布的目标）。
    var remote: String?
    /// 合并 / 变基等进行中：不给远端建议（先把进行中的操作做完）。
    var operationInProgress: Bool = false
    /// 解析到托管仓库与账号时的信息；没有托管（或还没解析到）为 nil。
    var hosting: Hosting?
    /// 外部编辑器名；没有可用的为 nil。
    var editorName: String?
    /// 「在 GitHub / Gitea 查看」的平台名；仓库没有托管网页时为 nil（不显示这张卡）。
    var webPlatform: String?
    /// 当前分支上的储藏（`RepositoryModel.currentBranchStashes`）；没有时为 nil。
    var stash: Stash?
    /// 上游分支（`origin/main`）；没有上游时为 nil。只用在标题下的那句状态里。
    var upstream: String?
    /// HEAD 的短 SHA（分离头指针时写进状态句）。
    var headShortSHA: String?

    struct Stash: Equatable {
        var count: Int
        /// 最近那个储藏的说明。
        var message: String
    }

    struct Hosting: Equatable {
        var platform: String
        var defaultBranch: String
        /// PR 列表读到了：没读到之前不建议「创建 PR」（免得已有 PR 时先闪一下「创建」）。
        var pullRequestsLoaded: Bool
        /// 当前分支（同一仓库内）打开着的 PR。
        var openPullRequest: PullRequest?
        /// 当前分支（已推送的上游）相对默认分支的新提交数；还没比完或比不了为 nil。为 0 时没东西可合并，不建议建 PR。
        var commitsAheadOfDefault: Int? = nil

        struct PullRequest: Equatable {
            var number: Int
            var title: String
        }
    }

    /// 标题下的一句话：在哪个分支、相对上游差多少。数字与同步按钮同源（`syncAction`），这里只是把
    /// 「干净」和「接下来该推 / 该拉」连成一句，不重复状态栏的刷新时间。
    var summary: String {
        guard hasCommits else {
            return String(localized: "仓库还没有提交。在仓库目录里添加文件后，改动会出现在左侧。")
        }
        guard let branch else {
            return headShortSHA.map { String(localized: "当前是分离头指针（\($0)），工作区没有未提交的改动。") }
                ?? String(localized: "当前是分离头指针，工作区没有未提交的改动。")
        }
        guard let upstream else {
            return String(localized: "分支 \(branch) 上没有未提交的改动。")
        }
        switch syncAction {
        case .fetch:
            return String(localized: "分支 \(branch) 上没有未提交的改动，与 \(upstream) 同步。")
        case .push(let ahead):
            return String(localized: "分支 \(branch) 上没有未提交的改动，领先 \(upstream) \(ahead) 个提交。")
        case .pull(let behind, let ahead) where ahead > 0:
            return String(localized: "分支 \(branch) 上没有未提交的改动，领先 \(upstream) \(ahead) 个、落后 \(behind) 个提交。")
        case .pull(let behind, _):
            return String(localized: "分支 \(branch) 上没有未提交的改动，落后 \(upstream) \(behind) 个提交。")
        case .forcePush:
            return String(localized: "分支 \(branch) 上没有未提交的改动，与 \(upstream) 已分叉。")
        case .publish, nil:
            return String(localized: "分支 \(branch) 上没有未提交的改动。")
        }
    }

    /// 按状态挑选卡片：远端相关的至多一张在最前，之后是储藏（当前分支有的话）、编辑器、Finder、网页。
    var suggestions: [NoChangesSuggestion] {
        var result: [NoChangesSuggestion] = []
        if let remote = remoteSuggestion { result.append(remote) }
        if let stash, stash.count > 0 { result.append(.viewStash(count: stash.count, message: stash.message)) }
        result.append(.openInEditor(editor: editorName))
        result.append(.revealInFinder)
        if let webPlatform { result.append(.viewOnWeb(platform: webPlatform)) }
        return result
    }

    /// 同 Desktop `renderRemoteAction`：没有 remote → 发布仓库；没有上游 → 发布分支；落后 → 拉取；领先 → 推送；
    /// 推荐强推（本地改写过已推送的历史）时不给建议；与上游同步时在托管仓库的非默认分支上 → 创建 / 查看 PR。
    private var remoteSuggestion: NoChangesSuggestion? {
        guard !operationInProgress, hasCommits, let branch else { return nil }
        guard hasRemotes else { return .publishRepository }
        let remote = remote ?? "origin"
        switch syncAction {
        case .publish(let target): return .publishBranch(remote: target, branch: branch)
        case .pull(let behind, _): return .pull(remote: remote, branch: branch, behind: behind)
        case .push(let ahead): return .push(remote: remote, branch: branch, ahead: ahead)
        case .forcePush, nil: return nil
        case .fetch: break
        }
        guard let hosting, hosting.pullRequestsLoaded else { return nil }
        if let pullRequest = hosting.openPullRequest {
            return .viewPullRequest(number: pullRequest.number, title: pullRequest.title, platform: hosting.platform)
        }
        guard branch != hosting.defaultBranch, hosting.commitsAheadOfDefault != 0 else { return nil }
        return .createPullRequest(branch: branch, platform: hosting.platform)
    }
}
