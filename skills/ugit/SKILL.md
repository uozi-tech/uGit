---
name: ugit
description: 通过 uGit（没开时客户端会按需在后台启动它）使用用户在 uGit 里管理的 Git 仓库与已登录的 GitHub / Gitea 账号：列仓库与账号、查 PR 列表与详情、建 PR、看分支 CI 状态、用 uGit 配置的模型按暂存区写提交信息、在 uGit 窗口里定位到某个提交或文件；以及把一次提交推到 uGit 请用户在界面里审阅确认后再落地；按 uGit 的判定规则扫描哪些分支 / worktree 已合并、可以清理，并请用户在 uGit 里勾选确认后清理（自动归档、可恢复）。当需要提交改动并希望用户先过目、要用用户的托管账号查或建 PR、看 CI，或者要清理已合并的分支与 AI 留下的临时 worktree（「只留下 main」），而手头没有令牌或模型 API Key 时使用。
---

# 用 uGit 处理仓库、PR 与提交

uGit 是 macOS 上的 Git 客户端。它在本机开了一个 Unix domain socket，外部工具可以让它
**用用户在 uGit 里登录的账号和配置的模型**代为办事 —— 托管平台令牌、模型 API Key 全程
留在 uGit 与钥匙串里，你拿不到，也不需要。

普通的 `git status` / `git diff` / `git log` 直接在终端跑就行，不必经过 uGit。下面这些才
值得走 uGit：

- **提交要用户过目**：`review` 把提交推到 uGit 窗口，用户看过 diff、可以改说明，点「提交」
  才真正落地；
- **PR 与 CI**：用用户在 uGit 登录的 GitHub / Gitea 账号查 PR、建 PR、看 CI；
- **写提交信息**：`draft-message` 用用户在 uGit 配置的模型按暂存区生成标题与正文；
- **让用户看某处**：`reveal` 把 uGit 窗口切到某个提交或文件；
- **清理分支与 worktree**：`cleanup scan` 用统一的规则判断哪些已经合并（含压缩合并、拣选）、
  哪些 worktree 的未提交改动其实已经在主分支里，比自己拼 `git branch --merged` 可靠；`cleanup apply`
  在 uGit 里请用户勾选确认后再删，删前自动归档，删错了 `cleanup undo` 能恢复。

## 先定位客户端

```sh
for p in "$HOME"/.{claude,codex,cursor,codebuddy}/skills/ugit/bin/ugitctl; do
  if [ -x "$p" ]; then UGITCTL="$p"; break; fi
done
test -n "$UGITCTL" || { echo "ugitctl not found"; exit 1; }
```

客户端自己找 socket。要连 Xcode 跑起来的 Debug 版（它的 socket 叫 `dev.sock`），用环境
变量 `UGIT_CONTROL_SOCKET=<socket 路径>` 指过去；平时不用管。

## 先探活

```sh
"$UGITCTL" ping
```

`ok: true` 才能继续。响应里的 `app.writesEnabled` 说明写开关开没开（见「门禁」）。

**uGit 没在运行不是停手的理由：客户端会自己把它起起来。** 找不到 socket 时 `ugitctl` 先
静默启动一个无窗口的后台实例、等接口就绪，再发请求。前提是用户在 **uGit 设置 ▸ 命令行与
技能** 里同时打开了「启用命令行接口」和「允许 CLI 按需启动」（都默认关闭）。

常见失败几乎都是 `ugit_not_running`，**原因写在 `message` 里**，照着说：

- 「没有允许 CLI 按需启动」：让用户手动打开 uGit，或去 **设置 ▸ 命令行与技能** 打开
  「允许 CLI 按需启动」。
- 「命令行接口未启用」/「接口在 10 秒内没有就绪」：接口是关的。让用户去 **设置 ▸ 命令行与
  技能** 打开「启用命令行接口」。
- 「无法唤起」：多半没装，或 app 不在 `/Applications`。

这些开关是用户的显式授权：**不要**自己 `open -a uGit`、改 `defaults` 去绕。

`ugit_socket_stale`：socket 文件还在但没人监听（uGit 刚退出或在重启）。等几秒重试一次。

## 门禁

写操作（`pr create`、`review`）三关都要过，只读动作只要第一关：

1. **主开关**：「启用命令行接口」。不开就连不上。
2. **写开关**：同一页的「允许命令行写入」。不开 → `writes_disabled`。默认关。
3. **仓库不是只读** → 否则 `repository_readonly`。用户在 uGit 助手面板里把某个仓库标成只读
   后，命令行同样不能往里写。`repos` 的 `readOnly` 字段就是这个状态。

碰到 `writes_disabled` / `repository_readonly` 就直说需要用户去改设置，不要绕。

## 仓库怎么指定

`--repo`（`-r`）收仓库路径（仓库里任意子目录都行）、uGit 里的别名或目录名；不给就用当前
目录。**只能操作 uGit 管理着的仓库**：不在 uGit 仓库列表里的目录返回
`repository_not_found`，让用户先在 uGit 里添加。名字对上多个时返回 `repository_ambiguous`，
改用路径。

```sh
"$UGITCTL" repos --format text
```

`--path` 一律按仓库内的文件理解：相对路径相对当前目录，落在仓库外（含经符号链接、`..`
跳出去的）或指向 `.git/` 里的路径返回 `path_outside_repository`。

## 常用命令

```sh
# 登录的托管账号（不含令牌）
"$UGITCTL" accounts

# 打开着的 PR / 某个 PR 的详情
"$UGITCTL" pr list
"$UGITCTL" pr view 42

# 建 PR（要写开关）；缺省 head 为当前分支、base 为仓库默认分支。
# 远端上 head 相对 base 没有新提交时拒绝（no_changes）：先 push 再建
"$UGITCTL" pr create --title "修复登录重定向" --body-file /tmp/pr-body.md

# 当前分支（或 --ref 指定）的 CI 汇总
"$UGITCTL" ci-status

# 在 uGit 窗口里定位到某个提交 / 某个文件
"$UGITCTL" reveal --commit HEAD~2
"$UGITCTL" reveal --path Sources/App/Login.swift
```

PR 与 CI 都走仓库远端对应的、用户在 uGit 里登录的账号；远端不是 GitHub / Gitea、或没有
对应账号时返回 `remote_not_found` / `account_not_found`。

## 提交：写说明 → 推去审阅 → 用户确认

这是推荐的提交方式，尤其是用户没明确让你直接 `git commit` 的时候：

```sh
# 1. 暂存要提交的改动（也可以交给第 3 步的 --path）
git add Sources/App/Login.swift

# 2. 让 uGit 用用户配置的模型写一条提交信息（只生成，不提交）
"$UGITCTL" draft-message --format text

# 3. 推到 uGit 等用户确认；确认后 uGit 才真正提交
"$UGITCTL" review --summary "修复登录后重定向丢失查询参数" \
  --description "回调 URL 拼接时漏掉了原始 query。"
```

也可以一步：`"$UGITCTL" review --draft` 先生成说明再推去审阅。

`review` 的行为要点：

- 给了 `--path` 就先把这些路径暂存再提交；不给就只提交**已暂存**的改动。暂存区没有东西
  返回 `nothing_to_commit`。
- 命令会**一直等**到用户在 uGit 里点「提交」或「拒绝」（默认最多 900 秒，`--timeout` 可调，
  上限 3600）。这期间 uGit 窗口会弹出审阅面板，用户能看 diff、改标题与正文。告诉用户
  「已推到 uGit，等你确认」，然后等它返回，不要另开命令去催或重复推。
- 返回 `ok: true` 时 `review.commit` 是新提交的 sha；用户改过的说明以 `review.summary` /
  `review.description` 为准。
- `review_rejected`：用户拒绝了。问用户哪里要改，**不要**换个方式自己 `git commit`。
- `review_timeout`：用户没处理。可以提醒一下，别自动重推。
- `review_pending`：这个仓库已经有一条在等审阅，先等它结束。

`draft-message` 需要用户在 **设置 ▸ AI** 里配好服务和模型，否则返回 `ai_not_configured`
（让用户去配，或者你自己写说明再 `review --summary`）；模型调用失败是 `ai_failed`，
`message` 里有原因。

## 清理分支与 worktree

用户说「检查 worktree 和其他分支，没用的删掉，没合并的看看要不要合并，只留下 main」这类话时，按这个流程走。

1. **扫描**（只读）。`--fetch` 是联网扫描：先用 uGit 的账号凭据 `fetch --all --prune`，判断基于最新的 `origin/<默认分支>`，
   并参考 GitHub / Gitea 上的 PR（已合并的 PR 能认出「压缩合并后 main 又改了同一段」，还开着 PR 的分支保留）：

```sh
"$UGITCTL" cleanup scan --fetch --format text            # 当前目录所在的仓库（含它所有的 worktree）
"$UGITCTL" cleanup scan --all --fetch                     # uGit 管理的全部仓库
"$UGITCTL" cleanup scan --fetch --include-remote          # 连远端分支一起看
"$UGITCTL" cleanup scan --fetch --sizes                   # 顺带量能清的工作树 / 目录占多少空间（sizeBytes、totals.reclaimableBytes）
```

每一项（`cleanup.repositories[].items[]`）有 `kind`（`branch` / `remote_branch` / `worktree` / `directory`）、`verdict`、
`reasons`，未合并的分支还有 `uniqueCommits`（sha + 标题），worktree 有 `changes`（未提交 / 未跟踪 / 忽略的文件），
`directory`（`.claude/worktrees` 等目录里不在 `git worktree list` 里的残留目录）有 `directoryKind` 与 `entryCount`。
`repositories[].pullRequests` 是 PR 证据的状态（`skipped` / `used` / `unavailable` / `failed` + `pullRequestError`）。
`repositories[].errorCode` 是 `base_unresolved` 时 uGit 定不了主分支（候选不止一个，不替你猜）：从 `baseCandidates`
里认出主分支后用 `--base <它>` 重扫，认不出就问用户；`no_commits` 是仓库还没有提交，跳过即可；`directory_missing` 是仓库列表里的文件夹已经不在了（没扫，不算失败），
告诉用户可以在 uGit 清理窗口或仓库列表里把它移除。

| `verdict` | 意思 | 你该做的 |
|---|---|---|
| `safe` | 有合并证据，删了不丢东西 | 可以删（见下面的删法） |
| `review` | 大概率没用，但删了会丢东西 | 把证据摊给用户，**等用户点头**再删，删前先备份 |
| `keep` | 受保护、正在用，或者有没合并的提交 | 不删；有 `unique_commits` 的判断要不要合并 |

常见 `reasons`：

- 已合并：`merged_ancestor`（普通合并）、`patch_equivalent`（拣选 / 变基后合并）、`content_in_base`
  （压缩合并，或拣选时上下文变了）、`pr_merged`。
- 没合并：`unique_commits`、`orphan_history`（和主分支没有共同祖先，如 subtree split）、`upstream_gone`
  （远端分支已删，通常是 PR 合并后删的，但还有独有提交，多半是压缩合并后 main 又改了同一段）。
- worktree：`prunable`（目录已经没了）、`ignored_only`（只剩 node_modules 之类的构建产物）、
  `uncommitted_landed`（未提交的改动已经在主分支里）、`uncommitted_unlanded`（有主分支里没有的改动）。
- 保护：`protected_default`、`protected_pattern`（名字是 `main` / `master` / `dev` / `develop` 的分支，本地与远端都算，
  不管基准是哪个都永远保留；已经按默认分支保护的只记 `protected_default`）、`current_head`、`main_worktree`、`checked_out`（分支检出在某个 worktree 里，跟着
  那个 worktree 的结论走）、`locked`、`open_pr`、`in_use`（你自己所在的目录、uGit 窗口开着的仓库）。
- 孤儿目录：`orphan_directory`（不属于任何 worktree；空的可清理，有内容的需确认，清理时移到废纸篓）、
  `other_repository`（其实是别的仓库，保留）。
- `recent_activity`：最近有提交，只作参考；`evidence_unavailable`：判断不了，按保留处理。

2. **没合并的（`keep` + `unique_commits`）看要不要合并**：读 `uniqueCommits` 和对应的 diff，判断是已经被别的
   提交取代、实验性的废弃改动，还是真有价值。要合并就按正常流程做（在 main 上合并或拣选，提交走 `review`），
   做完再扫一遍；不确定就列给用户问。
3. **删：交给 `cleanup apply`**（要「允许命令行写入」）。它在 uGit 里弹「清理审阅」面板，用户勾选、点「清理」
   后才删；执行前按 `token` 重新复核（扫描后又变了的报 `stale`，不删）：

```sh
"$UGITCTL" cleanup scan --fetch > /tmp/ugit-scan.json                        # 先扫，存下结果
"$UGITCTL" cleanup apply --from /tmp/ugit-scan.json --format text            # 只挑 safe 项
"$UGITCTL" cleanup apply --from /tmp/ugit-scan.json --verdict safe --verdict review   # 连 review 一起交给用户勾
"$UGITCTL" cleanup apply 'branch:refs/heads/done@<token>' 'worktree:/path/to/wt@<token>'   # 指定项：<id>@<token>
```

   - `--from` 永远不会挑 `keep` 项；远端分支只挑 `safe` 的（要扫描时带 `--include-remote` 才有）。
   - 面板默认全选，用户可以取消勾选；没勾的报 `skipped`。用户点「取消」→ `cleanup_rejected`（退出码 1），
     超时（`--timeout`，缺省 900 秒）→ `cleanup_timeout`（退出码 6），都什么也不删。
   - 设置里打开「允许命令行直接清理『可清理』项」后，全是 `safe` 项时不弹面板直接删（`reviewed: false`）。
   - 分支检出在某个 worktree 里时，要和那个 worktree 一起交（先删 worktree 再删分支），只交分支会被 `refused`。
   - uGit 自动归档 git 找不回的东西：worktree 的未提交改动（`changes.patch`）与未跟踪文件，放在
     `~/Library/Application Support/uGit/Cleanup/<仓库>/<时间>/`（含 `README.txt` 恢复步骤，保留 30 天）；
     `orphan_history` 分支先打 bundle；孤儿目录整个移到废纸篓。ignored 的构建产物（node_modules 等）不保留。
   - 结果在 `cleanupApply.results[]`：`status` 为 `deleted` / `skipped` / `stale` / `missing` / `refused` /
     `unsupported` / `failed`，带 `sha`、`archive`、`logEntry`。
   - 远端分支：只清 `safe` 的（`review` 会被 `refused`），用 uGit 的账号凭据删，远端被别人推过就不删（`failed`）。
     删远端前先告诉用户：会影响其他协作者。
4. 删完把结果报告给用户：删了什么、原来的 sha、归档在哪。误删的分支用清理记录恢复：

```sh
"$UGITCTL" cleanup log --format text          # 清理记录（新的在前），每条有 id
"$UGITCTL" cleanup undo <id>                  # 按记录把分支恢复到删前的 sha（远端分支推回去；worktree 按归档里的 README.txt 恢复；目录从废纸篓放回）
```

**不要**对 `keep` 项动手，也不要自己跑 `git branch -D`、`git worktree remove --force`、`git push --delete`、`rm -rf`
去绕开 `cleanup apply` 的审阅。`main_worktree`、默认分支、`in_use`、`other_repository` 永远不删。

## 结果怎么读

- `--format` 有 `json`（默认）/ `text`。自己再加工用 `json`。出错时一律输出 JSON。
- 参数写错时只在 stderr 打一行文本，没有 JSON。

退出码：

| 退出码 | 含义 | 典型 `code` |
|---|---|---|
| 0 | 成功 | |
| 1 | 其他失败 | `ai_failed`、`hosting_failed`、`nothing_to_commit`、`no_changes`、`review_rejected`、`review_pending`、`cleanup_rejected`、`cleanup_pending` |
| 2 | 连不上 uGit / 本地前置检查没过 | `ugit_not_running`、`ugit_socket_stale`、`server_busy` |
| 3 | 门禁或前置配置 | `control_disabled`、`writes_disabled`、`repository_readonly`、`ai_not_configured` |
| 4 | 对象找不到或有歧义、路径越界 | `repository_not_found`、`repository_ambiguous`、`repository_required`、`path_outside_repository`、`remote_not_found`、`account_not_found`、`commit_not_found` |
| 5 | 托管平台建连 / 认证失败 | `connect_failed`、`auth_failed` |
| 6 | 超时 | `review_timeout`、`cleanup_timeout`、`handler_timeout` |

只读请求（`ping`、`repos`、`accounts`、`pr list` / `pr view`、`ci-status`、`cleanup scan` / `cleanup log`）遇到 `server_busy`
之类的临时错误客户端会自己退避重试；`review`、`pr create`、`draft-message`、`cleanup apply` / `cleanup undo` 不会自动重试。
