import Foundation

/// 全部 `UserDefaults` / `@AppStorage` / `@SceneStorage` 键名的唯一出处（照 uTerm `DefaultsKey`）。
///
/// **已有键的字符串值一个字都不能改**：已安装用户的设置就存在这些键下，改了等于把那项设置清零。
/// `DefaultsKeyTests` 把每个值钉死；`SourceGuardTests` 拦生产代码里新写的裸 `forKey: "…"` /
/// `@AppStorage("…")` / `@SceneStorage("…")`。新增键加在这里（并在 `DefaultsKeyTests` 补一行），
/// 再在用到的地方引用常量。原先散在各类型上的常量（`BackgroundFetchSettings.enabledKey` 等）保留为
/// 指向这里的别名。
nonisolated enum DefaultsKey {
    // MARK: - 设置

    /// 后台定时 fetch 开关（缺键 = 开）。
    static let backgroundFetchEnabled = "backgroundFetchEnabled"
    /// 后台定时 fetch 间隔（分钟）。
    static let backgroundFetchMinutes = "backgroundFetchMinutes"
    /// 用户指定的 git 路径；空串 = 自动检测。
    static let gitExecutablePath = "gitExecutablePath"
    /// 设置窗口当前页签（`SettingsRoot.Tab`）。
    static let settingsTab = "settingsTab"
    /// 推送时带上附注 tag（`git push --follow-tags`；缺键 = 关）。
    static let pushFollowTags = "push.followTags"
    /// 提交时加 `Signed-off-by`（`git commit --signoff`；更改页提交区的开关，缺键 = 关）。
    static let commitSignoff = "commit.signoff"

    // MARK: - 集成（设置 ▸ 集成，`ExternalAppChoice.rawValue`：空 = 自动、`bundle:<id>`、`path:<.app>`）

    /// 外部编辑器。
    static let integrationEditor = "integrations.editor"
    /// 外部终端。
    static let integrationTerminal = "integrations.terminal"

    // MARK: - 通知（M6，设置 ▸ 通用）

    /// 系统通知总开关（缺键 = 开；首次真要发通知时才请求授权）。
    static let notificationsEnabled = "notifications.enabled"
    /// 后台获取发现远端有新提交（缺键 = 开）。
    static let notifyRemoteCommits = "notifications.remoteCommits"
    /// PR 的 CI 检查跑完（失败 / 通过；缺键 = 开）。
    static let notifyChecks = "notifications.checks"
    /// 窗口不在前台时长操作完成（缺键 = 开）。
    static let notifyLongOperations = "notifications.longOperations"

    // MARK: - AI 与内置助手（M5）

    /// 当前选中的 AI provider（UUID 字符串）。只存 uGit 本地，不写回三个 app 共享的 provider 记录。
    static let aiSelectedProviderID = "ai.selectedProviderID"
    /// 当前选中的模型 ID（同上，只存本地）。
    static let aiSelectedModel = "ai.selectedModel"
    /// 自定义提交信息提示词（空 = CommitMessageKit 默认）。
    static let aiCommitMessagePrompt = "ai.commitMessagePrompt"
    /// 处于只读模式的仓库路径（数组，`RepositoryAccess`）：助手只剩读工具，命令行写动作拒绝。
    static let agentReadOnlyRepositories = "agent.readOnlyRepositories"
    /// 助手输入区选的思考深度（字典：`<provider UUID>|<模型>` → 档位）。由 AgentKit 的 `AgentReasoningPreferences`
    /// 读写（uTerm / uTable 同一个键，各存各的 defaults）；表里记一份防止被别处占用。
    static let agentReasoningEffort = "agent.reasoningEffort.v1"

    // MARK: - 命令行接口与后台（M5，`scripts/ugitctl` 也读前两个与按需启动键，值不能改）

    /// 命令行接口主开关（缺键 = 关）。
    static let controlEnabled = "control.enabled"
    /// 允许命令行写入（`pr-create` / `review`；缺键 = 关）。
    static let controlAllowWrites = "control.allowWrites"
    /// 登录后在后台启动（UControlKit `BackgroundServiceSettings.Keys.launchAtLogin`）。
    static let backgroundLaunchAtLogin = "background.launchAtLogin"
    /// 允许 CLI 按需启动（UControlKit `BackgroundServiceSettings.Keys.allowOnDemandLaunch`）。
    static let backgroundAllowOnDemandLaunch = "background.allowOnDemandLaunch"
    /// 允许命令行直接清理「可清理」项（`cleanup-apply` 全是 safe 时不弹审阅；缺键 = 关）。
    static let cleanupAutoApplySafe = "cleanup.autoApplySafe"
    /// 清理窗口里给各仓库选的基准（字典：规范化的仓库路径 → 基准，如 `origin/dev`；`CleanupBaseChoices`）。
    static let cleanupBases = "cleanup.baseByRepository"

    // MARK: - diff 视图（M6，`DiffPreferences`）

    /// 统一 / 并排（`DiffViewMode`）。
    static let diffViewMode = "diff.viewMode"
    /// 忽略空白（`GitDiffWhitespace`：none / ignoreAll / ignoreChange）。
    static let diffWhitespace = "diff.whitespace"
    /// 图片 diff 的显示方式（`DiffImageMode`）。
    static let diffImageMode = "diff.imageMode"
    /// 语法高亮开关（缺键 = 开）。
    static let diffSyntaxHighlighting = "diff.syntaxHighlighting"
    /// 制表符宽度（2 / 4 / 8，缺键 = 4，`DiffLayout.tabWidthChoices`）。
    static let diffTabWidth = "diff.tabWidth"

    // MARK: - 记住的选择 / 缓存

    /// 登录 shell 的 PATH 缓存（启动时先用它，后台再刷新）。
    static let cachedLoginShellPATH = "cachedLoginShellPATH"
    /// 克隆弹窗上次选的父目录。
    static let cloneParentDirectory = "cloneParentDirectory"
    /// 从托管仓库选择器克隆时用 HTTPS 还是 SSH（`CloneRemoteProtocol`）。
    static let cloneRemoteProtocol = "cloneRemoteProtocol"
    /// 新建仓库弹窗上次选的父目录（`NewRepositoryModel`；没有时退回克隆的父目录）。
    static let newRepositoryParentDirectory = "newRepository.parentDirectory"
    /// 首次启动的「设置 git 身份」弹窗点过「稍后」：之后启动不再主动弹（提交前的检查照旧）。
    static let identityOnboardingDismissed = "onboarding.identityDismissed"
    /// 托管账号资料（JSON，不含 token）。
    static let hostingAccounts = "hostingAccounts.v1"
    /// 各仓库没提交的提交说明草稿（JSON，按仓库路径，`CommitDraftStore`）。
    static let commitDrafts = "commitDrafts.v1"
    /// 仓库列表里工作树的显示方式（`RepositoryGrouping.WorktreeDisplay`：隐藏 / 挂在主仓库下）。
    static let libraryWorktreeDisplay = "library.worktreeDisplay"

    // MARK: - 可拖栏宽（`PaneWidth`，单位 pt，松手才写）

    static let paneWidthChangesList = "paneWidth.changesList"
    static let paneWidthHistoryList = "paneWidth.historyList"
    static let paneWidthHistoryDetail = "paneWidth.historyDetail"
    static let paneWidthBranchesList = "paneWidth.branchesList"
    static let paneWidthStashList = "paneWidth.stashList"
    static let paneWidthGraphList = "paneWidth.graphList"
    static let paneWidthGraphDetail = "paneWidth.graphDetail"
    /// 提交详情（图谱页、分支页）里改动文件那一列。
    static let paneWidthCommitFiles = "paneWidth.commitFiles"
    static let paneWidthWorktreesList = "paneWidth.worktreesList"
    /// 工作树页详情「提交」标签的提交表格、「图谱」标签的图谱表格。
    static let paneWidthWorktreeCommits = "paneWidth.worktreeCommits"
    static let paneWidthWorktreeGraph = "paneWidth.worktreeGraph"
    static let paneWidthConfigForm = "paneWidth.configForm"
    /// 清理窗口的列表栏宽。
    static let paneWidthCleanupList = "paneWidth.cleanupList"

    // MARK: - 窗口恢复（`@SceneStorage`，每个窗口一份）

    /// 本窗口打开的仓库路径。
    static let sceneRepositoryPath = "repositoryPath"
    /// 本窗口的功能页（`WorkspaceSection`）。
    static let sceneSection = "section"

    // MARK: - 启动参数（参数域，只读）

    /// Debug 冒烟入口：`-UGitOpenRepository <路径>`。
    static let launchOpenRepository = "UGitOpenRepository"
    /// Debug 冒烟入口：`-UGitInitialSection history|branches|stashes|pullRequests|issues|graph|worktrees|config`。
    static let launchInitialSection = "UGitInitialSection"

    // MARK: - 诊断（只读；用户用 `defaults write` 或启动参数打开）

    /// 表格坐标诊断日志（`GeometryDiagnostics`，缺键 = 关；启动时读一次）。
    static let geometryDiagnostics = "UGitGeometryDiagnostics"

    // MARK: - 系统 / 进程内参数域

    /// 系统「连按窗口标题栏」的动作（全局域，只读）。
    static let appleActionOnDoubleClick = "AppleActionOnDoubleClick"
    /// 滚动条样式。只写进程内参数域（`OverlayScrollers`），不写用户偏好。
    static let appleShowScrollBars = "AppleShowScrollBars"
}
