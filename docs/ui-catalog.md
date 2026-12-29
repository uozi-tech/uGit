# uGit 界面目录（UI Catalog 清单）

照 uTable 的「界面画廊」做法，把 uGit 每一个页面、二级区域 / 模式、三级状态 / 变体，以及值得单独出图的组合列成目录。
这份清单是 `uGitTests/Support/UICatalog/` 的蓝本：一行就是将来的一条 `UICatalogEntry`。

> 来源：通读 `uGit/UI`、`uGit/Core` 源码整理（2026-11-18，native 分支 `3f20d9cb1d`），**没有逐条在 App 里核对**。
> 触发条件写的是模型属性 / 枚举值，方便在测试里直接摆状态；文件名省略了前缀时，按目录归属找（`uGit/UI/<区>/`）。

## 现状与用法

第一版已落地，收了每节的一级 + 二级主状态（约 100 条，浅深各一张）：

```bash
make gallery                                  # 全量：约 6 分钟 → build/ui-gallery/latest/index.html
make gallery GALLERY_FILTER=更改/,Diff/        # 只出 ID 含这些子串的记录（逗号分隔）
cp -R build/ui-gallery/latest build/ui-gallery/before   # 改界面前先存一份
make gallery-diff GALLERY_BEFORE=build/ui-gallery/before  # 改完对比，只列变了的图
```

| 文件 | 作用 |
|---|---|
| `uGitTests/Support/UICatalog/UICatalog.swift` | 记录类型、离屏窗口、点控件（`UICatalogInteract`，走 `UIProbe` 的 AX 遍历）、渲染与 `manifest.json` |
| `uGitTests/Support/UICatalog/UICatalogStage.swift` | 舞台：每条记录每个主题新搭一份会话（`UIFixture` + Gitea 桩 + 内存 AI + `WindowModel`），场景仓库 `Scenario` |
| `UICatalog+Shell.swift` / `+Changes` / `+Pages` / `+Hosting` | 各区记录；`shell(...)` 是整窗记录的构造助手 |
| `uGitTests/UI/UICatalogSnapshotTests.swift` | 出图入口（设 `UI_GALLERY_OUT` 才跑，`make test` 里跳过） |
| `scripts/ui-gallery/make-workspace.sh` | 演示工作区：宣传片同款 lumen + 陪衬仓库 + 场景仓库（clean / merge / rebase / detached / empty） |
| `scripts/ui-gallery/ui-gallery.py`、`pixdiff.swift` | 拼页 / 对比（照搬 uTable） |

加一条：在对应 `UICatalog+*.swift` 的数组里加一条 `shell("层级/ID", …, scenario:, section:, setup:, after:)`；
`setup` 在挂载前摆模型状态，`after` 在挂载后点控件（下拉、浮层）。需要新的仓库状态就在 `make-workspace.sh` 加一个场景，
并在 `UICatalogStage.Scenario` 登记。

和 uTable 不同的两处：

- 浮层面板（`UDAnchoredPanel`）在屏幕外的窗口里会被翻到锚点上方，合成时按最近一次点击位置摆回锚点正下方。
- 只合成 `after` 点出来的新窗口；挂载时就有的子窗口（diff 的原生面板等）不算。

还没收的：凭据弹窗（`CredentialBroker` 的队列是私有的）、菜单栏（离屏截不到）、要特殊文件内容的 diff（图片 / 二进制 /
LFS / 子模块 / 过大）、`@State` 驱动的状态（选分支预览结果、PR 提交中等），以及下面清单里的三级状态和组合。

## uTable 的做法（要照搬的部分）

| 环节 | uTable 里的位置 | 做什么 |
|---|---|---|
| 目录记录 | `uTableTests/Support/UICatalog/UICatalog.swift` 的 `UICatalogEntry` | `id`（`/` 分隔的层级路径，画廊左侧树按它建、评论也拿它当引用）、`kind`（window / sheet / popover / panel / component / alert）、`source` + `symbol`（行号由脚本现查，免得失效）、`size`、`note`、`build` 闭包 |
| 分区文件 | `UICatalog+Shell.swift` / `+Sheets` / `+Overlays` / `+Agent` … | 每个区一个数组，`UICatalog.all` 汇总；加界面 = 在对应数组里加一条 |
| 舞台 | `UICatalogStage` | 每条记录、每个主题都重搭一份干净环境（内存 SwiftData、夹具库副本、新 shell 模型），状态不串 |
| 渲染 | `UICatalogSnapshotTests` | 设 `UI_GALLERY_OUT` 才跑（默认跳过），浅 / 深各一张 PNG + `manifest.json`；`UI_GALLERY_FILTER` 按 ID 子串筛；断言 ID 不重复 |
| 拼页 / 对比 | `scripts/ui-gallery.py build|diff` | 左侧层级树 + 缩略图网格 + 浅深并排；`diff` 只列变了 / 新增 / 删掉的图 |
| 入口 | `make gallery [GALLERY_FILTER=…]`、`make gallery-diff GALLERY_BEFORE=…` | `build-for-testing` 后 `-only-testing:…/UICatalogSnapshotTests` |

uGit 这边可以直接复用的：`uGitTests/Support/UIFixture.swift`（隔离的库 / defaults / git）、`uGitTests/Promo/PromoRenderTests.swift`
（已经能把真 `MainWindowView` 挂进离屏窗口按步骤出 2x PNG）、`HostingStub`（托管 API 桩）、`scripts/promo/make-demo-repo.sh`
（演示仓库）、`GraphFixtures` / `CommitFactory`。建议分区文件：`UICatalog+Shell`、`+Changes`、`+Diff`、`+History`、`+Graph`、
`+Branches`、`+Stash`、`+PullRequests`、`+Clone`、`+NewRepository`、`+Worktree`、`+Config`、`+Assistant`、`+Modals`、`+Settings`。

## 层级约定

- **一级**：页面或区域（`更改`、`Diff`、`标题栏`、`设置` …）。
- **二级**：子区域、模式或弹窗（`更改/提交框`、`Diff/并排`、`分支/弹窗/新建` …）。
- **三级**：状态 / 变体（加载中、空、失败、忙、有冲突 …）。
- **组合**：跨页面 / 跨区域叠加才出现的样子，单列在每节末尾和文末「全局组合」，ID 用 `+` 连接（`更改/冲突+已暂存`）。
- 每条默认浅 / 深各一张；强调色只在「全局组合」里挑代表性的几条再加。
- 类型沿用 uTable：`window`（整窗）、`panel`（页内大块 / 浮层面板）、`sheet`（窗口内模态）、`popover`（锚定浮层）、`menu`（下拉 / 右键）、`alert`（确认 / 失败提示）、`component`（页内局部状态）。

---

## 1. 主窗口外壳

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 主窗口/欢迎页 | window | `Shell/MainWindowView.swift:MainWindowView` | `window.repository == nil` | 最小 900×520 |
| 主窗口/仓库页 | window | 同上 | `window.repository != nil`，`window.section` 决定页 | 9 页保活：changes / history / branches / stashes / pullRequests / issues / graph / worktrees / config |
| 主窗口/助手栏展开 | panel | `MainWindowView:card` | `window.assistant?.isPresented == true` | 卡片右侧 380pt `AssistantPanel`；`hub == nil` 时没有入口 |
| 主窗口/窗口失焦 | component | `TitleBar:TitleBarStyle` | `controlActiveState == .inactive` | 标题文字变灰 |

### 1.1 标题栏

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 标题栏/仓库选择器/未打开 | component | `TitleBar:RepositorySelector` | `repository == nil && currentItem == nil` | 「选择仓库」+ ⌘K 键帽 |
| 标题栏/仓库选择器/已打开 | component | 同上 | `currentItem.title`（有别名显示别名） | 悬停 / 展开有底色，箭头旋转 |
| 标题栏/仓库下拉/空库 | popover | `RepositoryPickerPanel` | `library.items` 为空 | 「还没有仓库」+ 5 个动作行 |
| 标题栏/仓库下拉/分组列表 | popover | 同上 | items 非空、query 空 | 当前仓库打勾 |
| 标题栏/仓库下拉/搜索命中 | popover | 同上 | query 命中 | 不显示「最近」组 |
| 标题栏/仓库下拉/无命中 | popover | 同上 | query 非空、groups 空 | 「没有匹配的仓库」 |
| 标题栏/分支选择器/在分支上 | component | `BranchPicker:BranchSelector` | `status.branch.head == .branch` | 等宽分支名 |
| 标题栏/分支选择器/领先落后 | component | 同上 | `aheadBehind` 任一 > 0 | 「↑n ↓m」 |
| 标题栏/分支选择器/分离头指针 | component | `RepositoryModel.branchLabel` | `head == .detached` | 「分离于 abc1234」 |
| 标题栏/分支选择器/未读到状态 | component | `TitleBar` | `status == nil` | 不显示 |
| 标题栏/分支选择器/拖拽落点 | component | `TitleBranchDropZone` | `CommitDragSession.shared.isDragging` | 未瞄准虚线框 / 瞄准实线框加底色（两张） |
| 标题栏/分支下拉/无托管 | popover | `BranchPickerPanel` | `hosting?.model(for:) == nil` | 没有「分支 / PR」分段 |
| 标题栏/分支下拉/分支/读取中 | popover | 同上 | `repository.branches` 为空 | 「正在读取分支…」 |
| 标题栏/分支下拉/分支/分组 | popover | 同上 + `BranchPickerFilter` | 默认分支 / 最近 / 其他 | 当前分支打勾，远端分支云图标 |
| 标题栏/分支下拉/分支/无匹配 | popover | 同上 | query 非空、结果空 | |
| 标题栏/分支下拉/分支/忙碌 | popover | `BranchPickerRow` | `repository.isBusy` | 行半透明，「新建分支」禁用 |
| 标题栏/分支下拉/PR/列表 | popover | `BranchPickerPullRequests` | `.ready` + 已加载 + 非空 | 「PR n」，草稿标记、CI 图标 |
| 标题栏/分支下拉/PR/加载中 | popover | 同上 | `.loading` / `.resolving` / 未加载 | |
| 标题栏/分支下拉/PR/空 | popover | 同上 | 已加载、列表空 | 「没有进行中的 PR」 |
| 标题栏/分支下拉/PR/错误 | popover | 同上 | `pullRequestError` | |
| 标题栏/分支下拉/PR/无远端 | popover | 同上 | `.noRemote` | |
| 标题栏/分支下拉/PR/非托管远端 | popover | 同上 | `.unsupportedRemote` | |
| 标题栏/分支下拉/PR/未登录 | popover | 同上 | `.signInRequired(host)` | |
| 标题栏/分支下拉/PR/无权限 | popover | 同上 | `.noAccess(host)` | |
| 标题栏/分支下拉/PR/检出中 | popover | 同上 | `model.isOperationRunning` | 行半透明 |
| 标题栏/同步按钮/获取 | component | `TitleBar:SyncControl` | `syncAction == .fetch` | `SyncAction.resolve`（`RepositoryModel+Sync.swift`） |
| 标题栏/同步按钮/拉取 | component | 同上 | `.pull(behind>0, ahead=0)` | 「拉取 ↓n」 |
| 标题栏/同步按钮/分叉拉取 | component | 同上 | `.pull(behind, ahead>0)` | 「拉取 ↓n ↑m」 |
| 标题栏/同步按钮/推送 | component | 同上 | `.push(ahead>0)` | 「推送 ↑n」 |
| 标题栏/同步按钮/强制推送 | component | 同上 | `.forcePush`（`upstreamRewrittenLocally`） | 警示图标 |
| 标题栏/同步按钮/发布分支 | component | 同上 | `.publish`（无上游、有默认远端） | |
| 标题栏/同步按钮/无远端 | component | 同上 | `remotes` 空 | 「无远端」禁用 |
| 标题栏/同步按钮/分离头指针 | component | 同上 | 有远端、`currentBranchName == nil` | 「同步」禁用 |
| 标题栏/同步按钮/同步中 | component | 同上 | `isBackgroundFetching` 或 activity 为 fetch / pull / push | 图标旋转（截图取一帧） |
| 标题栏/同步按钮/忙碌 | component | 同上 | `isBusy` | 禁用 |
| 标题栏/同步下拉/完整 | menu | `SyncControl.menuItems` | 有远端且空闲 | 获取 / 拉取 / 推送或发布 / 带 tag 推送 / 强制推送（危险色） |
| 标题栏/同步下拉/占位 | menu | 同上 | 无远端或忙 | 只有一行说明 |
| 标题栏/助手按钮/开 · 关 | component | `TitleBar` | `assistant.isPresented` | 两态 |

### 1.2 导航轨

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 导航轨/无仓库 | component | `NavRail` | `repository == nil` | 8 个图标禁用 |
| 导航轨/选中<页> | component | `RailButton` | `window.section` | 实心图标 + 选中底；8 页各一张可合成一条组合图 |
| 导航轨/悬停 | component | 同上 | hover | |

### 1.3 状态栏（左侧优先级：扫描 > 写操作 > 提示 > 刷新状态）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 状态栏/扫描进度 | component | `WindowStatusBar.leading` | `window.scan != nil` | 转圈 + 「已检查 n 个目录，找到 m 个仓库」+ 取消 |
| 状态栏/写操作/有进度 | component | `ActivityItem` | `activity.progress != nil` | 进度条 + 阶段名 + 百分比 |
| 状态栏/写操作/无进度 | component | 同上 | `progress == nil` | 转圈 + 标题 |
| 状态栏/写操作/可取消 | component | 同上 | `activity.cancellable` | |
| 状态栏/提示/信息 · 成功 · 警告 | component | `WindowStatusBar` | `notice.kind` | 三张 |
| 状态栏/提示/撤销丢弃 | component | 同上 | `notice.action == .undoDiscard` | 停 10 秒 |
| 状态栏/提示/撤销历史 | component | 同上 | `.undoHistory` | reset / 改写 / 拣选后 |
| 状态栏/提示/打开设置 | component | 同上 | `.openIntegrationSettings` | 跳设置 › 集成 |
| 状态栏/刷新错误 | component | 同上 | `repository.errorMessage` | 危险色，可点开提示框 |
| 状态栏/正在刷新 | component | 同上 | `refreshIndicator.isVisible && isManualRun` | |
| 状态栏/已刷新 | component | 同上 | `statusRefreshedAt` | 「已刷新 刚刚」 |
| 状态栏/git/检测中 · 就绪 · 不可用 | component | `gitItem` | `environment.health` | 不可用：危险色「git 不可用，点此设置」 |

> 没有「git 不可用」的整窗拦截页，只在状态栏和设置 › Git 体现。

### 1.4 进行中操作条（卡片顶部，任意页面都显示）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 操作条/合并 | component | `Shell/OperationBanner.swift` | `operationState == .merge` | 「正在合并 X」，中止 / 提交合并 |
| 操作条/变基 | component | 同上 | `.rebase(info)` | 「step/total」，多「跳过此提交」；branch 为 nil 显示分离头指针 |
| 操作条/拣选 | component | 同上 | `.cherryPick` | 继续 |
| 操作条/还原 | component | 同上 | `.revert` | |
| 操作条/冲突未解 | component | `ConflictSummary.bannerText` | 剩余冲突 > 0 | 「继续」禁用 |
| 操作条/待选侧 | component | 同上 | 无标记但有待处理文件 | |
| 操作条/可继续 | component | 同上 | `allReady` | 成功色 |
| 操作条/忙碌 | component | 同上 | `isBusy` | 整条禁用 |

> `GitOperationState` 只有 merge / rebase / cherryPick / revert，没有 bisect 条。

### 1.5 引用占位

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 引用占位/载入中 | component | `Shell/RefsPlaceholder.swift` | refs 未就绪、`refsError == nil` | 分支 / 储藏页共用 |
| 引用占位/失败 | component | 同上 | `refsError` | 错误 + 重试 |

## 2. 欢迎页 / 仓库库

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 欢迎页/空 | window | `MainWindowView:WelcomeView` | `library.items` 空 | 「添加本地 Git 仓库开始使用」+ 4 个按钮 |
| 欢迎页/仓库列表/目录分组 | window | `Library/RepositoryLibraryList.swift` + `RepositoryGrouping` | `Group.Kind == .folder` | |
| 欢迎页/仓库列表/owner 分组 | window | 同上 | `.owner(host, owner)` | 非 github.com 显示 host:port |
| 欢迎页/仓库列表/最近组 | window | 同上 | 可见仓库 > 7 | 置顶「最近」5 个 |
| 欢迎页/仓库列表/重名消歧 | component | `RepositoryLibraryRow` | `needsDisambiguation` 或有别名 | 第二行显示路径 |
| 欢迎页/仓库列表/工作树嵌套 | component | 同上 | `worktreeDisplay == .nested` | 缩进 + 换图标；`.hidden` 不显示 |
| 欢迎页/仓库列表/行悬停 | component | 同上 | hover | 重命名 / Finder / 移除 |
| 欢迎页/仓库列表/右键菜单 | menu | 同上 | 右键 | 有 webLinks 时多「在 GitHub · Gitea 查看」 |
| 欢迎页/扫描中 | window | 状态栏扫描 | `window.scan != nil` | 欢迎页本身不变，看状态栏 |

## 3. 全局弹窗（`MainWindowView.modals`，同时只显示优先级最高的一个）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 弹窗/凭据/HTTPS 登录 | sheet | `Shell/RepositoryOverlays.swift:CredentialPromptModal` | `prompt.kind == .login(locked: false)` | 空字段时「继续」禁用 |
| 弹窗/凭据/用户名锁定 | sheet | 同上 | `.login(usernameLocked: true)` | |
| 弹窗/凭据/SSH 口令 | sheet | 同上 | `.secret` | |
| 弹窗/凭据/主机指纹 | sheet | 同上 | `.confirmation` | 拒绝 / 信任并继续 |
| 弹窗/凭据/其他输入 | sheet | 同上 | `.text` | |
| 弹窗/退出确认 | alert | `UDConfirmModal` | `window.quitConfirmation` | 列出进行中的操作 |
| 弹窗/git 身份/首次启动 | sheet | `Shell/GitIdentitySheet.swift` | `reason == .onboarding` | 无作用范围分段 |
| 弹窗/git 身份/提交前 | sheet | 同上 | `.beforeCommit` | 「所有仓库 / 仅此仓库」+「保存并提交」 |
| 弹窗/git 身份/新建仓库 | sheet | 同上 | `.newRepository` | 「保存并继续」 |
| 弹窗/git 身份/操作失败 | sheet | 同上 | `.operationFailed` | |
| 弹窗/git 身份/从账号填入 | sheet | 同上 | `hosting.accounts` 非空 | 最多 3 个账号按钮 |
| 弹窗/git 身份/校验提示 | sheet | 同上 | `validationMessage` | 「邮箱格式不正确」等 |
| 弹窗/git 身份/保存中 | sheet | 同上 | `isSaving` | |
| 弹窗/git 身份/写入错误 | sheet | 同上 | `errorMessage` | |
| 弹窗/失败提示/基础 | alert | `RepositoryAlertModal` | `repository.alert`，无 detail | |
| 弹窗/失败提示/带输出 | alert | 同上 | `alert.detail` | 等宽输出 + 复制 |
| 弹窗/失败提示/锁文件 | alert | 同上 | `recovery == .removeLockFile` | 「删除锁文件」 |
| 弹窗/失败提示/认证失败 | alert | 同上 | `recovery == .openAccountSettings` | 「打开账号设置」 |
| 弹窗/二次确认/<来源> | alert | `UDConfirmModal` | `repository.confirmation` | 约 20 处来源共用外壳：强推、中止操作、丢弃全部、删储藏、还原、检出提交…；截 3～4 条代表性的即可 |
| 弹窗/非仓库目录 | alert | `UDConfirmModal` | `window.nonRepositoryFolder` | 「在这里创建仓库」 |
| 弹窗/⌘K/列表 | panel | `Shell/RepositorySwitcher.swift` | `isSwitcherPresented`，query 空 | 最多 9 行，底部 n / 总数 |
| 弹窗/⌘K/命中 | panel | 同上 | query 命中 | 高亮行 + 当前仓库标记 |
| 弹窗/⌘K/无命中 | panel | 同上 | 结果空 | |
| 弹窗/⌘K/空库 | panel | 同上 | items 空 | 「还没有仓库，先添加或扫描工作区」 |
| 弹窗/重命名仓库 | sheet | `MainWindowView:AliasEditor` | `window.aliasEditing` | |
| 弹窗/移除仓库确认 | alert | `UDConfirmModal` | `window.removalCandidate` | |

分支弹窗、仓库对话框、提交审阅、克隆、新建仓库各在自己的页面节里列。

## 4. 更改页

缩写：CV = `Changes/ChangesView.swift`，CE = `Changes/CommitEditor.swift`，Ops = `Core/Repository/RepositoryModel+Operations.swift`。

### 4.1 文件列表（左栏）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 更改/列表/加载中 | component | CV:`ChangesListColumn` | `repository.status == nil` | 右栏同时是 idle 占位 |
| 更改/列表/无改动 | component | 同上 | `status != nil && sections.isEmpty` | 右栏换成无改动页（§4.4） |
| 更改/列表/过滤后为空 | component | 同上 | `filter.isActive && visibleSections.isEmpty` | 「清除过滤」 |
| 更改/列表/计数徽标 · 过滤计数 | component | 同上 | `filter.isActive` 时「visible / total」 | 两张 |
| 更改/列表/⋯ 列表菜单 | menu | CV:`listMenuItems` | 有改动 | 项随分区种类出现（全部暂存 / 取消暂存 / 丢弃全部 / 储藏改动） |
| 更改/列表/过滤条 | component | CV:`ChangesFilterBar` | 有改动或过滤中 | 漏斗有选项时实心 + 强调色 |
| 更改/列表/过滤选项菜单 | menu | CV:`optionItems` | 点漏斗 | 7 项；过滤中多「清除过滤」 |
| 更改/列表/分区标题 | component | CV:`ChangeSectionHeader` | 冲突 / 已暂存 / 未暂存 / 未跟踪 | 冲突没有批量按钮 |
| 更改/列表/行/未暂存 · 已暂存 · 未跟踪 | component | CV:`ChangeRow` | `item.section` | 已暂存重命名悬停「原 → 新」；未跟踪徽标「+」 |
| 更改/列表/行/冲突 | component | CV:`ChangeRow` + `ConflictProgressLabel` | `.conflicted` | 进度三态：n 处冲突 / 已解决待标记 / 需手动处理 |
| 更改/列表/行/勾选框三态 | component | CV:`checkboxState` | `stagingState` on / part / off | part = 同一文件同时在已暂存和未暂存 |
| 更改/列表/行/忙碌 | component | 同上 | `isBusy` | 勾选框置灰 |
| 更改/列表/行/悬停 | component | 同上 | hover | 未暂存 / 未跟踪多「丢弃」图标 + ⋯ |
| 更改/列表/行/选中 | component | 同上 | `isSelected` | |
| 更改/列表/多选 | component | 同上 | `selectedIDs.count > 1` | |
| 更改/列表/状态徽标配色 | component | `Changes/FileStatusBadge.swift` | A/?、D、R/C、U、M/T | 5 种配色，可做一条组件图 |
| 更改/列表/行菜单/未暂存 | menu | CV:`ChangeRowActions` | `.unstaged` | 暂存 / 储藏此文件 / 丢弃 / `FileRowMenu` |
| 更改/列表/行菜单/已暂存 | menu | 同上 | `.staged` | |
| 更改/列表/行菜单/未跟踪 | menu | 同上 | `.untracked` | 忽略此文件 / 忽略 .ext / 移到废纸篓 |
| 更改/列表/行菜单/冲突 | menu | CV:`ConflictActions` | `.conflicted` | ours / theirs 文案随 rebase 变 |
| 更改/列表/行菜单/冲突（变基中） | menu | 同上 | `operationState.kind == .rebase` | |
| 更改/列表/行菜单/子模块 | menu | CV:`actions` | 行路径是子模块 | 打开子模块 / 更新到记录的提交 |
| 更改/列表/行菜单/已删除文件 | menu | `Common/FileRowMenu.swift` | `worktree == .deleted` | 只剩复制路径 |
| 更改/列表/批量菜单 | menu | CV:`batchActions` | 多选 | 按选中内容组合 |
| 更改/列表/右键菜单 | menu | CV:`contextButtons` | 右键 | 与 ⋯ 同组；忙时全灰 |
| 更改/列表/提示条/子模块 | component | `Changes/WorkspaceNotices.swift` | `submodulesNeedingUpdate` | 单个按 uninitialized / conflicted / outOfSync 三种文案，多个「N 个子模块需要更新」 |
| 更改/列表/提示条/LFS 缺失 | component | 同上 | `usesLFS && !lfsInstalled` | |
| 更改/储藏条 | component | CV:`StashedChangesStrip` | `currentBranchStashes` 非空 | 1 条 / 多条（计数徽标）；忙时「恢复」灰 |
| 更改/撤销提交条 | component | CV:`UndoCommitStrip` | `undoableCommit != nil` | HEAD 未推送、非合并、非根、无进行中操作、非 amend |

### 4.2 提交框

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 更改/提交框/空草稿 | component | CE:`CommitEditor` | 草稿空 | 按钮禁用 |
| 更改/提交框/可提交 | component | CE + Ops:`canCommit` | summary 非空、有可提交内容 | |
| 更改/提交框/提交中 | component | CE | `activity.title == "正在提交…"`（amend 时「正在修改上一次提交…」） | 按钮 loading |
| 更改/提交框/按钮文案 | component | CE:`commitTitle` | amend / 合并中 / 有分支 / 分离头指针 | 4 种 |
| 更改/提交框/操作中提示 | component | CE:`hint` | merge / rebase / cherryPick·revert | 3 种 |
| 更改/提交框/标题超长 | component | CE:`CommitEditorHints` | 标题 > 72 字 | 软提示 |
| 更改/提交框/说明聚焦 | component | CE:`messageBox` | `bodyFocused` | 强调色描边 |
| 更改/提交框/共同作者/展开 | component | CE:`coAuthors` | `showsCoAuthors` | |
| 更改/提交框/共同作者/芯片 | component | 同上 | `coAuthors` 非空 | |
| 更改/提交框/共同作者/格式错 | component | CE:`coAuthorError` | 解析失败 | |
| 更改/提交框/AI 生成/可用 · 禁用 · 生成中 · 失败 | component | CE:`generateControl` | `canGenerate`、`commitAssist.state` | 4 张；失败例：未配置模型 |
| 更改/提交框/AI 替换确认 | alert | `RepositoryModel+AI.swift:requestGeneratedCommitMessage` | 草稿非空 | |
| 更改/提交框/⚙ 选项菜单 | menu | CE:`optionsDropdown` | 点 ⚙ | 修改上一次提交 / 跳过钩子 / Signed-off-by / 允许空提交 |
| 更改/提交框/⚙ 选项菜单/无 HEAD | menu | `CommitOption.available(hasHead: false)` | 新仓库 | 没有 amend 项 |
| 更改/提交框/⚙ 有选项开启 | component | CE | `CommitOptionState.anyActive` | 实心图标 |
| 更改/提交框/amend | component | Ops:`setAmend` | `draft.amend && loadedFromHead` | 预填 HEAD 说明，撤销条隐藏 |
| 更改/提交框/合并预填 | component | `ChangesModel.operationStateDidChange` | `.merge` 且草稿空 | MERGE_MSG |
| 更改/提交框/头像/托管 · 首字母 · 读取中 | component | CE:`CommitterAvatar` | 头像缓存 / 无图 / `identity == nil` | 3 张 |
| 更改/提交框/身份浮层 | popover | CE:`CommitterAvatar.panel` | `showsPanel` | |
| 更改/提交框/身份浮层/缺 name · 缺 email · 都缺 | popover | 同上 | identity 字段为空 | 3 张 |
| 更改/提交框/大文件确认 | alert | `RepositoryModel+Changes.swift:requestCommit` | 已暂存 > 100MB | 最多列 8 个 |

### 4.3 右栏（非 diff 内容）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 更改/右栏/未选文件 | component | `Diff/DiffContentView.swift` `.idle` | 有改动、未选中 | |
| 更改/右栏/多选摘要 | component | CV:`MultiSelectionSummary` | 多选 | 「已暂存 2 · 未暂存 3」+ 批量按钮 |
| 更改/右栏/冲突面板/有标记 · 已清标记 · 手动 | component | CV:`ConflictPanel` | 进度三态 | 3 张 |
| 更改/右栏/冲突面板/类型说明 | component | CV:`kindDescription` | `GitConflictKind` 7 种 | 可合成一条，按需挑 bothModified / deletedByThem 两张 |
| 更改/右栏/冲突面板/变基文案 | component | CV:`oursTitle` | rebase 中 | |
| 更改/右栏/冲突标记确认 | alert | Ops:`markResolved` | 还剩标记 | 单文件 / 多文件 |
| 更改/右栏/工具条动作/已暂存 · 未暂存 | component | CV:`fileActions` | 分区 | |
| 更改/右栏/工具条紧凑 | component | `DiffToolbarButton` | 宽度 < 760（无动作 < 560） | 按钮只剩图标 |
| 更改/右栏/按行操作栏/已选行 · 忽略空白阻断 | component | CV:`lineActionBar` | 选中 N 行 / `lineStagingBlock`（未选时不显示） | 2 张 |
| 更改/右栏/按行丢弃确认 | alert | Ops:`applyLines` | `.discard` | |
| 更改/右栏/按行失败 | alert | 同上 | binaryFile / undecodableText | |
| 更改/右栏/文件丢弃确认 | alert | Ops:`confirmDiscard` | 单文件 / 多文件 / 含未跟踪 | |

### 4.4 无改动页

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 更改/无改动/<summary> | panel | `Changes/NoChangesView.swift`、`NoChangesSuggestions.swift:NoChangesContext.summary` | 无提交 / 分离（有无 SHA）/ 无上游 / fetch / push / pull 只落后 / pull 分叉 / forcePush / publish | 9 种句式，一句一张 |
| 更改/无改动/远端建议/<种类> | component | `NoChangesSuggestions:remoteSuggestion` | publishRepository / publishBranch / pull / push / viewPullRequest / createPullRequest / 不显示 | 主建议用强调色 |
| 更改/无改动/储藏建议 | component | 同上 | `stash.count` 1 / 多 | |
| 更改/无改动/编辑器建议/未配置 | component | 同上 | `editorName == nil` | 多「打开设置 › 集成」 |
| 更改/无改动/网页建议 | component | 同上 | `webPlatform != nil` | |
| 更改/无改动/最近提交/隐藏 · 加载中 · 已加载 | component | `NoChangesLayout.swift:NoChangesRecentCommits` | | 条数随高度 0～5 |
| 更改/无改动/紧凑 | panel | `NoChangesContent` | 宽度 < 500 | |
| 更改/无改动/忙碌 | panel | 同上 | `isBusy` | 推送 / 拉取 / 发布灰 |

### 4.5 更改页组合

| ID | 说明 |
|---|---|
| 更改/冲突+已暂存 | 合并停在冲突：列表菜单没有「储藏」，提交框「提交合并」，未就绪时禁用 |
| 更改/部分暂存 | 同一文件在已暂存、未暂存各一行，勾选框都半选 |
| 更改/四分区齐全+跨分区多选 | 批量菜单、多选摘要按钮全出 |
| 更改/过滤+多选 | 「N / M」、实心漏斗、被滤掉的行移出选中 |
| 更改/amend+⚙ 高亮 | 撤销条隐藏，可直接 AI 生成 |
| 更改/提示条两条 | 子模块需更新 + LFS 缺失 |
| 更改/储藏条+撤销条 | 当前分支有储藏、HEAD 未推送 |
| 更改/忙碌全灰 | 勾选框、恢复、撤销、工具条动作、按行操作、冲突面板、无改动页按钮一起灰 |
| 更改/新仓库无提交 | ⚙ 无 amend、summary「仓库还没有提交」、无最近提交、无远端建议 |
| 更改/分离头指针+无改动 | summary 带短 SHA、按钮「提交」、无远端建议 |
| 更改/变基中 | 提交框提示、冲突面板 ours/theirs、无改动页远端建议同时变 |
| 更改/窄窗口 | Diff 工具条紧凑 + 无改动页紧凑 |

## 5. Diff 区（更改 / 历史 / 储藏 / 图谱共用）

缩写：DCV = `Diff/DiffContentView.swift`，DDoc = `Diff/DiffDocumentView.swift`，DCont = `Diff/DiffContainerView.swift`。

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| Diff/加载中 | component | DCV `.loading` | `slot.state == .loading` | 查找钮禁用 |
| Diff/后台重载 | component | DCV overlay | 已有内容又在加载 / 展开 | 右上角小转圈 |
| Diff/失败 | component | DCV `.failed` | | 无工具条 |
| Diff/工具条标题 | component | `DiffToolbarHeader` | 路径 / 状态 / +增 −删 | 无路径「未选择文件」 |
| Diff/统一 | panel | DDoc + DCont:`DiffGutterView` | `viewMode == .unified` | 新旧行号两列 |
| Diff/并排 | panel | DDoc:`drawSplit` + `Core/Diff/DiffSplitLayout.swift` | `.split` | 行数不等有空位 |
| Diff/行内逐词高亮 | component | `Core/Diff/DiffInlineChanges.swift` | 删除与新增配对 | 超长行 / 大 hunk 不标 |
| Diff/语法高亮/开 · 关或未知语言 | component | `Core/Diff/DiffSyntax.swift` | `syntaxHighlighting` + `DiffSyntaxLanguage.forPath` | 每种语言不必单出，挑 swift / json / md |
| Diff/制表符宽度/2 · 4 · 8 | component | `DiffSlot.setTabWidth` | | |
| Diff/超长行 | component | DDoc | 行 > 4000 UTF-16 | 只画前段 |
| Diff/折叠行/已知行数 | component | DDoc:`gapItems` | `gap.count != nil` | 上 / 下 / 全部展开 |
| Diff/折叠行/末尾未知 | component | 同上 | `gap.count == nil` | 新侧 > 1MB 没预读 |
| Diff/折叠行/已展开 | component | DDoc | `.expanded` 行 | |
| Diff/不可展开 | component | `Core/Diff/DiffLoader.swift` | 未跟踪 / 新增 / 删除 | |
| Diff/行选中 | component | DDoc + DCont | `selection` 非空 | |
| Diff/键盘当前行 | component | DDoc:`drawCursor` | 第一响应者 + `cursor` | 2pt 强调色竖条 |
| Diff/右键菜单/可写 · 忽略空白 · 只读 | menu | DCont:`Coordinator.menu` | actions / `lineStagingBlock` / 历史·储藏 | 3 张 |
| Diff/查找条/有匹配 · 截断 · 无当前项 · 无匹配 | panel | `Diff/DiffFindBar.swift` + DCont:`updateFindStatus` | ⌘F | 「3 / 17」「17+」「– / N」「无匹配」 |
| Diff/空白下拉 | menu | DCV:`whitespaceMenu` | 有 request 且文本 | 不忽略 / -w / -b；忽略时按钮强调色 |
| Diff/统一并排切换 | component | `DiffToolbarPicker` | 文本 diff | |
| Diff/SVG/文本 · 图片 | component | DCV:`controls` | `.svg` | `slot.prefersImage` |
| Diff/二进制 | component | DCV `.binary` | 非图片二进制 | |
| Diff/空 | component | DCV `.empty` | `whitespace == .none` | 新增空文件 |
| Diff/忽略空白后无改动 | component | DCV `.empty` | `whitespace != .none` | 保留空白下拉 |
| Diff/仅模式变化 | component | DCV `.modeChanged` | | 100644 → 100755 |
| Diff/仅重命名 | component | DCV `.renamed` | | |
| Diff/文件过大 | component | DCV `.tooLarge` | > 5MB 或 20 万行 | 「仍然显示」（加载中 loading） |
| Diff/LFS 指针/两侧 · 单侧 | component | `Core/Diff/DiffSpecialContent.swift:DiffLFSClassifier` | | |
| Diff/子模块/改指向 · 新增 · 删除 · dirty · 只读 | component | `Diff/DiffSubmoduleView.swift` | `GitSubmoduleChange` | 5 张 |
| Diff/图片/修改/并排 · 滑动 · 叠加 · 差异 | panel | `Diff/DiffImageView.swift:DiffImageCanvasView` | `imageMode` | 4 张；底部尺寸 / 字节差 |
| Diff/图片/新增 · 删除 · 无法解码 | panel | 同上 | `old == nil` / `new == nil` / `decoded == false` | 强制并排，无模式切换 |

### 5.1 Diff 组合

| ID | 说明 |
|---|---|
| Diff/并排+查找条+逐词+语法 | 查找高亮叠在语法色和逐词底色上 |
| Diff/并排+行选中+按行操作栏 | 左列选删除行、右列选新增行 |
| Diff/忽略空白+未暂存 | 操作栏换阻断说明、右键行操作灰、按钮「忽略空白」 |
| Diff/统一+已展开+选中 | 展开行和折叠行同屏 |
| Diff/过大→仍然显示→监听重载 | 保持 force，不退回占位（行为验证，出两张） |
| Diff/LFS 图片 | 走 LFS 占位，不走图片 diff（分类器顺序） |
| Diff/窄窗口紧凑工具条 | |

## 6. 历史页

模型：`repository.history`（`HistoryModel`）。源码在 `uGit/UI/History/`。历史页没有搜索 / 过滤，也没有文件历史（搜索只在图谱）；
提交详情头部不显示 tag（tag 只是行芯片），也没有签名徽标（`CommitMetaBadges.swift` 只有署名和 CI 两个组件）。

### 6.1 提交列表

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 历史/列表/加载中 | component | `HistoryView:listColumn` | `history.hasLoaded == false` | |
| 历史/列表/错误 | component | `HistoryView:placeholder` | `errorMessage != nil && commits.isEmpty` | |
| 历史/列表/空 | component | 同上 | 已加载、无提交 | 「当前分支还没有任何提交」 |
| 历史/列表/正常 | window | `HostedCommitTable` + `CommitTableView` | 有提交 | 46pt 行：芯片 + 标题 / 署名·时间 / sha7 |
| 历史/列表/翻页中 | component | `HistoryView` 标题栏 | `isLoadingPage` | 标题旁小转圈 |
| 历史/列表/行/芯片 | component | `CommitTableView:CommitRowContent.chip` | `commit.refs`：HEAD / 当前分支 / 本地 / 远端 / tag / stash | > 28 字截断，放不下不画 |
| 历史/列表/行/头像 | component | `CommitRowDecoration.drawAvatars` | 无图首字母 / 有图 / 有共同作者（主头像 + 右下小头像） | 无 `HostingServices` 不画头像列 |
| 历史/列表/行/CI 图标 | component | `CommitCellView.draw` | `statuses.state(for:)` success / pending / failure | |
| 历史/列表/行/悬停 · 选中 | component | `CommitRowView` | | |
| 历史/列表/多选 | component | `CommitTableView` | `selectedSHAs.count >= 2` | |
| 历史/列表/拖动重排 | component | `CommitTableView.Coordinator.validateDrop` | `canReorder` | 插入缝；需在分支上、范围无合并提交 |
| 历史/CI 浮层/悬停 · 固定 | popover | `HostedCommitTable` → `CommitChecksPanel(.floating)` | 悬停 / `pinnedSHA` | 宽 340 |
| 历史/CI 浮层/有检查 · 查询中 · 查询失败 · 无 CI | popover | `Hosting/CommitStatusViews.swift:CommitChecksPanel` | `summary` / `entry == nil` / `entry.failed` / 无检查 | 4 张 |

### 6.2 提交详情

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 历史/详情/未选择 | component | `HistoryView:CommitDetailColumn` | 无选中、无比较 | |
| 历史/详情/单提交 | panel | `CommitSummaryHeader` + `CommitFileList` | `selectedCommit != nil` | |
| 历史/详情/头部/只有标题 | component | `CommitSummaryHeader` | `body.isEmpty` | |
| 历史/详情/头部/截断 · 展开 | component | 同上 | 标题 > 3 行或说明 > 4 行 / `expanded` | 历史限高 260，图谱 / 分支 200 |
| 历史/详情/头部/合并提交 | component | `metaLine` | `parents >= 2` | 两个父 sha |
| 历史/详情/头部/根提交 | component | 同上 | 无父提交 | |
| 历史/详情/头部/增删统计 | component | 同上 | `detail.stats != nil` | 读取中不显示 |
| 历史/详情/署名/仅作者 · 1 位共同作者 · 多位 | component | `CommitAuthors.swift:CommitAuthorsLabel` | `coAuthors.count` 0 / 1 / ≥2（> 5 显示 +N） | 3 张 |
| 历史/详情/署名/提交者不同 | component | 同上 | committer ≠ author | 只在悬停提示里 |
| 历史/详情/CI 徽标/通过 · 失败 · 进行中 · CI 未知 · 不显示 | component | `CommitMetaBadges.swift:CommitChecksBadge` | `statuses.isEnabled` + summary / failed | 不显示时不占位 |
| 历史/详情/文件列表/加载中 · 错误 · 正常 · 选中 | component | `CommitFileList` / `FileListRow` | `isLoadingDetail` / `detailErrorMessage` / files | R 行带原路径 |
| 历史/比较/范围 · 两点 · 三点 · 错误 | panel | `HistoryView:CompareColumn` | `compareMode` / `comparison.errorMessage` | base..head / base...head |
| 历史/diff/未选择提交 · 未选择文件 | component | `HistoryView:diffColumn` | | 其余同 §5 |

### 6.3 菜单、确认、弹窗

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 历史/右键菜单/单个提交 | menu | `HistoryActions.swift:HistoryMenus.singleEntries` | 选中 1 个 | 检出 / 还原 / 拣选到 / 新建分支 / 打 tag / 重置 ▸ / amend / 改说明 / 压缩 / 上移 / 下移 / 复制 / 图谱定位 / 网页查看 |
| 历史/右键菜单/HEAD 提交 | menu | 同上 | `status.branch.oid == sha` | 检出、重置灰，amend 可用 |
| 历史/右键菜单/合并提交 | menu | 同上 | `isMerge` | 改说明、压缩灰 |
| 历史/右键菜单/最新 · 最旧行 | menu | 同上 | 无 newer / older | 上移 / 下移、压缩灰 |
| 历史/右键菜单/忙或分离头指针 | menu | 同上 | `isBusy` / `operationState` / 分离 | 改写类全灰 |
| 历史/右键菜单/无托管 | menu | `viewOnWebEntries` | `webLinks == nil` | 没有「在…查看」 |
| 历史/右键菜单/多选 · 多选含合并 | menu | `HistoryMenus.multipleEntries` | ≥ 2 个 | 含合并时压缩、拣选灰 |
| 历史/确认/重置软 · 混合 | alert | `RepositoryModel+History.swift:requestReset` | | |
| 历史/确认/硬重置第一步（干净 · 有改动） | alert | 同上 | `hasTrackedChanges` | 「继续…」 |
| 历史/确认/硬重置第二步 | alert | `confirmHardResetAgain` | | 有改动会先存储藏 |
| 历史/确认/改写已推送历史 | alert | `guardRewrite` | `isPublished(oldest)` | 「仍然改写」 |
| 历史/确认/拣选到分支（单 · 多 · 需切换） | alert | `requestCherryPick` | | |
| 历史/确认/检出提交 · 还原提交 | alert | `RepositoryModel+M4.swift:confirmCheckoutCommit / confirmRevert` | | |
| 历史/提示框/改写失败 | alert | `GitHistoryRewriteError` | nothingToRewrite / notInCurrentHistory / containsMergeCommits / anchorNotInRange | 4 种文案 |
| 历史/状态栏/撤销 · 撤销已失效 · 图谱定位失败 | component | `offerUndo` / `undoHistoryChange` / `revealInGraph` | | 见 §1.3 |
| 历史/弹窗/改说明 | sheet | `Shell/RepositoryDialogView.swift:RewordDialog` | `dialog = .reword` | 未改 / 标题空时禁用 |
| 历史/弹窗/压缩 | sheet | `SquashDialog` | `.squash(commits, message)` | 列提交 + 预填说明 |
| 历史/弹窗/拣选到… | sheet | `CherryPickTargetDialog` | `.cherryPickTo` | 当前分支 ✓ 排首；未选禁用 |
| 历史/弹窗/基于提交新建分支 | sheet | `CreateBranchAtCommitDialog` | `.createBranch(at:)` | 名字校验三种错 |
| 历史/弹窗/打 tag | sheet | `CreateTagDialog` | `.createTag(at:)` | 有说明即附注 tag；重名报错 |

## 7. 图谱页

模型：`repository.graph`（`GraphModel`），详情 `graph.detail`。源码 `uGit/UI/Graph/`。

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 图谱/列表/加载中 · 错误 · 空 | component | `GraphView:GraphListColumn` / `GraphPlaceholder` | `hasLoaded` / `errorMessage` / `rowCount == 0` | 错误带重试 |
| 图谱/列表/正常 | window | `GraphTableView` + `GraphRowRenderer` | 有行 | 泳道、曲线、节点、芯片 |
| 图谱/行/当前分支 tip | component | `GraphRowRenderer:drawGraph` | `isCurrentBranchTip` | 强调色环 |
| 图谱/行/合并分叉曲线 | component | 同上 | `.curve` 段 | 用 `GraphFixtures` 含合并的仓库 |
| 图谱/行/延伸虚线 | component | 同上 | `continuations` | |
| 图谱/行/窄宽度无作者 | component | `GraphStyle.authorHiddenBelow = 520` | 栏宽 < 520 | |
| 图谱/行/悬停 · 选中 | component | | | |
| 图谱/加载中指示 | component | `GraphListColumn.header` | `isLoading` | |
| 图谱/页脚 | component | `footerText` | `reachedEnd` × `isSearching` | 4 种 |
| 图谱/搜索/有结果 | window | `graph.applySearch(_:)` | 有匹配 | 测试直接调 `applySearch` 绕过防抖 |
| 图谱/搜索/无结果可加载更多 · 已全部加载 | component | `GraphPlaceholder` | `reachedEnd` | 前者有「再加载 N 个」 |
| 图谱/分支筛选按钮/全部 · 已筛选 | component | `GraphMenus.swift:BranchFilterDropdown` | `branchFilter` | |
| 图谱/分支筛选/默认 · 搜索 · 无匹配 | popover | `BranchFilterPanel` | query | 本地 / 远端两组 |
| 图谱/详情/未选择 | component | `GraphInspectorColumn` | `detail.commit == nil` | |
| 图谱/详情/两栏 · 上下排 | panel | `History/CommitInspector.swift` | 宽度 vs `twoColumnMinWidth` | 上下排文件列表固定 150 |
| 图谱/详情/加载中 · 错误 | component | `CommitInspector.fileList` | | |
| 图谱/右键菜单/提交行（普通 · 带 tag · HEAD · 有托管） | menu | `GraphMenus:commitEntries` | `GraphHitTarget.commit` | 4 张 |
| 图谱/右键菜单/本地分支 · 远端分支 · tag · HEAD 芯片 | menu | `refEntries` | 命中芯片种类 | 当前分支时检出 / 合并灰 |
| 图谱/确认/检出 tag · 合并引用 · 拣选到当前 | alert | `RepositoryModel+M4.swift` | | 分离头指针合并改为警告提示 |

## 8. 分支页

模型：`repository.branchesPage`（`BranchesModel`）。源码 `uGit/UI/Branches/`、`Shell/RepositoryOverlays.swift`（分支弹窗）。

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 分支/列表/加载中 · 失败 | component | `RefsPlaceholder` | §1.5 | |
| 分支/列表/还没有分支 | component | `BranchesView:BranchListColumn` | 无分支无 tag | |
| 分支/列表/过滤无结果 | component | 同上 | 过滤后全空 | filter 是 `@State`，要经 AX 输入 |
| 分支/列表/正常 | window | `BranchRow` + `SectionHeader` | 当前 / 本地 / 远端 | 忙时「+」灰 |
| 分支/行/当前 · 远端 · 选中 · 悬停 | component | `BranchRow` | | |
| 分支/行/跟踪徽标 | component | `TrackingBadge` | `.aheadBehind` / `.gone` | ↑a ↓b /「上游已删除」 |
| 分支/行/提交拖入 | component | `BranchRow.onDrop` | `dropTargeted` | 强调色描边 |
| 分支/tag 区 | component | `TagRow` | tags 非空 | 附注 tag 实心图标；有默认远端时「推送全部」 |
| 分支/右键菜单/本地非当前 · 当前 · 远端 · 分离头指针 | menu | `BranchActions.actions` | | 4 张 |
| 分支/右键菜单/多选 | menu | `BranchActions.batchActions` | 右键落在多选里的行 | 只选了已检出的分支时没有删除 |
| 分支/右键菜单/tag（有远端 · 无远端 · 忙） | menu | `TagActions.actions` | | |
| 分支/详情/未选择 | component | `BranchDetailColumn` | `selectedRef == nil` | |
| 分支/详情/多选 | component | `BranchDetailColumn.selectionSummary` | `selectedRefs.count > 1` | ⌘ / ⇧ 点击分支行；复制名字、删除 |
| 分支/详情/分支信息 | panel | `BranchDetailColumn.header` | 选中分支 | 主按钮 + 更多 + 最新提交 + 上游 |
| 分支/详情/已同步 · 无上游 · 当前分支无主按钮 | component | 同上 | | |
| 分支/详情/更多下拉 | popover | `UDDropdown` + `UDMenu` | | 危险项红色 |
| 分支/详情/最近提交加载中 · 右键 | component / menu | `RecentCommitRow` | `isLoadingCommits` | |
| 分支/详情/提交详情 | panel | `backBar` + `CommitInspector` | `commitDetail.commit != nil` | 返回栏 |
| 分支/弹窗/新建（基于 HEAD · 基于分支 · 名字有误） | sheet | `CreateBranchDialog` | `branchDialog = .create` | |
| 分支/弹窗/重命名（无上游 · 有上游） | sheet | `RenameBranchDialog` | `.rename` | 有上游提示远端不改名 |
| 分支/弹窗/删除本地（无上游 · 可同删远端） | sheet | `DeleteBranchDialog` | `.delete` | -D 勾选 |
| 分支/弹窗/删除当前（可切走 · 无可切） | sheet | 同上 | `isHead` + fallback | 后者删除禁用 |
| 分支/弹窗/删除远端 | alert | 同上 | `isRemote` | |
| 分支/弹窗/删除多个 | sheet | `DeleteBranchesDialog` | `.deleteMany` | 列出全部名字；已检出的不删并说明；有本地分支才有 -D 勾选 |
| 分支/弹窗/带改动切换（本地 · 远端目标） | sheet | `SwitchWithChangesDialog` | `.switchWithChanges` | 带走 / 留下 |
| 分支/弹窗/选分支/合并 · 压缩合并 · 变基 | sheet | `Branches/ChooseBranchDialog.swift` | `.chooseBranch(op, preselected:)` | 标题随操作变 |
| 分支/弹窗/选分支/列表空（无其他 · 无匹配） | sheet | 同上 | | |
| 分支/弹窗/选分支/预览/<结果> | sheet | `BranchOperation.swift:BranchOperationSummary.describe` | 未选 / 加载中 / 失败 / 已是最新 / 合并快进 / 无冲突 / 冲突 1 个 / 冲突多个 / 无共同历史 / 未知 / 变基快进 / 变基 | 12 张；预览是 `@State`，靠假 `client.branchPreview` 驱动 |
| 分支/弹窗/删除 tag（有远端 · 无远端） | sheet | `RepositoryDialogView:DeleteTagDialog` | `dialog = .deleteTag` | |
| 分支/确认/检出 tag · 仅删远端 tag | alert | `RepositoryModel+Tags.swift` | | |

## 9. 储藏页

模型：`repository.stashPage`（`StashModel`）。源码 `uGit/UI/Stash/`。

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 储藏/列表/加载中 · 失败 | component | `RefsPlaceholder` | | |
| 储藏/列表/空 | component | `StashView:StashListColumn` | 无储藏 | |
| 储藏/列表/正常 | window | `StashRow` | | selector · branch · 时间 |
| 储藏/顶部条/有改动 · 有冲突 | component | `WorkingTreeStashBanner` | `stashableFileCount > 0` / `hasUnresolvedConflicts` | 干净时不显示 |
| 储藏/详情/未选择 · 加载中 · 错误 · 正常 | panel | `StashDetailColumn` | | 正常：删除 / 应用 / 恢复 + 文件 + diff（只读右键） |
| 储藏/确认/删除储藏 | alert | `RepositoryModel+Operations.swift:confirmDropStash` | | |
| 储藏/弹窗/全选 · 部分 · 全不选 | sheet | `Stash/StashComposerDialog.swift` | `dialog = .stash(draft)`，`coverage` | 部分时「保留已暂存」禁用 |
| 储藏/弹窗/有未跟踪 · 排除未跟踪后为空 | sheet | 同上 | `untrackedCount` / `includeUntracked` | |
| 储藏/弹窗/有已暂存 | sheet | 同上 | `isStaged` 行 | 行尾「已暂存」 |
| 储藏/弹窗/超过 8 个文件 | sheet | 同上 | | 框内滚动 |

### 6～9 组合

| ID | 说明 |
|---|---|
| 历史/详情最满 | 合并提交 + 多位共同作者 + CI 失败 + 头部截断 |
| 历史/行最满 | HEAD 本地分支 + 远端 + tag + stash 芯片 + 共同作者小头像 + CI pending |
| 历史/多选菜单 对比 含合并 | 两张对比 |
| 历史/分离头指针+变基中菜单 | 改写类全灰 |
| 历史/重排已推送 → 确认 → 撤销提示 | 流程三张 |
| 历史/改写遇冲突 | 操作条接手（变基中途） |
| 图谱/搜索+分支筛选 | 页脚「N 个匹配」 |
| 图谱/上下排+助手栏 | 窄详情 |
| 分支/远端+托管+跟踪徽标 | 多出「在 GitHub 查看」 |
| 分支/从行发起选分支+预览冲突 | preselected 插到「其他」最前 |
| 储藏/顶部条+空列表 | 工作区有改动、没有储藏 |
| 储藏/弹窗 已暂存+未跟踪+部分选中 | |

## 10. PR 页

状态在 `RepositoryHostingModel`；源码 `uGit/UI/PullRequests/`。【网】= 要 `HostingStub` 桩网络，可直接拿 `uGitTests/PullRequestDetailModelTests.swift`
的 `PullRequestDetailHarness`（Gitea `git.example.com:3000`，已桩 repo / pulls / pulls/6 / comments / reviews）当模板。
`HostingStub` 只回 Content-Type，限流只能用 429 或「403 + rate limit」造，界面只会出「请稍后再试」那版文案。

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| PR/解析/加载中 | component | `PullRequestsView:PullRequestsContent` | `.loading` / `.resolving` | `.resolving` 需同主机多账号【网】 |
| PR/解析/无远端 → 发布面板 | panel | `PublishRepositoryPanel.swift` | `.noRemote` | 子状态见下 |
| PR/解析/无法识别平台 | component | `HostingEmptyState` | `.unsupportedRemote` | |
| PR/解析/未登录 | component | 同上 | `.signInRequired(host)` | 「在设置中登录」 |
| PR/解析/无权访问 | component | 同上 | `.noAccess(host)` | 【网】repo 回 404 |
| PR/列表/加载中 · 刷新中 | component | `PullRequestListColumn` | 未加载 / `isLoadingListedPullRequests` | 【网】 |
| PR/列表/空/进行中 · 已合并 · 已关闭 | component | 同上 | `pullRequestFilter` | 切 filter 触发加载【网】 |
| PR/列表/错误 · 限流 | component | 同上 | `pullRequestError` | 429 |
| PR/列表/有数据 | window | `PullRequestRow` | 列表非空 | 草稿 / 已合并 / 已关闭标签，CI 四种图标 |
| PR/列表/下一页加载中 · 失败 | component | `PullRequestLoadMore` | `listedPullRequestsHaveMore` / `endedPullRequests(_:).list.moreError` | |
| PR/提示条/进行中 · 成功 · 失败 | component | `HostingOperationBanner` | `operation`（`reportOperation` 可直接设） | |
| PR/详情/未选中 | component | `PullRequestDetailView:PullRequestDetailColumn` | | |
| PR/详情/头部/进行中 · 草稿 · 已合并 · 已关闭 · fork | component | `PullRequestHeader` + `PullRequestStateTag` | `pr.state`、`isDraft`、`head.repo ≠ base` | |
| PR/详情/操作/可编辑 · 不可编辑 · 检出中 | component | `actions` | `detail.canEdit(pr)` / `isOperationRunning` | |
| PR/详情/CI/查询中 · 无检查 · 查询失败 · 通过 · 失败 · 进行中 · 混合 | component | `CommitChecksPanel(.inline)` | | 7 张 |
| PR/详情/合并区/可以合并 | component | `PullRequestMergeSection` | `mergeBlocker == nil` | |
| PR/详情/合并区/拦截/<原因> | component | 同上 | `PullRequestMergeGate.Blocker`：noPermission / draft / conflicts / protection / behind / computing / checksFailed / checksPending | 8 张 |
| PR/详情/合并区/已合并 · 已关闭 | component | 同上 | | 已关闭只有「重新打开」 |
| PR/详情/合并区/动作中 · 动作失败 | component | 同上 | `detail.action` / `actionError` | 405 / 409 有专门文案 |
| PR/详情/合并方式/单一 · 下拉 | component / menu | `methodPicker` | `mergeMethods.count` | |
| PR/详情/正文/有 · 无 · 勾选失败 | component | `PullRequestBodySection` | `pr.body` / `taskError` | |
| PR/详情/讨论/读取中 · 空 · 失败 · 有评论 | component | `PullRequestConversation` / `PullRequestCommentRow` | `commentsLoad`；评论 / 审阅（approved · changesRequested · commented · dismissed）/ 行评论 | |
| PR/详情/回复框/空 · 可发 · 发送中 · 失败 | component | `PullRequestCommentComposer` | | |
| PR/新建/默认 · 阻断 · 助手草稿 · 提交中 · 失败 | sheet | `CreatePullRequestForm.swift` | 仅 Gitea；`blocker`（分离 / 无上游 / head == base）；`pullRequestDraft` | 提交中 / 失败是 `@State`，走真实流程 + 桩 |
| PR/新建/目标分支菜单 | menu | 同上 | | |
| PR/编辑/默认 · 标题为空 · 保存中 · 失败 | sheet | `PullRequestEditSheet.swift` | `detail.editDraft` | |
| PR/确认/合并 · 关闭 | alert | `UDConfirmModal` | `requestMerge` / `requestClose` | |
| PR/发布/无账号 · 表单 · 发布中 · 失败 | panel | `PublishRepositoryPanel` | 账号 / `isPublishing` / `errorMessage` | 归属下拉含组织【网】；「已发布」一闪即逝 |

## 11. 托管组件（克隆、历史、PR 共用）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 托管/仓库选择器/未登录（GitHub · Gitea） | component | `Hosting/HostedRepositoryPicker.swift` | scope 下无账号 | |
| 托管/仓库选择器/加载中 · 边加载边显示 · 错误 · 空 · 无匹配 | component | 同上 | `repositoryList` | 【网】 |
| 托管/仓库选择器/列表 | component | `HostedRepositoryRow` | | 我的仓库 + 组织分组；lock / fork / 已归档；多账号下拉 |

CI 浮层 / 徽标见 §6.1、§6.2。

## 12. 克隆（`window.clone`，`CloneModel`）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 克隆/URL/空 · 校验 · 可克隆 | sheet | `Clone/CloneSheet.swift:URLCloneSourceView` | `validationMessage`（缺文件夹名 / 含 `/` / 目标非空） | |
| 克隆/进行中/连接 · 有进度 | sheet | `CloneSheet:status` | `phase = .cloning(nil / progress)` | `phase` 是 `private(set)`，用 file:// 大仓库真克隆 |
| 克隆/失败 · 认证失败 | sheet | 同上 | `.failed(message, detail)` | 认证失败要 http 远端；途中凭据弹窗会盖住克隆 |
| 克隆/GitHub · Gitea/<仓库选择器状态> | sheet | `HostedCloneSourceTab.swift` | `selectedTab` | 选中后底部显示地址 |
| 克隆/地址协议 HTTPS · SSH | component | `UDSegmented` | `cloneRemoteProtocol` | 无 sshURL 退回 HTTPS |

## 13. 新建仓库（`window.newRepository`，`NewRepositoryModel`）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 新建仓库/新建/空 · 校验 | sheet | `NewRepository/NewRepositorySheet.swift` | nameProblem / branchProblem / targetProblem | |
| 新建仓库/新建/模板 · 模板菜单 | sheet / menu | `templateRow` | README、gitignore 10 种、license 7 种 | |
| 新建仓库/就地/默认 · 保留已有文件 · 已是仓库 · 已不存在 | sheet | 同上 | `NewRepositoryModel(inPlace:)`、`keepsExistingFile` | |
| 新建仓库/创建中 · 失败 | sheet | `status` | `phase` | |
| 新建仓库/完成带警告 | component | `WindowModel.showNotice(.warning)` | 未设身份没提交 | 状态栏 |

缺身份走 §3 `弹窗/git 身份/新建仓库`；非仓库文件夹走 `弹窗/非仓库目录`。

## 14. 工作树页

状态：`WorktreesModel`、`WorktreeChangesModel`；源码 `uGit/UI/Worktree/WorktreesView.swift`、`Shell/RepositoryDialogView.swift`。

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 工作树/列表/加载中 · 错误 · 仅主工作树 | component | `WorktreeListColumn` | `hasLoaded` / `errorMessage` / `count <= 1` | |
| 工作树/列表/多条带徽章 | window | `WorktreeRow` + `WorktreeBadge` | 主 / 当前窗口 / 裸 / 分离 / 锁定 / 目录不存在 | `git worktree add --detach`、`lock`、删目录造 prunable |
| 工作树/列表/可清理 | component | 头部 | `hasPrunable` | 「清理」 |
| 工作树/列表/右键菜单（主 · 普通 · prunable） | menu | `contextButtons` | | |
| 工作树/详情/未选中 · 信息（锁定原因 · 可清理 · 当前窗口） | panel | `WorktreeDetailColumn` | | |
| 工作树/详情/改动/加载中 · 干净 · 失败 · 不可用 · 有文件 | component | `WorktreeChangesSection` | `changes.phase` | 非当前窗口「只读预览」 |
| 工作树/详情/改动/两栏 · 上下排 | panel | `CommitInspector.twoColumnMinWidth` | 宽度 | |
| 工作树/新建/新分支 · 已有分支 · 分离 · 名字有误 | sheet | `AddWorktreeDialog` | `.addWorktree(WorktreeDraft(mode:))` | |
| 工作树/新建/已有分支菜单为空 | menu | `existingBranchPicker` | 本地分支都已检出 | |
| 工作树/删除/普通 · 已锁定 | sheet | `RemoveWorktreeDialog` | `isLocked` | `--force` / `--force --force` |
| 工作树/底部/显示方式 | component | `displayModeRow` | `worktreeDisplay` | |

## 14.1 清理分支与工作树窗口（`CleanupModel`）

状态：`CleanupModel`；源码 `uGit/UI/Cleanup/`（`CleanupWindowView` 外壳 / 标题栏 / 底栏，`CleanupListView` 左栏，`CleanupDetailView` 右栏，
`CleanupScanStatusView` 扫描中）。记录在 `UICatalog+Cleanup.swift`，演示仓库 lumen 现建、真扫描（`makeCleanupDemo` 的 `CleanupDemo` 变体）。

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 清理/全部 · 未选中 · 需确认的工作树 · 保留：没合并的提交 · 孤儿目录 | window | `CleanupListColumn` / `CleanupDetail` | `filter`、`focusedID` | |
| 清理/扫描中/首次 · 首次进行到一半 · 重扫部分过期 · 首次已取消 · 取消后留下部分结果 | window | `CleanupScanStatusView` | `scanProgress` / `scanPhase` / `Section.isStale` / `lastScanCancelled` | 远端 `uploadpack` 前 `sleep 30`，打开「先获取远端」后那个仓库停在 fetch；第二个仓库 orbit 排在 lumen 后面 |
| 清理/还没定基准 · 仓库没有提交 · 文件夹不在了 · 仓库报错 | window | `CleanupRepositoryNotice` | `needsBase` / `hasNoCommits` / `isDirectoryMissing` / `failure` | atlas 只有 trunk、dev；sketch 没有提交；old-prototype 加进列表后整个目录删掉；broken 加进列表后删掉对象库 |
| 清理/读取 PR 失败/组织未批准 | window | `CleanupRepositoryNotice` | `pullRequestError` + `pullRequestFix` | origin 写成 github.com 上 nginxui 的仓库，`url.<裸仓库>.insteadOf` 让 fetch 走本地；OAuth 登录的账号 + 配好的 client id，托管桩一律回组织限制 OAuth App 的 403 |
| 清理/下拉/对比基准 | popover | `CleanupBaseMenu` | 点开 | 面板按位置叠在分组头下（离屏窗口里点不开） |
| 清理/长列表 | window | `CleanupListColumn` | 60 个已合并分支 | 直接写 packed-refs |
| 清理/筛选为空 · 空范围 | window | `CleanupEmptyState` | `visibleSections` 空 / `sections` 空 | |
| 清理/下拉/扫描选项 · 扫描范围 | popover | `CleanupScanOptionsPanel` / `CleanupScopePicker` | 点开 | |
| 清理/确认 · 已清理可撤销 | alert / window | `CleanupConfirmModal` / `CleanupFooter` | `isConfirming` / `lastRun` | |
| 清理/执行中 · 执行中/正在停止 | window | `CleanupApplyProgressView` / `CleanupRowView` | `applyProgress` / `applyOutcomes` / `cancelApply` | `slowPush`：origin 上 12 个已合并的远端分支，`remote.origin.receivepack` 前 `sleep 30`，执行停在删远端分支那一批 |

画廊里窗口不在前台（测试宿主不激活），标题文字按失焦画成灰色，同主窗口的记录。

## 15. 配置页（`repository.configEditor`）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 配置/加载中 · 加载失败 | component | `Config/ConfigEditorView.swift` | `hasLoaded` / `loadError` | |
| 配置/干净 | window | `ConfigToolbar` + `ConfigForm` + `ConfigTextColumn` | `.valid`、无改动 | |
| 配置/未保存 | component | `ConfigStatusChip` | `hasUnsavedChanges` | |
| 配置/语法错误/有行号 · 无行号 | component | chip + `ConfigTextEditor` 红行 | 改 `editor.text` 后 `waitForValidation()` | 保存禁用 |
| 配置/外部修改 | component | chip | `markExternallyModified()` | 盖过其他 chip |
| 配置/表单错误 | component | `ConfigForm` | `formError` | |
| 配置/表单/无远端 · 有远端 · 继承值 | component | 同上 | `form.remotes`、`inherited` | 「全局：值 / 未设置」 |
| 配置/保存成功 | component | 状态栏提示 | | |

## 16. 内置助手（`AssistantModel`，面板是 uAppKit `UDAgentPanel`）

搭法照 `uGitTests/UI/AssistantUITests.swift`：`AIServices.inMemory` + `ScriptedAssistantProvider`（`uGitTests/Agent/AssistantModelTests.swift`），不联网。

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 助手/不可用/无仓库 | panel | `Assistant/AssistantPanel.swift:unavailable` | `repository == nil` | |
| 助手/不可用/无服务 · 无模型 · 缺 Key | panel | 同上 | `AIConfigurationError` | 「打开设置」 |
| 助手/空对话 | panel | `UDAgentEmptyState` | 无消息 | 3 条建议 |
| 助手/对话/消息 · 工具卡（pending · running · succeeded · failed · orphan） | panel | `UDAgentDefaultToolCard` / `UDAgentToolTrace` | 脚本 | |
| 助手/流式中 | panel | footer | `streamingText` | 需分段带延迟的 provider（现有脚本一次吐完） |
| 助手/忙碌 · 错误 | panel | `statusLine` | | 忙时「停止」 |
| 助手/待审批/普通 · 高危 · run_git 说明 | panel | `UDAgentApprovalCard` | `.ask` / `.alwaysManual` / 非只读 run_git | 高危无「本会话允许」 |
| 助手/只读模式 | panel | header 开关 | `isReadOnly` | |
| 助手/排队条 | panel | `UDAgentQueueStrip` | `queuedMessages` | |
| 助手/历史菜单/空 · 有 | menu | `UDAgentHistoryMenu` | | |
| 助手/模型菜单（加载中 · 失败 · 正常 · 不在列表 · 刷新中） | popover | `Assistant/AIModelMenu.swift` | `ai.catalog.entry` | |
| 助手/思考深度菜单 | popover | `UDComposerEffortMenu` | `reasoningSupport != nil` | 窄面板紧凑档 |
| 助手/审阅弹窗/默认（已暂存 · 先暂存 N 个） | sheet | `Assistant/ReviewSheet.swift` | `hub.reviews.pending` | 窗口级 |
| 助手/审阅弹窗/编辑区有说明 · 提交中 · 失败 · 标题空 | sheet | 同上 | | |

## 17. 设置窗口（`SettingsRoot`，最小 820×560，7 个页签）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 设置/通用/默认 · 关后台获取 · 关通知 · 系统拒绝通知 | window | `GeneralSettingsView` | 偏好 / `notifier.authorized` | |
| 设置/Git/可执行文件/校验中 · 就绪 · 缺开发者工具 · 路径无效 · 失败 | window | `GitSettingsView.healthRow` | `environment.health` | |
| 设置/Git/PATH/读取中 · 未读取 | component | 同上 | | |
| 设置/Git/身份/读取中 · 失败 · 已加载（有改动 · 校验错 · 已保存） | component | `GitIdentitySettingsGroup` | `GitGlobalConfigModel.state` | |
| 设置/Git/Diff | component | `DiffSettingsGroup` | `DiffPreferences` | |
| 设置/集成/已检测 · 未检测到 · 所选未安装 · 自选找不到 | window | `IntegrationsSettingsView` | `ExternalApps` | |
| 设置/账号/空 · 列表 | window | `AccountsSettingsView` / `AccountRow` | | 头像失败用首字母 |
| 设置/账号/刷新中 · 需重新登录 · 刷新失败 | component | 同上 | | |
| 设置/账号/GitHub 未配置 OAuth | component | `gitHubRow` | `isGitHubOAuthConfigured == false` | 「使用令牌…」 |
| 设置/账号/登录/GitHub 设备码/获取中 · 等待授权 · 完成中 · 过期 · 失败 | sheet | `OAuthSignInSheets.swift:GitHubDeviceSignInSheet` | `deviceFlow` | 成功一闪即关，不单出 |
| 设置/账号/登录/Gitea 浏览器/空闲 · 打开浏览器 · 等待回调 · 完成中 · 失败 | sheet | `GiteaSignInSheet` | `browserFlow` | |
| 设置/账号/登录/令牌/GitHub.com · Enterprise · Gitea · 提交中 · 错误 | sheet | `SignInForm.swift` | `kind` | |
| 设置/账号/移除确认 | alert | `AccountsSettingsView.modals` | | |
| 设置/AI/无服务 · 服务列表 · 同步回退 · 删除部分失败 | window | `AISettingsView` / `ProviderRowView` | | |
| 设置/AI/添加服务菜单 · 模型下拉 · 模型未选 · 配置错误 · 自定义提示词 | menu / popover / component | 同上 | | |
| 设置/AI/编辑服务（添加 · 编辑）· 删除确认 | sheet / alert | `ProviderEditorSheet` | | |
| 设置/命令行与技能/接口 · 后台服务 · 技能 | window | `CLISettingsView` → uAppKit `UControlSettingsSections` | 开关、`LoginItemStatus`、`SkillManagerModel` | 状态多在 uAppKit，挑代表性的 |
| 设置/关于/正式版 · 调试构建 · 未配置更新源 · 无更新器 | window | `AboutSettingsView` | `updater.availability` | 画廊里 updater 用共享的一份（同 uTable） |

## 18. 菜单（只列外观会变的）

| ID | 类型 | 源码 | 触发条件 | 备注 |
|---|---|---|---|---|
| 菜单/检查更新 | menu | `App/Updater/` `UpdaterCommands` | `isCheckMenuEnabled` | |
| 菜单/分支 | menu | `App/BranchCommands` | 空闲 / 在分支上 / 可开始操作 / 可丢弃 / 可储藏 | 「从 X 更新」随默认分支变 |
| 菜单/仓库/外部打开 | menu | `ExternalOpenMenu` | 有无仓库、`webLinks` | |
| 菜单/仓库/助手 | menu | `UGitCommands` | `assistant.isPresented` | 显示 / 隐藏 |

系统菜单栏用离屏渲染截不到，这几条要么跳过，要么改成断言菜单项状态而不是出图。

---

## 全局组合

| ID | 说明 |
|---|---|
| 组合/操作条×页面 | 变基中 + 更改、合并中 + 历史、拣选中 + 图谱（操作条与 section 无关） |
| 组合/助手栏×页面 | 助手栏开 + 更改 / 历史 / 图谱 / PR，卡片挤掉 380pt |
| 组合/弹窗×底层 | 弹窗盖在欢迎页 / 仓库页 / 操作条上；优先级：凭据 > 退出确认 > 身份 > 审阅 > 失败提示 > 二次确认 > 分支弹窗 > 仓库对话框 > 克隆 > 新建仓库 > 非仓库目录 > ⌘K > 重命名 > 移除 |
| 组合/状态栏左×右 | 左侧四选一（扫描 > 写操作 > 提示 > 刷新）× git 三态 |
| 组合/同步按钮×分支标记 | 7 种动作 × ↑↓ × 是否旋转 |
| 组合/欢迎页最满 | > 7 个仓库（有最近组）+ 工作树嵌套 + 重名 |
| 组合/窗口失焦 | 标题文字变灰 |
| 组合/最小窗口 | 900×520 下更改 / 图谱 / PR 各一张（紧凑工具条、上下排详情） |
| 组合/强调色 | 挑 更改 / 历史选中 / 导航轨，各换 2～3 种 `AccentState` 色（只在画廊里经 argument 域改，不写用户偏好） |
| 组合/忙碌 | `isBusy` 下更改 / 分支 / 历史菜单一起灰 |
| 组合/深浅色 | 每条默认都出浅 / 深两张，不单列 |

## 统计与搭建要点

表格共 443 行；把「·」并列的变体拆开约 700 条（外壳 + 欢迎页 + 弹窗 107、更改 99、Diff 57、历史 74、图谱 36、分支 50、储藏 30、
PR 69、托管 / 克隆 / 新建 30、工作树 27、配置 12、助手 33、设置 61、菜单 4、全局组合 11），再展开 `<summary>` / `<原因>` / `<结果>`
占位约 730 条，**浅深各一张约 1500 张图**。uTable 目录源码里约 85 条记录（几条按引擎 / 分类循环展开），所以 uGit 第一版建议先做每节的
一级 + 二级主状态（约 150 条），三级和组合按 `UI_GALLERY_FILTER` 分批补。

摆状态的路子（各页子代理读代码时记下的）：

- 大多数模型字段是 `private(set)`：要么用真仓库 + `reload` / `select` 走真实流程，要么直接给 `repository.dialog` / `branchDialog` /
  `confirmation` / `alert`、`window.clone` / `newRepository` / `aliasEditing` 等可写入口赋值。
- 仓库状态（冲突、变基中、分离头指针、子模块、LFS、工作树锁定 / prunable）用 `UIFixture` 的隔离 git 现造，演示仓库可以借
  `scripts/promo/make-demo-repo.sh`；图谱的合并曲线用 `GraphFixtures`。
- 托管 / CI / 头像注入 `HostingServices`，网络一律 `HostingStub`；助手用 `ScriptedAssistantProvider`。
- `@State` 驱动的（选分支预览、分支过滤、新建 PR 提交中、PR 发布中）只能走 AX 输入或假 `GitClient` 返回值。
- 图谱搜索调 `graph.applySearch(_:)`，跳过 120ms 防抖。
- 渲染外壳直接复用 `PromoRenderTests` 的离屏窗口 + 2x 出图逻辑，再加 uTable 的 `manifest.json` 和 `scripts/ui-gallery.py`（改 `REPO`
  与标题即可）。
