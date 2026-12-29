# uGit

**简体中文** | [English](README.en.md)

原生 macOS Git 客户端，用 Swift 写成，直接调用你电脑上的 `git`。

- **更改与提交**：按文件、按行暂存和丢弃，统一 / 并排 diff，用自己的模型起草提交说明
- **历史与图谱**：大仓库也流畅的提交列表和 Git Graph，改写历史、拣选、标签、储藏
- **工作树与清理**：管理 worktree，找出已合并的分支和工作树，确认后清理并可恢复
- **GitHub 与 Gitea**：登录账号，查看和处理 PR、Issue 与 CI
- **命令行 `ugitctl` 与 AI 技能**：让编码助手把提交推到 uGit，由你过目后再落地

安装包的下载地址在[更新源](https://uozi-apps.oss-cn-shenzhen.aliyuncs.com/uGit/appcast.xml)里。需要 macOS 26 或更高版本、Apple 芯片。界面语言是简体中文。

## 从源码构建

需要 Xcode 27 或更新。

```sh
git clone https://github.com/uozi-tech/uGit.git && cd uGit
make build    # Debug、不签名，产物在 build/DerivedData/Build/Products/Debug/uGit.app
make test     # 全部测试
```

不签名的构建没有 iCloud 与共享钥匙串，AI 服务的配置只存在本机。要签名，把工程里的 `DEVELOPMENT_TEAM`、bundle id，以及 `uGit/uGit.entitlements` 里的 iCloud 容器和钥匙串组换成你自己的。自己分发 Release 构建时，还要把 `uGit/Info.plist` 里的 `SUFeedURL`、`SUPublicEDKey` 换成自己的更新源，并在 `Config/OAuth.local.xcconfig` 里填自己的 GitHub OAuth App。

## 跨平台内核

`Packages/GitKit` 和 `Packages/HostingKit` 不依赖界面，外面有一层命令行 `ugit-core`，可以在 macOS、Linux 和 Windows x64 上给别的程序用。约定和构建方法见 [`docs/ugit-core.md`](docs/ugit-core.md)。

## 目录

| 路径 | 内容 |
|---|---|
| `uGit/` | App：`Core/` 是状态与逻辑，`UI/` 是界面 |
| `Packages/GitKit` | 运行 git、解析输出、暂存补丁、清理判定，以及 `ugit-core` |
| `Packages/HostingKit` | GitHub / Gitea / GitLab 接口与登录 |
| `Packages/GitGraphKit` | 图谱布局 |
| `Packages/CommitMessageKit` | 提交说明的提示词与解析 |
| `scripts/ugitctl`、`skills/` | 命令行客户端与 AI 技能 |

开发约定在 [`CLAUDE.md`](CLAUDE.md)，参与贡献见 [`CONTRIBUTING.md`](CONTRIBUTING.md)。这个仓库从内部仓库同步，代码注释里提到的部分内部规划文档不在这里。

## 许可证

[Apache License 2.0](LICENSE)，第三方组件见 [`ThirdPartyNotices.md`](uGit/Resources/ThirdPartyNotices.md)。许可证不授予 uGit 名称和图标的商标权，分发改过的版本请换掉它们。
