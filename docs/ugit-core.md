# ugit-core：给别的程序用的 uGit 内核

`ugit-core` 是 `Packages/GitKit` 外面的一层命令行，给不能直接链接 Swift 的程序用，目前是 tolo 的连接器（Go）。

## 约定

- 一次调用一条命令，标准输出是一个 JSON：`{"ok":true,"protocol":1,"result":…}`，失败时 `{"ok":false,"protocol":1,"error":{"code","message"}}`，退出码 1。
- 用 `PATH` 里的 git，不是 App 用的 `/usr/bin/git`：调用方原来跑的就是它，换一个会换掉系统级配置（credential helper 等）。
- 单次运行时，git 和本进程在同一个进程组。调用方超时要终止整个组，否则 git 会留下来把活干完。
- 频繁调用时用 `ugit-core serve` 常驻，省掉每次约 6 ms 的启动。先写一行 `{"protocol":1,"ready":true}`；之后每行一个请求 `{"id","arguments","input"?}`（`arguments` 就是下表的命令行，`input` 是标准输入的 base64），回一行 `{"id","reply"}`，可以并发、乱序。`{"cancel":id}` 停掉一个请求的 git 和 hook，停稳后才回复。标准输入关闭后做完手上的再退出，最多 60 秒。
- 只用用户自己的 git 凭据与 ssh，不读 uGit 的托管账号。

## 命令

| 命令 | 参数 | 会改仓库 |
|---|---|---|
| `version` | | 否 |
| `panel-state` | `--repo` | 否 |
| `file-diff` | `--repo --path --section [--context full]` | 否 |
| `cleanup-scan` | `--repo [--base] [--in-use …]` | 否 |
| `delete-branch` | `--repo --branch --token --base [--in-use …]` | 是。重新判定，`token` 对不上报 `stale`，要保留的报 `refused`；提交记在 `refs/tolo/removed-branches/` |
| `restore-branch` | `--repo --branch --sha` | 是。撤销上一条；上游设置不恢复 |
| `commit` | `--repo`，标准输入 `{"message","paths"?}` | 是。不跑 hook；提交已建好但暂存区没更新时报 `index_refresh_failed` |
| `push` | `--repo --remote --branch [--force-with-lease true]` | 是。跑 pre-push，设上游 |
| `change` | `--repo`，标准输入一个 `GitHostedChange` | 是。暂存、取消暂存、丢弃、储藏、获取、拉取、变基、切换分支：冲突时停在原地，不自动回退。工作树的创建、移除、改名、推送和交付：交付失败时回到交付前，每条 git 命令各限时 30 秒 |
| `checkpoint` | `--repo`，标准输入 `{"operation","ref","other"?,"limit"?,"limitsFirst"?}` | `save`、`restore` 会；`preview`、`stats` 不会。只认 `refs/tolo/checkpoints/`；太大时报 `checkpoint_too_large` |
| `read` | `--repo`，标准输入 `{"operation",…}`，见下 | 否 |
| `pull-request` | 标准输入，见下 | 看 `operation`：`perform`、`create`、`merge`、`enable-auto-merge`、`disable-auto-merge`、`mark-ready`、`rerun-checks` 会改 PR 或重跑 CI，其余只读 |

`commit` / `push` / `change` 的输出直接给用户看，语言跟随用户；其他命令固定英文。它们和 App 里的提交、推送不是一套行为（App 跑 hook、用托管账号），改动时两边分开看。

路径用字符串传。文件名不是 UTF-8 时报 `unsupported_file_name`，什么都没做，由调用方自己处理。

## 只读查询

`read` 的 `operation`：

| `operation` | 参数 | 结果 |
|---|---|---|
| `ask` | `questions`：一组 `{"kind","name"?,"other"?,"count"?,"all"?,"ignored"?}` | 按顺序的 `{"value"?,"failure"?,"exitCode"}`。一次问几个会同时查。`kind` 固定为 `GitQuestion` 里那些，不能借它跑任意 git 命令 |
| `commits` / `commit` | `limit` / `commit` | 提交列表 |
| `files` / `patch` | `commit`；加 `workingTree` 是和工作区比，加 `to` 是和两者的共同祖先比。`patch` 还有 `path`、`context`、`fullContext` | 改动的文件和行数 / 补丁（base64） |
| `content` | `path`、`commit`（不给就是暂存区）、`limit` | 文件内容（base64）；没有时为空，太大时 `tooLarge` |
| `first-text` | `commit`、`paths`、`limit` | 第一个有内容的普通文件 |
| `messages` | `commit`、`to`、`limit`、`skipEquivalent` | 两者之间的提交说明 |
| `stashes`、`branches` | | 储藏；本地分支和判断默认分支要的事实 |
| `file-list` | `limit`、`untrackedOnly`、`ignored`（通配模式） | 文件清单 |
| `merge-text` | `base`、`current`、`intended` | 三方合并的结果，有冲突时为空 |

`panel-state` 的 `index` 是暂存区的指纹，只用来发现变化。

## PR

`pull-request` 用 `Packages/HostingKit` 的 `PullRequestWorkbench`，支持 GitHub、Gitea、GitLab。内核不联网：令牌、代理、证书、缓存都在调用方。

1. 调用方写一行 JSON：`operation`（`list`、`detail`、`diff`、`timeline`、`threads`、`watch`、`perform`，以及按分支的 `delivery`、`create`、`merge`、`enable-auto-merge`、`disable-auto-merge`、`mark-ready`，以及 `check-log`、`rerun-checks`）、`host`、`base`、`repository`、`owner`、`name`、`authenticated` 和各操作的参数。
2. 内核每要一次网络就输出一行 `{"call":{"id","method","url","body"?,"cache"?,"tag"?}}`，`body` 是 base64。`cache` 为 `conditional` 时用 ETag，为 `brief` 时同一个 `url` 加 `tag` 可以短暂复用；为 `log-tail` 时是 CI 日志，要跟随跳转（换主机就去掉令牌），只回最后 256 KB，前面有省略时带 `"truncated":true`。
3. 调用方回一行 `{"id","status","body"?,"notModified"?}`，没连上就回 `{"id","error"}`。可以并发、乱序。附令牌之前必须核对地址属于这个仓库的 API。
4. 常驻时，内核的请求在 `reply` 里，回复写成 `{"id","answer":{…}}`，外层 `id` 是这次操作的，里层是这次网络请求的。
5. 最后一行是普通结果；平台拒绝或规则不允许时错误码是 `pull_request_failed`，分支没有 PR 时是 `pull_request_missing`。

## 构建

`scripts/build-kernel.sh <目录> [darwin] [linux] [windows]`，要求见脚本开头。Mac 最低 macOS 15；Linux 版不依赖系统库，Alpine 也能用。Windows 只有 x64，要在 Windows 上运行。

Windows x64 加 `windows`，在 Windows 上用 Git 自带的 `sh` 运行，要装 Swift 和 VS 的 C++ 工具。

- 每个 git 放进一个作业对象，取消时连同 hook 一起终止。Windows 没有「先请它收尾」，git 的锁文件可能留下，和直接终止 git 一样。
- 要 VC++ 运行库；没有时程序起不来，调用方应退回自己的做法。
- arm64 没有机器验证，不提供。

### 给 tolo 发布

`UGIT_WINDOWS_HOST=<SSH 主机> scripts/release-kernel.sh kernel-v<版本>` 从当前提交编译全部五个版本，打包到 `build/kernel/<tag>/release`：每个平台一个 `.gz`，加上写好版本和 SHA-256 的 `git-kernel.lock`。Windows 版在那台机器的一次性虚拟机里编译。它不上传。

然后在公开仓库用同一个 tag 建 Release，传上这些附件，再把 `git-kernel.lock` 里的内容换进 tolo 的 `tools/git-kernel.lock`。tolo 构建时按它下载并核对，所以发布后不要替换附件；要改就发新版本。tag 用 `kernel-v` 开头，和 App 的 `v*` 分开，不会触发 App 发版。
