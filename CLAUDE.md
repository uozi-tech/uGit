# uGit

uGit 的原生 Swift 重写，规划见 `docs/native-swift-plan.md`（决策 §2、结构 §3、里程碑 §7），抽包方案见 `docs/uappkit-extraction.md`。
主线是 `main`：2026-11-19 原生版（原 `native` 分支，独立根提交）以合并提交 `7fe4e7b48b` 接替 Electron 版，内容取原生版；
Electron 版的历史仍在 `main` 里（该合并提交的第一个父提交 `de8d0ab6bd` 是 Electron 版的最后一个提交）。

## 技术栈

- macOS 26+，SwiftUI + 必要的 AppKit。App target 用 Swift 6 语言模式、`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`、approachable concurrency（同 uTerm）。
- 状态：`@Observable` + `@MainActor`，不引入 TCA。
- git 引擎：调用用户的 git CLI（默认 `/usr/bin/git`，以后在设置里可改），不用 libgit2。
- **不开沙盒**，开 hardened runtime，Developer ID 分发（发版链路见下文「发版」）；Sparkle 2 自动更新（M7，版本钉在 Makefile 的 `SPARKLE_VERSION`）。
- 依赖：本地包 `Packages/GitKit` / `HostingKit` / `CommitMessageKit`；远程 uAppKit（`https://github.com/uozi-tech/uAppKit.git`，upToNextMinor 2.5.4；`UD.rowSelected` 是 `@MainActor` 跟随强调色，nonisolated 场景用 `UD.rowSelectedDefault`），用 `UDesignKit`、`UAppKitBridge`（跨屏拖窗口修正）、`AgentProviders`（三个 app 共享的 AI provider）、`AgentRuntime` / `AgentRuntimeUI`（内置助手）、`UControlKit` / `UControlKitUI`（本机 IPC、技能安装、后台登录项）。
- M5 的 entitlement：iCloud 容器 `iCloud.com.uozi.shared`（CloudKit）+ 共享钥匙串组 `$(AppIdentifierPrefix)com.uozi.shared`（**不能排第一**），只为共享 AI provider；发版导出要嵌 Developer ID 描述文件。Debug 不签名构建没有这两项，自动退回只存本机。
- 本地化：`uGit/Localizable.xcstrings`，源语言 zh-Hans，界面文案写中文，用 `String(localized:)` / `Text("…")`。

## 目录

```
Config/Version.xcconfig     MARKETING_VERSION 唯一真值源
Packages/GitKit/            纯逻辑 SwiftPM 包（无 UI）
  Sources/GitKit/Runner/      GitRunner / GitExecution（Process 封装）、GitError
  Sources/GitKit/Parsers/     status v2、log、统一 diff、分支 / tag / stash、--progress、子模块、LFS 指针与进度、冲突标记计数、⌘K 索引（轻量 log / ls-files）：
                              模型 + 参数 + 解析器
  Sources/GitKit/Operations/  GitClient：读命令（GitClient.swift）与写命令（GitClient+Write.swift）；历史改写
                              （+History：reset / 多提交拣选 / 非交互 rebase -i 的 reorder · squash · reword、
                              GitRewritePlanner、merge-base）、tag（+Tags）；提交说明 / co-author、进行中操作检测
                              （GitOperationState）、.gitignore 规则
  Sources/GitKit/Patch/       按行暂存 / 取消暂存 / 丢弃的补丁生成（GitPatchBuilder，纯函数）
  Sources/GitKit/Cleanup/     分支与工作树清理的判定（docs/branch-cleanup.md）：证据收集 cleanupScan（祖先 → 共同祖先（整仓库
                              一次 --contains）→ cherry → merge-tree 内容比对；未提交改动在 base 的临时 index 上反向套用；
                              按 sha 去重后有界并行，跨扫描的落地结论缓存 GitCleanupScanCache）+ 纯函数 GitCleanupClassifier；
                              执行原语（+CleanupApply：补丁 / 未跟踪文件 / bundle / 核对 sha 后删分支 / 按 sha 恢复 /
                              --force-with-lease 删与恢复远端分支）；约定目录（.claude/worktrees 等）里的孤儿目录
  Sources/GitKit/Credentials/ askpass 提示解析、GitCredentialHost（按协议 + 主机 + 端口匹配）
  Sources/GitKitTestSupport/  TemporaryRepository 临时仓库夹具
  Tests/GitKitTests/          解析器单测（手写 fixture）+ 真实 git 集成测试（含本地裸仓库当 remote）
Packages/HostingKit/        纯逻辑 SwiftPM 包：GitHub / GHE / Gitea API 客户端、OAuth（GitHub 设备码；Gitea 授权码 + PKCE +
                            127.0.0.1 回环回调；OAuthTokenRefresher 单飞续期）、账号匹配、头像候选、CI 汇总
Packages/GitGraphKit/       纯逻辑 SwiftPM 包：Git Graph 车道布局（增量追加）、几何、配色、过滤
Packages/CommitMessageKit/  纯逻辑 SwiftPM 包：提交信息提示词（随机 token 包 diff）、OpenAI / Anthropic 请求体、回复解析
Config/OAuth.xcconfig       GitHub OAuth App 的 client id（设备码流程，无 secret、无回调 scheme；id 不是秘密，官方 App 的 id
                            入库）；不入库的 OAuth.local.xcconfig 可覆盖成自己的 App
uGitAskpass/                ugit-askpass：GIT_ASKPASS / SSH_ASKPASS 蹦床（命令行工具 target，嵌入 Contents/MacOS）
uGit/Assets.xcassets/AppIcon.appiconset  应用图标（低多边形香蕉、奶油色圆角底，取自已发布的 Electron 3.5.39 的 Assets.car；Debug / Release 同一套）
scripts/promo/              宣传片：演示仓库生成脚本、渲染 / 合成脚本、合成器（composer/）
scripts/ui-gallery/         界面画廊：演示工作区与场景仓库（make-workspace.sh）、拼页 / 对比脚本（照搬 uTable）
uGitBackgroundLauncher/     登录项 launcher（沙盒，嵌入 Contents/Library/LoginItems；SMAppService.loginItem 用）
skills/ugit/                AI 技能（SKILL.md），构建时连同 scripts/ugitctl 拷进 Contents/Resources/Skills/ugit/
scripts/ugitctl             命令行客户端（Python；`# BEGIN uctl-core` 区段由 uAppKit/Tools/uctl/sync-core.sh 回写，不手改）
scripts/build-phases/       Run Script 调的脚本（拷技能与客户端、嵌入登录项），vendor 自 uAppKit/Tools/xcode
uGit/App/                   @main 入口（CLI 按需启动拒绝检查）、菜单命令（「编辑 ▸ 查找」是 AppKit 层插的 FindMenu；
                            「分支」菜单 BranchCommands；「关于 uGit」AboutCommands 打开设置 › 关于；外部打开 ExternalOpenMenu）、
                            AppServices（共享 GitEnvironment / 仓库库 / 凭据代理 / HostingServices / 提交说明草稿
                            CommitDraftStore / AgentHub / 命令行接口 / 登录项 / 技能 / 自动更新）、退出确认
                            （QuitGuard）、WindowRegistry
uGit/App/Updater/           自动更新（M7）：SoftwareUpdater（UpdaterAvailability：Debug / 测试宿主 / 缺配置时不启动）、
                            UpdaterDriver 协议、SparkleUpdaterDriver（**全 App 唯一 import Sparkle**，SourceGuardTests 守着）、
                            「uGit ▸ 检查更新…」菜单；装更新重启前经 QuitGuard.postponeWhileBusy 等写操作收尾
uGit/Core/Accounts/         账号存储（UserDefaults + 钥匙串 `uGit - <endpoint>`；OAuth 账号的 refresh token 存另一条
                            `<login> (refresh token)`，每账号一个续期器）、登录流程、按主机（含端口）给 git 凭据
                            （AccountCredentialProvider 接进 CredentialBroker，交出前确保 token 未过期）
uGit/Core/Hosting/          每仓库托管状态（PR / CI / 发布）、CI 节流缓存、头像缓存、托管仓库列表
uGit/Core/Markdown/         Markdown 块级切分（MarkdownDocument，纯值、可单测；PR 正文与评论用，界面是 UI/Common 的 MarkdownBodyView，SwiftUI 里用外壳 MarkdownView / 懒加载的 MarkdownBlocks）
uGit/Core/Environment/      git 路径检测与校验、登录 shell PATH、错误文案
uGit/Core/Credentials/      CredentialProvider 协议、CredentialBroker（askpass 服务端 + provider 链 + 弹窗队列）、钥匙串
uGit/Core/Clone/            克隆弹窗状态（CloneModel）
uGit/Core/Library/          仓库列表（SwiftData，本地）、分组、仓库下拉的过滤、工作区扫描、仓库行的改动 / 领先落后指示器
                            （RepositoryIndicatorStore：后台轻量 status，限流 2 并发、git 环境就绪后先查一轮再每 5 分钟一轮、回到前台补查；打开着的仓库用自己的 status）
uGit/Core/CommandPalette/   ⌘K：候选（仓库 / 分支 / tag / 提交 / 文件 / 储藏 / 工作树 / PR / Issue / 命令）、打分与分组
                            （CommandPaletteSearch，纯函数、后台跑）、每仓库的文件与提交索引（CommandPaletteIndex，后台读）、
                            选中后的动作（WindowModel.performPaletteAction）
uGit/Core/Repository/       RepositoryModel（status / 分支 / 历史 / stash / tag / 子模块 / 进行中操作）、写操作
                            （+Operations / +Sync / +History 改写历史与撤销 / +Changes 更改页批量与撤销提交 / +Tags /
                            +Submodules）、FSEvents 监听、刷新调度
uGit/Core/Changes/          更改页文件列表的目录树（ChangeTree：前序排序、单子目录链压成一行、折叠展开，纯值、可单测；
                            选中 / 键盘与折叠状态在 ChangesModel，行视图 UI/Changes/ChangesTreeList）
uGit/Core/Diff/             diff 版式模型（DiffLayout，纯值、可单测；含展开上下文的区段 / 折叠行）、并排行对齐
                            （DiffSplitLayout）、行选择、加载（DiffLoader：classifier 扩展点按序识别子模块、LFS 指针、
                            图片；DiffBlobSource 按比较对象读新旧两侧，三点比较的旧侧是 merge-base）、
                            hunk 跳转与查找、语法高亮（跨行状态表 DiffSyntaxStates：hunk 内连续行推出，
                            再用新旧全文 ≤1 MB 升级并逐行核对）、行内逐词高亮（DiffInlineChanges：Desktop 配对规则、
                            词级 LCS、按可见行惰性缓存）、diff 偏好（DiffPreferences，含制表符宽度）
uGit/Core/Window/           WindowModel（每窗口状态、保活的页、@SceneStorage 恢复计划）
uGit/Core/AI/               AIServices（共享 provider + 本地选中的 provider / 模型，模型列表来源可注入）、思考深度
                            （AgentReasoningPreferences）、CommitMessageGenerator（60 秒总时限）
uGit/Core/Agent/            内置助手：AgentHub、AssistantModel（scope = 仓库）、git 工具与审批策略、仓库级只读、
                            `run_git` 的命令分级（GitCommandRules：只读白名单 / 永远人工，按参数数组判）、
                            单轮工具结果的出站预算（AssistantContextBudget）
uGit/Core/Control/          本机 IPC（计划 §6.2）：协议与门禁矩阵、ControlHandler、路径限定（只认已管理的仓库）、
                            ReviewCenter（外部提交推进来等用户确认）、技能 catalog、`cleanup-scan`（ControlCleanup）、
                            `cleanup-apply / log / undo`（ControlCleanupApply）
uGit/Core/Cleanup/          分支与工作树清理（docs/branch-cleanup.md）：扫哪些仓库（按公共 git 目录去重）、基准与默认分支
                            （定不下来不猜，报 base_unresolved + 候选；用户按仓库选的基准 CleanupBaseChoices）、可选 fetch、
                            逐仓库的扫描事件（CleanupScanService，命令行与清理窗口共用；判定在 GitKit）；按 token 复核 +
                            先工作树后分支的执行与归档（CleanupExecutor）、清理记录与归档目录（CleanupStore）、
                            审阅面板的等待与执行登记（CleanupCenter，界面 UI/Cleanup/CleanupReviewSheet）、原因码文案；
                            「仓库 ▸ 清理分支与工作树…」窗口的状态（CleanupModel：范围、逐仓库到达 / 进度 / 取消 / 过期标记、
                            按仓库选基准、预先算好的行数据、预选与联动勾选、执行、10 秒撤销）；
                            联网的凭据通道与 PR 证据（CleanupNetwork：CleanupNetwork / CleanupPullRequests）；能腾出的空间
                            （CleanupSizes）；分支页 / 工作树页逐项的「已合并」标记（CleanupHints，后台离线扫本仓库）
uGit/Core/Notifications/    系统通知（AppNotifier：远端新提交 / PR 的 CI / 长操作；发送层可注入，测试不请求授权）
uGit/Core/Preferences/      DefaultsKey：全部偏好键的唯一出处（DefaultsKeyTests 钉值）
uGit/Core/Graph/            Git Graph：分批加载（GitGraphKit 布局）、搜索、按修订过滤（GraphModel / GraphSnapshot；图谱页是单个
                            分支，工作树页是「HEAD + 基准」）；别的工作树的 HEAD 挂工作树芯片（GraphWorktreeTips，在 UI/Graph）
uGit/Core/Worktree/         工作树列表与新建草稿（WorktreesModel，详情标签 / 基准分支 / 范围也在这里）、选中工作树未提交改动的
                            只读预览（WorktreeChangesModel；本窗口仓库直接用更改页的分区）、「提交」标签（WorktreeHistoryModel：
                            `<基准>..<HEAD>` / 完整历史，在主仓库按 HEAD sha 读）、列表行与概览的状态汇总（WorktreeSummaryStore，
                            限流 2）、列表行与概览的展示规则（WorktreePresentation：认出生成的名字、行副标题、行尾三列，纯函数）；
                            接线在 RepositoryModel+WorktreeDetail（docs/worktree-enhancements.md）
uGit/Core/Config/           本地 git 配置编辑（ConfigEditorModel：临时文件校验后原子覆盖；表单经 ConfigForm 去抖由 git 写进草稿）、
                            ConfigSyntax（语法高亮与增量重算范围、报错行号、缩进）
uGit/Core/Integrations/     外部编辑器 / 终端（ExternalApps：按 bundle id 检测、「自动」顺序、设置 › 集成的选择）
uGit/Core/Identity/         git 身份（git var 检测、「设置 git 身份」弹窗、用户级 user.* / init.defaultBranch；身份变化发
                            `.gitIdentityDidChange`，提交框头像据此刷新）
uGit/Core/NewRepository/    新建仓库（init → 身份 → 模板 → 首个提交）；模板在 uGit/Resources/RepositoryTemplates/（随包，不联网）
uGit/UI/Accent/             AppKit 视图的强调色（AccentNSPalette / AccentChangeObserver）
uGit/UI/Common/             自绘字体兜底（DrawFont）、全应用 overlay 滚动条（OverlayScrollers / OverlayScrollView）、
                            可拖栏宽（ResizablePane）、隐藏页保活（appKitScreenHidden）、双击（onDoubleClick）、
                            滚动时压住 hover（scrollHoverGate / hoverGated、AppKit 的 ScrollHoverSuppression）、
                            文件行右键（FileRowMenu：更改 / 历史 / 储藏 / 图谱共用）、原生列表（NativeList/：NSTableView + 自绘行，
                            会变多的列表都用它，用法见下「交互与性能」）、原生长文本（PlainTextEditor 编辑、ReadOnlyTextView 只读）、
                            分栏隔离（LayoutBarrier）、懒列表容器（LazyScrollView：剩下的 `LazyVStack` 一律包它，不显示会跳的滚动条，
                            SourceGuardTests 守着）、表格坐标诊断
                            （GeometryDiagnostics：默认关，记表格几何 / 按下的命中链 / 拖放落点）
uGit/UI/                    Shell（标题栏 + 同步按钮；自绘窗口外壳 WindowTitleBar / customWindowChrome，主窗口与清理窗口共用 / 导航轨 / 状态栏 / ⌘K / 进行中状态条 / 弹窗）、Changes（提交框
                            CommitEditor、无改动空状态 NoChangesView）、History（NSTableView；提交详情头部 CommitSummaryHeader +
                            CommitFileList 与图谱页共用，署名 / CI 徽标 CommitMetaBadges）、Branches、Stash、PullRequests、Clone（URL / GitHub / Gitea）、
                            Diff（AppKit 自绘：统一 / 并排、查找条、图片 diff 画布、子模块说明；一行工具条 DiffToolbarView /
                            DiffToolbarMetrics，右侧动作槽 DiffToolbarAction、标题 DiffToolbarHeader；首次加载新侧 ≤1 MB 时预读全文，
                            末段行数已知）、Settings（通用 / Git /
                            账号 / AI / 集成 / 命令行与技能 / 关于）、Hosting（选择器 / CI 浮层）、Assistant（右侧助手面板、外部审阅
                            弹窗、AIModelMenu；助手入口图标统一 AssistantSymbol 消息气泡，sparkles 只给「AI 生成」）、Graph（NSTableView + Core Graphics 自绘）、Worktree、Config、NewRepository（AppKit）、Cleanup（清理窗口：外壳 / 标题栏 / 底栏 CleanupWindowView、左栏 CleanupListView、右栏 CleanupDetailView、扫描中
                            CleanupScanStatusView；命令行的清理审阅面板、工作树页 / 分支页的入口按钮）
uGitTests/                  App 层单测（Swift Testing；要 XCTSkip 或独占计时的用 XCTest）
  UI/                         进程内界面测试（测试窗口 + AX / 按键驱动，串行）
  Support/                    UIProbe（测试窗口、AX、按键、渲染统计）、UIFixture（隔离的库 / defaults / git）、
                              HostingStub（URLProtocol 桩）、ControlHarness（命令行 handler 全套私有依赖 + 桩模型）、
                              UICatalog/（界面画廊目录：每个页面 / 状态一条记录，见 docs/ui-catalog.md）
  Control/ AI/ Agent/         门禁矩阵、路径限定、ugitctl 端到端（真 socket）、提交信息、助手工具与审批
  Promo/                      宣传片素材渲染（设 PROMO_OUT 才跑，见 docs/promo.md）
  UI/UICatalogSnapshotTests   界面画廊出图（设 UI_GALLERY_OUT 才跑，入口 make gallery）
```

## 命令

- `make build`：构建 App（Debug、不签名；`CONFIGURATION=Release` 构建 Release）。
- `make test`：`make test-gitkit` / `test-graphkit` / `test-hostingkit` / `test-commitmessagekit`（`swift test`）+ `make test-app`（`xcodebuild test`），都不签名。
- 命令行接口联调：Debug 版 socket 叫 `dev.sock`，`UGIT_CONTROL_SOCKET=<路径> python3 scripts/ugitctl ping`；要先在设置 › 命令行与技能 打开「启用命令行接口」。
- `make sync-strings`：按编译产物的 `.stringsdata` 增删 `Localizable.xcstrings` 的键并按 Xcode 的排版写回；`make check-strings` 只核不写（`make release` 先跑它）。
- `make clean`：删 `build/` 与 `Packages/GitKit/.build`。
- 宣传片（`docs/promo.md`）：`make promo` 重新生成演示仓库、在测试宿主里渲染真实界面帧（`uGitTests/Promo`，平时跳过）、
  用 `scripts/promo/composer`（Swift + AVFoundation）合成 30 秒 MP4，输出 `build/promo/`（深 / 浅色各一支 + 抽帧拼图），
  并拷到 `~/Movies/uGit 宣传片/`。只重合成：`make promo-video`；只要一种外观：`PROMO_APPEARANCES=dark`。
  改了界面就重跑，分镜 / 字幕 / 取景在 `scripts/promo/composer/main.swift` 的 `Painter` 里。
- 界面画廊（`docs/ui-catalog.md`，照 uTable）：`make gallery [GALLERY_FILTER=子串,…]` 生成演示工作区、把
  `uGitTests/Support/UICatalog` 的每条记录浅 / 深各渲染一张，拼成 `build/ui-gallery/latest/index.html`；改界面前先
  `cp -R build/ui-gallery/latest build/ui-gallery/before`，改完 `make gallery-diff GALLERY_BEFORE=build/ui-gallery/before`。
  新页面 / 新状态在对应 `UICatalog+*.swift` 里加一条。
- 手动冒烟：Debug 构建支持 `open -n uGit.app --args -UGitOpenRepository <路径> [-UGitInitialSection history|branches|stashes|pullRequests|issues|graph|worktrees|config]`，启动即打开该仓库（并进入对应页；只打开、不加进仓库列表）。日志：`/usr/bin/log stream --level info --predicate 'subsystem == "com.uozi.uGit"'`（`repository` 类别每次刷新一行状态摘要，`operation` 类别记录写操作开始 / 完成 / 失败，`perf` 是历史加载耗时；`geometry` 是表格坐标诊断，默认关，`defaults write com.uozi.uGit UGitGeometryDiagnostics -bool YES` 后重启才有，见 `GeometryDiagnostics`）。

## 发版

- 说「发版」走 release skill（`.claude/skills/release/SKILL.md`）：本地预览版本号 + 更新说明、过 warning / check-strings / 测试门，确认后写 `RELEASE_LOG.md`、release commit 并 push，再推送附注 tag `v<VERSION>`（tag 说明即更新说明）；签名、公证、DMG、appcast、上传 OSS、企业微信通知由 telemetry CI 的「uGit macOS release」流水线完成。
- 本地 `make release` / `distribute` 链路（产物在 `build/release/`）只在 CI 不可用时应急，不要和 CI 同时发同一个版本。
- `make cloudkit-schema`：一次性把共享 provider 的 CloudKit schema 建到 Development（Apple Development 签名、Development 环境、跑完即退出，不碰真实 store）；`CLOUDKIT_ACTION=-UGitDiagnoseCloudKit [CLOUDKIT_ENV=Production]` 只诊断。之后在 CloudKit Console 部署到 Production（计划 §9 Q12）。
- `make dry-run`：真实产出签名 DMG 并验签，公证 / appcast / 上传 / 通知只打印不执行。
- 版本只用 `make set-version VERSION=x.y.z` / `make bump-patch|minor|major` 改；`make print-build` 打印 build 号（与 Run Script 同一算法）。
- 密钥放 `.env`（照 `.env.example`，不提交）。Sparkle：`SUFeedURL` 指向 OSS `uGit/appcast.xml`，`SUPublicEDKey` 与 uTable / uTerm / uService 共用（私钥在登录钥匙串默认 account，`generate_appcast` 从那里签名，**不要另生成密钥**）；`appcast` / `publish` 先过 `scripts/require-sparkle.sh` 核对导出产物。Debug 构建与测试宿主不启动 updater，不会拿生产 feed 去「升级」开发版。

## 公开源码

- 公开仓库是 GitHub 的 `uozi-tech/uGit`（Apache-2.0），只放导出的源码，不带内部历史。**不要把本仓库的分支或标签直接推过去**（原因见 `scripts/export-source.sh` 开头）。
- 同步用 `scripts/export-source.sh <公开仓库的本地克隆>`：按 `.gitattributes` 跳过内部文件，查过密钥后在克隆里提交，推送另做。自测 `scripts/export-source.test.sh`。
- 新增内部文档时加进 `.gitattributes`；引入第三方代码或依赖时更新 `uGit/Resources/ThirdPartyNotices.md`。
- 发版仍在内部仓库：build 号按内部提交数算，公开仓库里构建出来的是 1。

## 约定

- **GitKit 保持纯逻辑**：不 import SwiftUI / AppKit，不放面向用户的文案（错误按 `GitFailureReason` 分类，中文提示在 `GitErrorPresentation`）。
- **解析 git 输出按字节切**（`Data.forEachLine`、`withUnsafeBytes` + `split`），不按 `Character`：组合符会和前面的标记 / 空格并成一个字符，而且慢几倍。
- **解析器和它的参数放在一起**（`GitStatusParser.arguments`、`GitLogParser.formatArgument`、`GitDiffParser.options`），改 flag 必须同时改解析和测试。每个 flag 为什么加写在解析器的文档注释里；凡是用户配置能改变输出的（`diff.noprefix`、`color.ui`、`log.showSignature`、`status.showUntrackedFiles` 等）都要用命令行参数显式覆盖。
- 所有命令经 `GitRunner`：固定 `LC_ALL=C`、`GIT_TERMINAL_PROMPT=0`；读命令用 `GitRunOptions.readOnly`（`GIT_OPTIONAL_LOCKS=0`）。用 `/usr/bin/git` 时，读命令直接跑垫片背后的 git（`readOnlyExecutableURL`，每个进程省约 6 ms），写命令仍走垫片（hooks 可能依赖它设的 `SDKROOT` 等），所以会触发 hooks 的命令不要用 `.readOnly`。取消 Task 会终止进程。
- 写操作：App 里统一走 `RepositoryModel.perform`（一次只跑一个、结束即刷新、失败弹提示框带 git 原始输出）；
  会打开编辑器的命令设 `GIT_EDITOR=true`；路径参数走 `--pathspec-from-file` + `--literal-pathspecs`；
  默认不传 `--no-verify` / `--no-gpg-sign`（hooks、签名按用户配置透传）；只有用户在提交框 ⚙ 选了「跳过提交钩子」，
  那一次提交才传 `--no-verify`。
- 网络操作（fetch / pull / push / clone / 删远端分支 / PR 检出 / 发布）经 `RepositoryModel.withCredentials`（克隆是
  `CloneModel`）拿 `GitNetworkOptions`，GitKit 里只有 `runNetwork` 一个入口：git 要凭据时运行 `ugit-askpass` →
  本机 socket → `CredentialBroker`（provider 链：托管账号 `AccountCredentialProvider` → 钥匙串 → 弹窗）。
  **账号优先**：这次涉及的 http(s) remote 主机（含端口）全部匹配到 uGit 账号时，命令加 `-c credential.helper=`
  跳过用户的 helper（osxkeychain 等），否则不动。不要再用 `GIT_CONFIG_COUNT` / `extraHeader` 往环境里塞 token。
- **测试用 `TemporaryRepository`**：它隔离了用户和系统配置（`GIT_CONFIG_GLOBAL=/dev/null`、`GIT_CONFIG_NOSYSTEM=1`、`HOME` 指到临时目录），提交时间固定递增。不要在测试里读写真实仓库或 `~/.gitconfig`。
- 测试用 Swift Testing（`import Testing`、`@Test`），确需 XCTest 时再用。不要删测试文件。
- **不要手改版本号 / build 号**：版本只改 `Config/Version.xcconfig`；build 号由「Set Build Number」脚本按原生版的提交数（`git rev-list --count HEAD ^de8d0ab6bd`，排除 Electron 历史）写入（拿不到时为 1）。
- UDesignKit（分区方案 v3.3）：
  - 画布 `UD.pageBg`，内容区是一张 `.udCard()`，栏之间只用 `UDPaneDivider`，**填充即边界**：分隔线和底色差只用其一，不给子栏再套卡。
  - 代码 / diff 区用 `.udWell()` + 等宽字体（`UD.mono(_:)` / `UD.monoTerminal`）。
  - 下拉、菜单、浮层用 `UDDropdown` / `UDMenu` / `UDAnchoredPanel` / `UDConfirmModal`，**不用 SwiftUI `Menu` 或 `.popover`**。
  - 新写或迁移的弹窗用 AppKit：`AppKitModal` / `AppKitConfirmModal`（UI/Common/AppKitModal.swift）铺进窗口，常规的「标题 + 几行 + 取消 / 确认」
    用 `DialogFormView` 拼，要联网提交的用 `DialogSubmission` 管转圈与失败原因；迁完在 `AppKitDialogUITests` 的清单里加一条（宽窄窗口都不越界、按钮完整）。设置页用 `SettingsPage` / `SettingsPageView`
    （UI/Settings/SettingsPage.swift）加 uAppKit 的 `UDSettings…View`。页面里整块铺进 SwiftUI 外壳用 `AppKitPane`（填满，自带 `LayoutBarrier`：里面的列表滚动时不会让整个窗口重新量尺寸）/ `AppKitBlock`（宽度填满、高度贴内容）/
    `AppKitIntrinsic`（单个控件），列表栏用 `ListColumnView`，整页滚动用 `ScrollPageView`，空态用 `PlaceholderView`（都在 UI/Common/AppKitPane.swift）。懒加载的栈里放几块 `AppKitBlock` 时各给不同的 `.id`，相同的那块会只占位置不画。
    `BlockView` 里不直接套 `NSHostingView`（量高度途中排它会崩），非用不可时用 `DeferredHostingView`。Markdown 正文一律用 `MarkdownBodyView`（内容变长时只更新最后一块）；助手面板是 uAppKit 的 `UDAgentPanelView`。文字控件的无障碍标识设在 `cell` 上。
    选一个或几个候选（标签、评审人）用 `HostingPicker` + `UDDropdownPanel`。对照表见 uAppKit 的 `docs/appkit-migration.md`。
  - 不论哪种，模态框都要走上面两个或 `UDModal` / `UDConfirmModal`：背板自带 ESC 关闭（只关最上面一层；弹层里的下拉 / 浮层、输入法组字先吃 ESC），提交中等不能关的时候由 `onDismiss` 自己忽略；不用系统 `.sheet` / `.alert`，不手拼背板 + 卡片（`SourceGuardTests` 守着）。刷新按钮用 `UDRefreshButton(isRefreshing:)`（图标自己转圈），不在旁边另放小转圈。
  - **大块区域不铺灰底**（列表、分组容器、摘要条）：用面本身的底色加 1pt `UD.border` 细边框，或只靠间距分组；灰底只给下拉、次要按钮、芯片这类小控件。
  - 不用 `.repeatForever` 动画。
  - 新窗口用同一套自绘外壳：场景 `.windowStyle(.hiddenTitleBar)`，根视图 `.customWindowChrome()`、`.ignoresSafeArea()`，第一行
    `WindowTitleBar`（标题栏里纯展示的文字 `.allowsHitTesting(false)`）。单例 `Window` 场景默认不进窗口列表：传
    `listsInWindowsMenu: true` 并给场景 `.commandsRemoved()`。
  - 日期、大小、时长用 `UFormat`。
  - 文字用 `UDTextStyle`（`.udTextStyle(.body)`），规则见 uAppKit 的 `docs/typography.md`；Markdown 正文的字号、行宽、标题间距在 `MarkdownMetrics`。
  - `UD.accent*` 是 `@MainActor` getter；**不要在 `body` 里现建动态颜色**（`UD.dyn(...)`、`Color(nsColor:)`），固定配色提成 `static let`。
  - 强调色跟随 `AccentState`：AppKit 自绘视图用 `AccentNSPalette`（按色预建的 `NSColor`）+ `AccentChangeObserver`
    （变化时失效缓存重绘）；`uGit/UI` 里**不要写 `AccentColor.<具体颜色>`**（`SourceGuardTests` 会拦）。
  - 只用 UDesignKit 里真实存在的组件 / token，拿不准先看 `../uAppKit/Sources/UDesignKit`。
- **托管（M3）**：HostingKit 不放文案（中文在 `HostingErrorPresentation`）、不碰钥匙串；网络测试用 `URLProtocol` 桩（`uGitTests/Support/HostingStub.swift`），不打真实 GitHub / Gitea。账号 token 不进日志（`HostingAccount` 别直接 `String(describing:)`）。CI / 头像只为可见行请求（CI 另预取附近一屏）；列表图标只查总结论（GitHub GraphQL `statusCheckRollup { state }`），每项检查的明细只在 CI 面板打开时查。
- 交互与性能（来自 uTable / uTerm 的经验，详见 `docs/ux-lessons.md`）：
  - 列表行：每行交互元件不超过 2 个；超过就用 `onTapGesture` 加手工 AX（`accessibilityElement(children: .combine)` + `.isButton` + label + `accessibilityAction`）；行内操作优先放右键 `.contextMenu`，不在每行常驻 `UDDropdown`。
  - 悬停：列表容器挂 `.scrollHoverGate()`，行用 `.hoverGated`，不在行里直接写 `.onHover`；行内 `.help` 只在悬停时挂。
  - 点击：不在同一条手势链上写单击加双击；双击打开用 `NSEvent.clickCount` 或 AppKit 表的 `doubleAction`。
  - 大列表（提交、Graph、diff、上千文件）：`NSTableView` 自绘行；交给 representable 的大数组装进 `final class`；`reloadData` 只在行 id 序列变了时调用；整表一个跟踪区，挂上窗口时主动装；自绘字体带兜底。
  - 会变多的列表（文件、分支、仓库、PR / Issue、储藏、工作树、清理项、选择面板）用 `NativeList`，不写 `LazyVStack` / 长 `ForEach`：
    `sections` 在 body 里给，每行的样子在 `row` 里按 `NativeRow` 值描述；选中、勾选、CI 状态等只在 `row` 里读（列表自己观察，变了只重画变了的行），
    **不要在外层 body 里读选中状态**。右键、VoiceOver 动作、键盘、拖放走它的回调；行尾悬停才出的按钮用 `accessory`（`ListAccessoryView`，只有悬停行有一份）。
    吸顶的组标题给 `pinnedFill`（列表所在面的颜色），底由列表铺；行视图的 `isFloating` 要如实返回，写死会让系统的模糊盖住整组的行。
    组标题现建一个 AppKit 视图（`ListSectionHeader` / `ListCaptionHeader` 等，UI/Common/NativeList/ListHeaders.swift），内容变了要换 `token`；AppKit 界面里用 `NativeListView`。过滤几千项的结果用 `BodyMemo` 记住。
  - 可能很长的文字（提交说明、命令输出）用 `PlainTextEditor` / `ReadOnlyTextView`（TextKit 2 只排可见部分），不用 `TextEditor` / 一个大 `Text`。
  - 一栏内容整块换（选一个文件就换）又由窗口定大小时，外面包 `LayoutBarrier`：不让外层 `HStack` 反复问里面的尺寸。
  - 界面成本用 `UICostSurveyTests` 量（`TEST_RUNNER_UI_COST_SURVEY=1`、Release），动列表前后各跑一次。
  - 盖在原生表格上的东西：`.overlay` 里不放能接事件的 `NSViewRepresentable`（`.anchoredPanel` 的锚点就是一个）；`allowsHitTesting(false)` 要挂在最外层，只包住里面的 SwiftUI 内容不算。
  - 滚动跟随：只有键盘移动选中时才 `scrollTo`，悬停只高亮；`scrollTo` 不包 `withAnimation`。滚动条全应用 overlay。
  - 加载 / 空 / 错误三态分开（「还没加载」≠「真的没有」）；错误文案写清原因和下一步，保留 git 原始输出。
  - 不丢输入：编辑中的草稿按仓库保存，关窗和退出时同步写出；有写操作在跑时 ⌘Q 先确认。危险操作能备份就先备份，文案写清能不能撤销。
  - 焦点：切页后焦点交给该页主列表，不抢正在编辑的文本框。窗口恢复用 `@SceneStorage` 存本窗口的仓库和页。
  - 偏好键收在一张 `DefaultsKey` 表里，已有键的值不改；测试只用私有 `UserDefaults(suiteName:)`，不写 `AccentState.shared`。
  - 交给 AppKit 的索引、范围、矩形先验证：越界或非法时它抛 ObjC 异常（Swift 接不住，整个 App 闪退）。行号用之前判 `0..<numberOfRows`（`rowView(atRow:)` / `view(atColumn:row:)` 即使 `makeIfNecessary: false` 也抛），换数据源后同一轮里 reload；`NSRange` 先夹进 `length`、别把 `NSNotFound` 当真实位置；`addCursorRect` 的矩形经 `CursorRects.clipped`。哪些 API 会抛见计划 §0 第三轮 2026-11-19 条。
  - 先量后改：动列表前先补探针；性能闸门用结构判据和同轮相对差，不写死毫秒；源码守卫要断言扫到的文件数大于下限。
- 本地联调 uAppKit：把本仓库挂进 `~/Workspace/uozi/uozi.xcworkspace`，用本地副本覆盖远程包。
