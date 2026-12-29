# 新建仓库的模板

「新建仓库」弹窗（`NewRepositoryModel` / `RepositoryTemplates`）可选的 .gitignore 模板与许可证全文。
随 App 打包，**不联网下载**。改动这里的文件就是改动用户新仓库里会写入的内容，替换时整份覆盖、不要手改正文。

> Xcode 的同步文件夹会把这些资源平铺进 `Contents/Resources/`：文件名（不含目录）必须全 App 唯一。
> 本文件也随包分发，满足下面 choosealicense.com 的 MIT 许可要求保留版权声明。

## gitignore/

取自 [github/gitignore](https://github.com/github/gitignore)，CC0 1.0（公共领域，无需署名，这里仍注明来源）。
本地快照来自 GitHub Desktop 3.5.11 应用包内 `static/gitignore`（Desktop 以 git 子模块引入同一仓库）。

| 文件 | 上游路径 |
|---|---|
| `Swift.gitignore` | `Swift.gitignore` |
| `Xcode.gitignore` | `Global/Xcode.gitignore` |
| `Node.gitignore` | `Node.gitignore` |
| `Python.gitignore` | `Python.gitignore` |
| `Go.gitignore` | `Go.gitignore` |
| `Rust.gitignore` | `Rust.gitignore` |
| `Java.gitignore` | `Java.gitignore` |
| `macOS.gitignore` | `Global/macOS.gitignore` |
| `Unity.gitignore` | `Unity.gitignore` |
| `C++.gitignore` | `C++.gitignore` |

## licenses/

许可证全文取自 [github/choosealicense.com](https://github.com/github/choosealicense.com) 的 `_licenses/`（去掉 YAML 头，
与 GitHub Desktop 3.5.11 的 `static/available-licenses.json` 一致）。占位符 `[year]` / `[fullname]`（也认 `{…}` 与
`[email]` / `[project]` / `[description]`）在写入时替换，见 `LicenseTemplate.render`；Apache-2.0 附录里的
`[yyyy] [name of copyright owner]` 是给使用者照抄的样例，按上游原样保留。

文件名用 SPDX 标识：`MIT`、`Apache-2.0`、`GPL-3.0`、`BSD-2-Clause`、`BSD-3-Clause`、`MPL-2.0`、`Unlicense`。

choosealicense.com 的许可：

```
Copyright (c) 2013-2023 GitHub, Inc. and contributors

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in
all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY,
FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE
AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER
LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM,
OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN
THE SOFTWARE.
```
