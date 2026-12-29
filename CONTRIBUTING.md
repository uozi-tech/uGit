# 参与贡献 / Contributing

欢迎提 issue 和 pull request。动手前先读 [`CLAUDE.md`](CLAUDE.md)，里面有目录说明和约定。

- 改了行为要补测试；提交前跑 `make test`。不要删除测试文件。
- 改了界面文案跑 `make sync-strings`。
- 不要改版本号和 build 号。
- 不要带入许可证不允许再分发的代码。移植别处的代码，在文件头写明来源和许可证，并更新 `uGit/Resources/ThirdPartyNotices.md`。
- 贡献按 Apache License 2.0 授权（见许可证第 5 条）。
- 这个仓库从内部仓库同步。PR 通过后由维护者合进内部仓库，随下一次同步出现在这里。

Issues and pull requests are welcome. Add tests for behavior changes, run `make test` before submitting, and only include code whose license allows redistribution. Contributions are licensed under the Apache License 2.0. This repository is synced from an internal one: maintainers apply accepted pull requests there, and they appear here with the next sync.

## 安全问题 / Security

请不要在公开 issue 里写漏洞细节，用 GitHub 的 [Report a vulnerability](https://github.com/uozi-tech/uGit/security/advisories/new) 私下告诉我们。

Please report vulnerabilities privately through GitHub's [Report a vulnerability](https://github.com/uozi-tech/uGit/security/advisories/new), not in a public issue.
