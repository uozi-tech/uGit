# 分支与工作树清理（透视 + 清理）

把反复手跑的这条 `/goal` 做成 uGit 的功能，界面和命令行（agent）都能用：

```
检查 worktrees 和其他分支，没用的该删除删除，没合并的看下是否还有合并的必要，只留下 main（本地和远端都是）
```

判定规则来自之前在几个仓库里手跑时的步骤和踩过的坑（§1）。判定在 GitKit（纯逻辑、可单测），
执行在 App（`RepositoryModel.perform`、凭据、归档、撤销记录），命令行写操作一律经用户确认（§5）。

## 1. 经验来源

| 手跑时的做法 | 踩过的坑 | 功能里的做法 |
|---|---|---|
| `fetch --prune` 后 `branch --merged origin/main` | 不 fetch 时 `origin/main` 是旧的 | 扫描可选先 fetch，报告写上次 fetch 时间 |
| `git cherry -v` 找等价补丁 | cherry-pick 时上下文变了，patch-id 不同 | 再用 `merge-tree` 判「内容已在主分支」 |
| 三点 diff 看分支改了什么 | 分叉点很旧，已进 main 的内容也算进去 | 证据只用独有提交，不用三点 diff |
| 逐个工作树 `status` | AI 留了大量未提交改动 | 未提交 diff 能在 base 上反向套用 = 已落地；未跟踪文件逐个比 blob |
| `_split_*` 分支 | subtree split 的孤儿历史 | 单列「无共同祖先」，删前打 bundle |
| `agent/deps/*` | 自动化还在用，有 open PR | open PR / 近期推送 → 保留 |
| 删前把 WIP 存成补丁 | 删除不可逆 | 归档自动做 |
| 判完用户又往 main 提交 | 状态在判定和执行之间变了 | 执行前按指纹复核，变了就跳过 |
| `.claude/worktrees/uTable` | 其实是别的仓库的检出 | 孤儿目录先核对 `.git` 指向 |

## 2. 判定（GitKit：`GitCleanupScanner` + `GitCleanupClassifier`）

基准 `base` 由 App 决定（`CleanupScanService.resolveBase`），按顺序：

1. 命令行 `--base`；
2. 用户在清理窗口里给这个仓库选的基准（`CleanupBaseChoices`，偏好键 `cleanup.baseByRepository`）。选的基准已经不存在时
   报「还没定基准」，不悄悄换成别的；
3. 默认分支：`<remote>/HEAD` → 托管平台上设的默认分支（只在没有 `<remote>/HEAD` 时查，经 uGit 的账号，同一仓库只查一次）
   → main → master。有同名远端分支时基准是 `<remote>/<默认分支>`，否则用本地分支；remote 优先 `origin`；
4. 只有一个候选：优先的 remote 上只有一个分支，或者没有 remote、本地只有一个分支；
5. 其余（候选不止一个）**不猜**：基准错了，「可清理」的结论就错了。报 `base_unresolved`，给出候选分支，
   窗口里让用户从下拉里选，命令行提示用 `--base`。

基准是用户给的（1、2）时，基准自己的分支名和自动认出的默认分支都按默认分支保护（`protected_default`，只多保护、不少保护）。
另外不管基准是哪个，名字是 `main` / `master` / `dev` / `develop` 的分支永远保留（`CleanupScanService.alwaysProtectedBranches`，
作为 `GitCleanupPolicy.protectedBranchPatterns` 交给判定，原因 `protected_pattern`「受保护的分支」）：本地与各 remote 上的同名分支
（按去掉 remote 前缀的短名匹配）、检出它们的工作树都是 keep。窗口、命令行的扫描与执行前复核都经 `CleanupScanService.scan`，
用的是同一份；已经按默认分支保护的分支只记 `protected_default`，不重复记两条。只认这四个名字（不是通配，也不在设置里改）。
仓库还没有任何提交（没有分支）时报 `no_commits`，不算扫描失败。仓库列表里的文件夹已经不在了（删掉的临时目录、移走的仓库）
时先判目录在不在、不启动 git（在不存在的目录里起进程只会报「无法启动 git」），报 `directory_missing`，同样不算扫描失败；
执行前的复核与撤销恢复也先判这一条。执行前的复核用扫描时实际用的那个基准（`Row.base` /
扫描结果里的 `repositories[].base`），不会出现扫描用 A、复核用默认的情况。

### 2.1 提交证据（分支 tip、分离头指针的工作树共用），由便宜到贵

1. 祖先：`for-each-ref --merged=<base>` 每仓库一次 → `merged_ancestor`
2. 无共同祖先 → `orphan_history`，不再往下比。整仓库一次查：两段历史有公共提交 ⇔ 一方走得到另一方的某个根提交，
   所以取 base 的根（`rev-list --max-parents=0`），`for-each-ref --contains=<根>…` 列出共享历史的引用；
   不是引用的提交（分离头指针的工作树）照旧 `merge-base`
3. 等价补丁：`git cherry <base> <tip>` 没有 `+` 行 → `patch_equivalent`
4. 内容已在：`merge-tree --write-tree <base> <tip>` 干净且结果树 = `<base>^{tree}` → `content_in_base`（压缩合并、上下文变了的拣选）。
   会在对象库里留下不可达对象，由 gc 回收。
5. 托管（联网扫描时 App 传入，`CleanupPullRequests`）：PR 已合并且 PR head 等于 tip → `pr_merged`；PR 合并后又有新提交不算。
   只认 head 在本仓库（不是 fork）的 PR；读全部 open PR 与最近 300 个已结束的 PR。open PR → `open_pr`（保留）。
6. 都不是：`unique_commits`（列出 cherry 的 `+` 提交）。

已知漏判：压缩合并之后 main 又改了同一段（merge-tree 冲突）。联网扫描时靠 `pr_merged` 补上（有集成测试）；离线时靠
`upstream_gone`（升到「需确认」），否则保留，由人或 agent 判断。

### 2.1.1 并行与缓存

- 同一个提交只判一次（分支 tip 与工作树 HEAD 按 sha 去重）；提交的落地判定与工作树的未提交内容放进同一个有界的池子
  （`GitCleanupScanner.defaultConcurrency`：核数 / 3，2…6 个；工作树排前面，它们是最长的几项），结果顺序与串行一致。
  整仓库的查询尽量同时起跑：不用 base 的 sha 的（worktree list、公共 git 目录、完整引用名）和解析 base 同时，
  用 sha 的（树、祖先、共同祖先）等 sha 一到一起；`<remote>/HEAD` 与列分支同时读。
- 仓库之间并行 `CleanupScanService.concurrency`（核数 / 3，2…6 个），工作树多的仓库先开始（`startOrder`：读
  `<公共 git 目录>/worktrees/` 的条目数，不跑 git），到达窗口的顺序仍按范围。再往上收益递减，还要顾及 App 文件描述符的
  软上限 256（§2.4）。取消时在跑的 git 子进程随之终止。
- `GitCleanupScanCache`：按（base sha, tip sha）记落地结论，窗口与页内标记各持一份，重扫时 tip 没动的分支不再跑
  cherry / merge-tree。判断不了的（`.unknown`）不缓存。工作树的未提交内容**不缓存**：`status` 看不出文件内容又改了没有。
- 分支只列一次（定基准、给候选、判定共用）。

### 2.2 工作树

| 状态 | 判据 | 原因码 |
|---|---|---|
| 记录失效 | `worktree list` 的 `prunable` | `prunable` |
| 干净 | status 无条目 | — |
| 只剩 ignored | 只有 `!` 条目（node_modules、.build…） | `ignored_only` |
| 未提交已落地 | `diff HEAD --binary` 在 base 的临时 index 上 `apply --cached --check -R` 通过；未跟踪文件 `hash-object` 与 `base:路径` 相同 | `uncommitted_landed` |
| 未提交未落地 | 其余（含判断不了：路径带换行、未跟踪文件过多） | `uncommitted_unlanded` |
| 判断不了 | 有文件被 iCloud 等移出本机（见下） | `evidence_unavailable`（review） |

- status 用 `--ignored=no`；忽略项另由 `ls-files --others --ignored --exclude-standard --directory --no-empty-directory`
  列（两条同时跑），它不进未跟踪目录，有 `? dir/` 时只在这些目录里补跑 `--ignored=traditional` 的 status（超过 256 个就整个
  工作树跑一次）。合起来按字节序排，与 traditional 的 `!` 行逐条一致（`GitCleanupWorktreeStatusTests` 对照十几种情形）。
  原因：traditional 为了判断忽略的目录是不是空的，会把 `build/`、`node_modules/` 整棵走一遍（uTerm 的一个工作树 7.8 万个路径），
  而结果只报目录本身。指纹的输入是 status 原文 + 忽略项列表。
- 被文件提供方移出本机的文件（iCloud「优化 Mac 存储空间」、`~/Library/CloudStorage` 下的网盘，`SF_DATALESS`）：git 读它们会
  等下载（没网或同步卡住时卡满 30 秒时限，有网时只读扫描却去下载用户的文件）。在 iCloud 云盘 / CloudStorage 里的工作树先
  `ls-files` 查已跟踪文件的标志（`lstat` 不触发下载），有就不读内容，结果同超时；未跟踪文件里有的同样不去 `hash-object`。

### 2.2.1 孤儿目录

主工作树下约定放工作树的目录（`.claude/worktrees`、`.codex/worktrees`、`.cursor/worktrees`、`.worktrees`，
`GitCleanupPolicy.orphanDirectoryContainers`）里，不在 `worktree list` 里的子目录：

| 种类 | 判据 | 结论 |
|---|---|---|
| `empty` | 没有内容（`.DS_Store` 不算） | 可清理 |
| `leftover` | 有内容、没有 `.git` | 需确认 |
| `stale_checkout` | `.git` 文件指向本仓库 `worktrees/` 下已经没了的记录 | 需确认 |
| `other_repository` | 自带 `.git` 目录，或 `.git` 文件指向别处 | 保留（`other_repository`） |

原因码 `orphan_directory`；正在用的加 `in_use` 并保留。git 管不到里面的内容，清理时整个移到废纸篓（能「放回原处」）。

### 2.3 三档结论

- **可清理（safe）**：有合并证据，删了什么都不丢（工作树的文件也已落地或可再生）。
- **需确认（review）**：大概率没用，但删了会丢东西：孤儿历史、`upstream_gone` 但有独有提交、提交已合并但工作树有未落地改动。
  删前自动归档或打 bundle。
- **保留（keep）**：默认分支与 base、主工作树、HEAD、锁定、`open_pr`、调用方或窗口正在用的工作树、受保护的分支名
  （main / master / dev / develop，检出它们的工作树也保留），以及有独有提交的分支（「要不要合并」交给人或 agent）。
  `recent_activity` 只是附加信息。

分支检出在某个工作树里时（`checked_out`），分支跟着工作树的结论走：工作树能清，分支才能清，执行时先删工作树。

每项带 `token`：base sha、tip sha、工作树 status 摘要的哈希。执行前重算，不一致的项跳过并报 `stale`。

### 2.4 成本读数（先量后改，`GitCleanupScanCostTests`）

夹具：44 个分支（普通合并 12、压缩合并 8、拣选 4、未合并 12、孤儿 1、工作树的分支 6、main）+ 8 个工作树
（干净 / 改动已落地 / 改动未落地各 2、分离头指针 1、主工作树）。同一台机器（18 核）、同一轮：

| | git 子进程 | 峰值并行 | 耗时（真 git，5 次中位数） |
|---|---|---|---|
| 改动前（逐个串行，逐个 merge-base） | 102 | 1 | 1.66 s |
| 第一轮改动后，冷扫描 | 79 | 6 | 0.38 s |
| 第一轮改动后，带缓存重扫 | 35 | 6 | — |
| 第二轮（忽略项另列）后，冷扫描 | 86（多的 7 个是列忽略项的 ls-files） | 12 | 0.22 s（单次） |
| 第二轮后，带缓存重扫 | 42 | — | — |

真实仓库上（只读手跑）：34 个没合并的远端分支，逐个 cherry 2.38 s，8 路并行 0.39 s。闸门只用结构判据：并行与串行逐项一致、
峰值 > 1、merge-base 不随分支数涨、带缓存重扫不跑 cherry / merge-tree 且子进程不到冷扫描的一半、取消后很快返回、
工作树的 status 与提交的判定交叠（第一个 status 早于最后一个 cherry）、每个检查的工作树只有一条 `--ignored=no` 的 status
（`GitCleanupWorktreeStatusTests` 另钉：没有未跟踪目录时不跑 traditional）；`GitRunnerTests` 钉跑完的 git 马上还回管道。

#### 2.4.1 真实仓库库（第二轮，2026-11-24）

探针 `CleanupLibraryScanProbe`（默认跳过，`TEST_RUNNER_UGIT_CLEANUP_PERF_REPOS=<列表文件>`）走窗口的同一条路径：93 个已管理条目
按公共 git 目录去重成 90 个扫描对象（`insure-hub-worktool-sig`、`vphone-cli-wt/fleet-2.17` 是别的条目的 linked worktree，
`uTerm/.claude/worktrees/appstore` 同理），默认选项（不 fetch、不含远端分支），Homebrew git 2.56.1，18 核，Debug 测试宿主。
「冷」= 新的落地结论缓存（操作系统的文件缓存是热的），「热」= 紧接着用同一份缓存重扫。改前 / 改后两套构建同一时段背靠背跑，
各 3 轮取中位数：

| | 冷扫描 | 热重扫 | 第一个仓库到达 | 除最慢的仓库外全部到达 | 子进程 CPU（冷 / 热） | git 子进程（冷 / 热） | 同时在跑的 git（峰值 / 平均） |
|---|---|---|---|---|---|---|---|
| 改前 | 31.63 s | 31.34 s | 0.064 s | 2.60 s | 18.5 / 17.0 s | 1140 / 1020 | 20 / 0.54 |
| 改后 | 1.25 s | 1.03 s | 0.063 s | 1.25 s | 15.1 / 12.5 s | 1177 / 1057 | 45 / 12.2 |

窗口那样到达即量占用（18 个能清的工作树 / 目录）：全部量完 32.3 s → 1.9 s。

改前的读数与原因（按占比）：

1. **29 s 在等一个工作树**：有个仓库的一个 linked worktree 在同步到 iCloud 的「文稿」里，部分文件被移出本机，
   `status` 读它们、等下载，每次都卡满 30 秒时限（结论本来就是 `evidence_unavailable`）。这 29 秒里没有任何 git 在跑，
   其余 89 个仓库 2.6 s 就扫完了。改前的扫描还会触发这些文件的下载（那个目录量出的占用在几轮改前扫描之间 1.3 → 7.2 MB）。
2. **`status --ignored=traditional` 占全部 git 时间的 34%**：大工作树（Xcode 的 build/、node_modules/）每条 0.5–0.9 s，
   并行时在内核里互相拖慢（35 个工作树的 status：串行 3.57 s、8 路 1.26 s）；换成 `--ignored=no` + `ls-files` 后
   串行 0.73 + 0.58 s、8 路约 0.2 s。
3. **大仓库排在列表末尾才开始**：uTerm / vphone-cli 在 1.7–1.9 s 才开始，整轮要等它们。
4. **其余是 90 个小仓库各自一串前后依赖的短子进程**（每段十几毫秒，等进程启动），忙的那 2.6 s 里平均只有约 6 个 git 在跑：
   仓库并行 4 → 6、少两段依赖、工作树和提交的判定同池。同轮交替跑仓库并行 4 / 6 / 8 / 12：冷扫描 1.61 / 1.31 / 1.22 / 1.13 s，
   第一个仓库 0.26 / 0.06 / 0.07 / 0.12 s，取 6。
5. **文件描述符**：进程退出事件先于管道 EOF 到达时，`GitExecution` 排的 2 秒收尾强引用着对象，每个跑完的 git 多占两个读端
   2 秒（320 个短命令后本进程的描述符 28 → 338）。仓库并行 8 以上时热扫描每轮都有几十个仓库报「Too many open files」
   （App 的软上限 256），修了之后 12 也不报；仍取 6，给 App 别的部分留余量。

结果一致性：两套构建背靠背扫的 90 个仓库，除指纹（输入变了：status 原文 + 忽略项列表）外逐项一致（判定、原因、保护、
未提交 / 未跟踪 / 忽略的路径与数量、独有提交、占用）；唯一的差别是本工作树自己（扫描期间改了文件）。

没做的：合并几条 `rev-parse`（`--symbolic-full-name` 失败时会连带公共 git 目录一起失败，改了出错时的行为，省 86 个子进程）；
`--ignored=matching`（35 个工作树里 14 个的忽略项和 traditional 不同）；按 `<remote>/HEAD` 从分支列表的 `%(symref)` 读
（悬空的符号引用 for-each-ref 会跳过、symbolic-ref 照读，口径不同）；缓存工作树的 status（看不出文件内容又改了没有）。

## 3. 执行与安全（App）

- 分支：删前核对仍指向扫描时的 sha（`deleteBranchForCleanup`，变了报 `stale`），用 `branch -D`（`-d` 只认上游 / HEAD，不认基准）；
  sha 写进持久的「清理记录」（`Application Support/uGit/Cleanup/log.jsonl`，只追加：`deleted` / `restored` 事件），能 `git branch <名> <sha>` 恢复（gc 之前都有效）；界面另给 10 秒撤销（M4）。
- 孤儿历史：先 `git bundle create`，再删。
- 工作树：git 找不回的内容（`diff HEAD --binary` 补丁 + 未跟踪的非 ignored 文件 tar）先归档到
  `Application Support/uGit/Cleanup/<仓库名>-<路径哈希>/<时间>/worktree-<目录名>/`（`changes.patch`、`untracked/`、`README.txt` 恢复步骤），
  再 `worktree remove --force`（单个 `--force`：锁住的照旧拒绝），最后 `worktree prune`。执行顺序是先工作树后分支，工作树没删掉时它检出的分支跳过。
  ignored 产物可以再生，不归档也不进废纸篓，避免几 GB 的 node_modules 占着空间。归档保留 30 天。
- 远端分支：只在用户勾选「包含远端」（命令行 `--include-remote`）时列出；只清「可清理」的（`review` 一律 `refused`，删了会影响别人）；
  经账号凭据（`CleanupNetwork`，不弹窗）跑 `push --force-with-lease=refs/heads/<分支>:<sha> <remote> :refs/heads/<分支>`：远端被别人推过就失败、不删。
  记录里存 remote 与 sha，恢复是把 sha 推回去（远端已有同名分支指向别的提交时拒绝）。最后删远端，失败不影响本地的结果。
- 孤儿目录：移到废纸篓（测试里经 `CleanupStore.trashDirectory` 指到临时目录，不碰用户的废纸篓），记录里存废纸篓里的位置。
- 跳过：窗口里正打开的工作树、命令行调用方的 cwd 所在的工作树。写操作走 `perform`，后台执行登记 `QuitGuard`。

### 3.1 进度、取消与批量（`CleanupExecutor`）

- **进度**：执行逐项报事件（`CleanupExecutor.Event`）：`verifying`（执行前重扫复核这个仓库）→ `started(ids, step)`（一项或一批：
  工作树 / 目录 / 本地分支 / 某个 remote 的远端分支）→ `pruning` → `finished(Result)`。每个勾选的项恰好报一次 `finished`，
  复核时直接给的结果（`stale` / `missing` / `refused`）在任何删除开始之前就报。命令行不显示进度，拿事件给长连接续命
  （`ControlActivity.touch`）。
- **取消**：`Cancellation` 置上、或所在的 Task 被取消（命令行客户端断开 / Ctrl-C、⌘Q 时 `cancelForQuit`）都走同一条路：在下一个
  安全点生效——每项（每批）开始前看一次；正在跑的那一项 / 那一批做完（git 操作在不随调用方取消的子任务里跑，推送、删工作树不会被
  中途杀掉，也就不会留下一半的状态），之后的不再开始、记 `cancelled`（「已取消，没有处理」）。复核本身是只读的，取消时可以打断，
  没扫完的仓库一项都不动。已经删掉的照常写清理记录，10 秒撤销与 `cleanup-undo` 不受影响。
- **退出**：`QuitGuard.Drainable`：确认退出（或没有窗口时直接退出）先让清理停在安全点，等它停下（最多 `drainTimeout` 30 秒，
  其它操作仍按 `settleTimeout` 3 秒）再答复退出。
- **批量**（`Tuning`）：本地分支一批（100 个）一条 `for-each-ref` 核对 sha + 一条 `branch -D -- a b c`（`deleteBranchesForCleanup`）；
  同一个 remote 的远端分支一批（20 个）一条 `push --porcelain`，每个分支各带自己的 `--force-with-lease=refs/heads/<分支>:<sha>`、
  不加 `--atomic`（`deleteRemoteBranchesForCleanup`）。核对条件与逐个删一样；批里没成的（检出着、远端拒了：逐项的 update 钩子、
  受保护、被别人推过；pre-receive 拒的是整条推送）**再逐个删一次**，拿到和以前一样的结果与报错，别的分支照样能删。整条推送失败
  （连不上、认证失败，没有逐项结果）时这一批记失败，不再逐个重试（逐个推也只会每个失败一次）。孤儿历史要先打 bundle，逐个删。
  远端一批 20 个：取消在批与批之间生效，一批在慢网络上也在一两秒内推完。
- **仓库并行**：`applyAll` 同时执行 `CleanupScanService.concurrency` 个仓库（同扫描），每个仓库里仍按「工作树 → 孤儿目录 →
  本地分支 → 远端分支」的顺序；结果按勾选的顺序返回。窗口与命令行共用。
- **复核用扫描时的缓存**：执行前的重扫带上扫描用的 `GitCleanupScanCache`（按 base sha + tip sha 记落地结论，对同一对提交是确定的），
  没动过的分支不再跑 cherry / merge-tree；指纹照样逐项重算，变了的照样 `stale`。命令行一次请求里两次复核共用一份。

#### 3.1.1 成本读数（`CleanupApplyProbe`，默认跳过，`TEST_RUNNER_UGIT_CLEANUP_APPLY_PERF=1`）

夹具：6 个仓库，每个 40 个已合并的本地分支、25 个已合并的远端分支（远端是本地裸仓库，推送是真的）、3 个工作树（各带 2000 个
文件的 `node_modules/`），全部可清理，共 426 项。远端延迟用 `remote.origin.receivepack` 前的 `sleep` 模拟一次握手。
18 核，Debug 测试宿主，同一轮、每种配置新建一份夹具：

| | 不加延迟 | 远端每次推送等 0.3 s | git 子进程 |
|---|---|---|---|
| 改前（逐项、逐个仓库；与 main 上的实现同轮对照 15.79 s） | 16.10 s | 77.15 s | 828 |
| 批量（仍逐个仓库） | 8.94 s | 12.38 s | — |
| 批量 + 仓库并行 + 复核缓存（现在） | 3.26 s | 3.94 s | 186 |

改前时间花在哪（不加延迟，按进度事件切）：本地分支 7.6 s（每个分支 `rev-parse` + `branch -D` 两个进程，240 个分支 480 个进程）、
远端分支 5.0 s（每个分支一次 `push`，150 次；加 0.3 s 延迟后 57 s，真实网络上每次推送还要更久）、工作树 2.7 s（18 个，每个归档时
`diff` + `ls-files` 再 `worktree remove`，删 2000 个文件）、复核 0.6 s、prune 0.1 s。批量后本地分支 0.7 s、远端分支 1.1 s
（延迟 0.3 s 时 4.9 s）。窗口的路径（`CleanupModel.apply`，含登记与合并上屏）：执行 2.22 s，加上执行完重扫动过的仓库 2.35 s，
进度上屏 7 次（近 500 个事件，按 100 ms 合并）。

现在剩下的大头是删工作树（`worktree remove --force` 逐个删文件，忽略的产物越多越慢）：另一组夹具（2 个仓库、4 个各带 2 万个文件的工作树）每个工作树约 0.95 s，整体 4.65 s → 2.79 s 只靠仓库并行。没做的：先把工作树目录挪走、后台再删
（工作树记录与目录会有一段时间对不上，退出时要善后，收益只在 node_modules 很大时明显）；同一个仓库里并行删工作树（共用
`.git/worktrees` 与 index 锁，没有量过是否安全）。另外注意：「先获取远端」扫描时靠 PR 证据（`pr_merged`）判成可清理的分支，执行前的
复核不读 PR，会判成保留而 `refused`（改动前就是这样，这次没改）。

## 4. 界面

- 「仓库 ▸ 清理分支与工作树…」：全 App 一个窗口（`CleanupModel` + `UI/Cleanup/`），从菜单打开时默认当前窗口的仓库。
  - 外壳同主窗口（`WindowTitleBar` + `customWindowChrome`，场景 `.windowStyle(.hiddenTitleBar)`）：隐藏系统标题栏、红绿灯居中、
    标题栏拖动 / 双击缩放、失焦变灰。窗口开着时进 Dock 菜单与「窗口」菜单的窗口列表（SwiftUI 的单例 `Window` 默认把自己排除在外、
    改放一条打开命令；这里取消排除并 `.commandsRemoved()`，`CleanupWindowChromeTests` 钉着）。
  - 标题栏一行：窗口标题、扫描范围下拉（全部 / 分组 / 当前仓库）；右边扫描状态文字（「正在扫描 3 / 12 个仓库」/ 单独重扫的仓库名 /
    「扫描已取消」/「扫描于 …」）、「扫描选项」下拉（「先获取远端」「包含远端分支」，改了立即重扫，触发器上写着当前选了什么）、重扫。
    两个下拉是同一种触发器（照分支下拉：悬停才出底），控件统一 26pt 高、字号三档。
  - 内容一张卡（`CleanupCardState`）：还没有任何仓库的结果时整张卡是扫描状态（`CleanupScanStatusView` `.prominent`：进度、
    正在扫的仓库、进度条、「取消扫描」）；首次扫描一个仓库都没扫到就取消了，整卡是「扫描已取消」+「重新扫描」；扫完了范围里没有仓库
    是一个空状态；否则左栏（`CleanupListView`）是三档筛选（`UDSegmented`；首次扫描中不带数量，半截的数不当结果）+ 按仓库分组的
    列表，右栏是详情，底栏在卡底。
  - 扫描中（整轮）：列表顶上一条（`.inline`）写「正在扫描 / 重新扫描 3 / 12 个仓库」、正在扫的仓库（多了只列前两个）、进度条、
    「取消」。首次扫描时扫完一个仓库就进列表；重扫时只有还没扫到的仓库（`isStale`）变淡、分组头写「上次的结果」，正在扫的分组头上
    有个小转圈。取消后这一条换成「扫描已取消」+「重新扫描」。单独重扫一个仓库（改了基准、清理之后）不出这一条，只看分组头。
  - 列表按仓库分组（`NativeList`，即 `NSTableView` + 自绘行，分组头吸顶）。原来是 `LazyVStack`：与行数无关，但每滚进来一行都要新建一棵
    SwiftUI 子树，滚一步主线程要二十多毫秒。勾选、焦点、大小在行内容闭包里读，变了只重画那一行（`CleanupListCostTests` 守着）；
    分组头与提示块量少，各是一个现建的 AppKit 视图。
    吸顶的分组头：底色由 `NativeListHeaderCell` 按 `pinnedFill` 铺满整行，并盖住系统在它下面加的分隔线。系统还会在它背后放一块模糊，
    高度按行视图的 `isFloating` 算；1.4.3–1.5.0 把它写死成 false，标题脱离吸顶后系统仍当它浮着，往回滚时整组的行都被模糊盖住。
    `NativeListUITests` 的「吸顶标题」用例守着。
    工作树在仓库目录里时显示相对路径（`.claude/worktrees/agent-a3f9`）。分组下的提示块（`CleanupRepositoryNotice`，显示哪几块由
    `Section.notices` 定）分五种语气：git 出错（错误样式，保留原始输出）、获取 / 读 PR 失败（提醒）、还没定基准（要选，右边
    「选择基准…」下拉；之前选的没了时说明）、仓库还没有提交（中性说明，只在「全部」筛选下出现）、找不到这个文件夹（中性底色，
    写出路径，右边「从仓库列表移除」：走侧栏同一个 `RepositoryLibrary.remove`、不动磁盘，分区随即消失、别的仓库不重扫；
    同样只在「全部」下出现）。窗口里不出现命令行措辞（`--base`）。
  - 对比基准：分组头的「相对 main · 自动」是下拉（`CleanupBaseDropdown`，照工作树页的基准下拉），列 `baseCandidates`，
    「自动（main）/ 恢复自动」在最上面，手选的用强调色写「手选」；选了只重扫这个仓库（`setBase`）。
  - 保留项不画勾选框（留空位保持列对齐）。底栏的已选数、需确认数、可释放读模型增量维护的 `selectionSummary`，勾一行是 O(1)。
  - 键盘：↑↓ 移动焦点行（只有键盘移动才滚动跟随）、空格勾选 / 取消。
  - 扫描过程：扫完一个仓库就进列表（顺序按范围），`scanProgress` 给总数 / 已完成 / 正在扫的仓库，`scanPhase` 分首次与重扫；
    重扫时旧结果留着、标 `isStale`；能取消（`cancelScan`）。切范围时同样选项下 60 秒内扫过的仓库直接用；清理 / 撤销之后、
    改了某个仓库的基准之后只重扫那个仓库。
  - 定不了基准的仓库（`Section.needsBase`）照常列出，不显示红字，给出候选（`baseCandidates`）让用户选；任何仓库都能改基准
    （`setBase`，记进偏好，命令行和执行前复核也用它）。
    候选的顺序（`CleanupBaseCandidates`）：像主干的一组在前（自动认出的默认分支，然后 main / master / develop / dev / trunk，
    同名的远端版本与本地版本挨着、优先的 remote 在前），其余按优先的 remote → 本地 → 别的 remote、组内最近有提交的在前；
    下拉在两组之间画分隔线。
  - 行的名字、`id`、联动的工作树在建行时算好；计数、筛选后的分区在结果或筛选变了时重算一次；勾选的汇总（`selectionSummary`）
    勾一行、量完一个占用时增量更新，`selectedRows` 改成用时现算（只有确认框、执行用）。
  - 可清理的默认勾上，需确认的要手动勾，保留的勾不上；勾分支会带上它检出所在的工作树，取消工作树也取消分支。
  - 右侧详情：名字 + 结论、一句话说清理会做什么、依据（文案 + 原因码）、信息（仓库 / 目录 / 基准 / 提交 / 上游 / 最后提交，标签列对齐）、
    不在主分支的提交、工作树里的文件（未提交 / 未跟踪 / 忽略）。没选中时只有一行轻提示。
- 底栏「清理所选…」→ `UDConfirmModal` 汇总（分支数、工作树数、需确认数、归档位置、能不能撤销），执行同命令行
  （`CleanupExecutor.applyAll`：每个仓库重扫复核再执行，经 `CleanupCenter.run` 登记，§3.1）。没勾选或正在扫描时按钮是中性的禁用态，左边说下一步。
- 执行中底栏（`CleanupApplyProgressView`，读 `applyProgress`）：第一行「正在清理 123 / 417 项 · insure-hub」（同时在清理几个仓库时
  「· A、B 等 N 个仓库」），第二行正在做的一步（「核对 X 的扫描结果」「删除工作树 …」「删除 100 个本地分支」「从 origin 删除 20 个远端分支」
  「整理 X 的工作树记录」），有没删成的项时前面用提醒色写「N 项未删除」；文字一栏定宽，右边进度条与「取消」（Esc / ⌘.）。
  点了取消按钮变「正在停止…」（转圈、不能再点），第二行写「正在停止：等正在进行的这一步做完，之后的不再开始」。
  执行事件先攒着，每 100 ms 合并一次写进 `applyProgress` / `applyOutcomes`（ux-lessons K5，`progressFlushes` 探针计数）。
- 执行中的行（`applyOutcomes`，每行自己的小视图读）：删掉的就地变淡、勾选框换成成功色的对勾、结论换「已删除」；没删成的换提醒色的
  三角与「未删除」（悬停看原因）。行不挪位置、不消失：几百行的列表里删一项挪一次，用户正看着的地方会一直跳；执行完只重扫动过的
  仓库，删掉的行那时才离开列表。取消后没开始的项不标、保持勾选，可以直接再点「清理所选…」接着清。
- 执行后底栏换成结果：结果与没删成的原因（取消写「已取消：清理了 123 / 417 项」，没开始的不算没删成），右边「查看归档」（Finder 里定位）、
  「撤销」（10 秒内恢复删掉的分支，工作树按归档恢复；取消后照样能撤销已经删掉的）、「完成」（回到选择）。删掉的工作树如果在仓库列表里，一并移出。
- 工作树页、分支页标题栏有「清理已合并的分支与工作树…」入口（范围限定本仓库）。UICatalog 的「清理/…」各状态一条。
- 「包含远端分支」（只列出、只清「可清理」的）；「先获取远端」同时读 PR 证据，读不到时在分组里提示。两项都在「扫描选项」下拉里，改了就重扫。
  读不到是因为 GitHub 组织的策略（还没批准 uGit 这个 OAuth App、要求 SAML SSO；HostingKit 认成 `.organizationRestricted`）时，
  提示是中文说明（不带 GitHub 的英文原文），右边「去 GitHub 批准」/「去 GitHub 授权」（`Section.pullRequestFix`，
  地址怎么选见 `HostingErrorPresentation.fix`）；PR 页、Issue 页列表读失败的占位也有同一个按钮。
- 占用空间（`CleanupSizes`）：扫完在后台量能清的工作树与孤儿目录（保留项不量，限流 2 个），分配大小、含忽略的文件、
  不跟符号链接。行尾显示大小，底栏「可释放约 X」（还在量时注明），确认框与执行结果里也有。分支不算（对象要等 gc）。
- 分支页 / 工作树页逐项的「已合并」标记（`CleanupHints`，`RepositoryModel.ensureCleanupHints`）：两页之一出现过后在后台
  离线扫本仓库（不 fetch、不读 PR，含远端分支，本窗口的工作树按「正在用」保留）；refs 变了（分支 tip 指纹）重扫，
  页面重新出现时结论超过 60 秒也重扫。`safe` 标成功色，「提交已合并但还要确认」（工作树有改动）标提醒色，保留项不标；
  悬停提示依据。入口按钮的提示里带「N 项可清理」。

## 5. 命令行与技能

| action | 门禁 | 说明 |
|---|---|---|
| `cleanup-scan` | `.enabled`、长连接 | `ugitctl cleanup scan [--all] [--repo] [--fetch] [--base] [--include-remote] [--sizes]`：`--all` 扫全部已管理仓库（同一仓库的多个工作树只扫一次），否则扫 `--repo` / 当前目录所在的仓库；`--fetch` 用 app 凭据先 `fetch --all --prune`、不弹窗，失败照旧扫并报 `fetchError`。返回 `cleanup.repositories[].items[]`：`id / kind / verdict / reasons / uniqueCommits（带标题）/ changes / token`；`--sizes` 时能清的工作树 / 目录带 `sizeBytes`，`totals.reclaimableBytes` 是合计 |
| `cleanup-apply` | `.mutation` + `.longLived` | `ugitctl cleanup apply [--from <扫描 JSON> --verdict safe…] [<id>@<token>…]`：`cleanupItems[]`（`repository / base / id / token`）。按仓库重扫复核（`stale` / `missing` / `refused` / `unsupported` 直接给结果），能清的项在 uGit 弹「清理审阅」面板（默认全选、可取消勾选），确认后**再重扫复核一次**再执行（几个仓库同时执行、分支批量删，§3.1），返回每项 `status / sha / archive / logEntry`。取消 → `cleanup_rejected`，超时 → `cleanup_timeout`；执行中客户端断开（Ctrl-C）时停在下一个安全点，没开始的项记 `cancelled` |
| `cleanup-log` | `.enabled` | 清理记录（`--repo` 过滤，新的在前） |

`cleanup-scan` 的每个仓库另有 `baseSource`（`explicit` / `chosen` / `remote_head` / `hosting` / `conventional` /
`only_candidate`）；失败时 `errorCode`：`base_unresolved`（附 `baseCandidates`，用 `--base` 指定）/ `no_commits`
（不算失败）/ `directory_missing`（文件夹不在了，没跑 git，不算失败）/ `cancelled` / `git`。没带 `--base` 时用窗口里给这个仓库选的基准。
| `cleanup-undo` | `.mutation` | 按记录 `git branch <名> <sha>` 恢复分支（同名已存在时拒绝）；工作树给归档位置 |

- 请求带调用方 `cwd`，它所在的工作树永远是 keep（`in_use`）。
- 设置 › 命令行与技能 有开关「允许命令行直接清理『可清理』项」，默认关。打开后 safe 项不弹面板，review 项始终要人确认。
- `cleanup-apply` 带 `requireReview`（`--require-review`）时，不看上面这个开关，一律弹面板。外部应用（tolo 的 uGit 连接器）
  用它保证每次删除都有人逐项确认。旧版 uGit 会忽略不认识的字段，所以调用方先看 `ping` 的 `app.capabilities` 里有没有
  `cleanup-require-review`，没有就不要调用。
- 技能流程：先 `cleanup-scan --fetch`；agent 判断 keep 里有独有提交的分支要不要合并（合并按正常流程、提交走 `review`）；
  然后 `cleanup-apply`。禁止对 review / keep 项自己跑 `branch -D`、`worktree remove --force`、`push --delete` 绕过。

## 6. 里程碑

1. GitKit 判定引擎 + `TemporaryRepository` 集成测试（本文 §2）（已完成）
2. `cleanup-scan` + 技能（只读）（已完成）
3. `cleanup-apply` 审阅面板、归档、清理记录、`cleanup-log` / `cleanup-undo`（已完成；界面里的 10 秒撤销随 M4）
4. 全局窗口与单仓库入口、10 秒撤销（已完成；占用空间与页内「已合并」标记随后补上）
5. 远端分支、PR 证据、孤儿目录（已完成）（`.claude/worktrees/*` 等不在 `worktree list` 里的目录）
