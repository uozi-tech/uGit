import Foundation
import GitKit

/// 助手 `draft_pull_request`（M6）：取当前分支相对目标分支的提交与三点 diff，交给提交信息生成器写 PR 标题 / 正文。
///
/// 复用 `CommitMessageGenerator`（同一套 provider、超时、随机 tag 包 diff 防注入），只把用户提示词换成 PR 的。
nonisolated enum PullRequestDraftInput {
    struct Range: Sendable {
        /// `base..HEAD` 的提交（新 → 旧）。
        var commits: [GitCommit]
        /// 给模型看的输入：提交列表 + `base...HEAD` 的 diff（截断到生成器上限）。
        var text: String
    }

    static func collect(client: GitClient, root: URL, baseRef: String) async throws -> Range {
        let commits = try await client.log(in: root, range: "\(baseRef)..HEAD", limit: 200)
        let diff = try await client.rawDiff(in: root, target: .compare(base: baseRef, head: "HEAD", threeDot: true))
        let list = commits.map { "- \($0.shortSHA) \($0.subject)" }.joined(separator: "\n")
        let text = "# Commits\n\(list)\n\n# Diff\n" + String(decoding: diff, as: UTF8.self)
        return Range(commits: commits, text: CommitMessageGenerator.truncated(text))
    }

    /// PR 用的用户提示词（替换默认的提交信息提示词；`[将你的 git diff 粘贴到这里]` 处换成提交列表 + diff）。
    static let prompt = """
    # Role
    你是资深工程师，要为一个分支写 Pull Request 的标题和描述。

    # Rules
    1. 标题：一句话说清这个 PR 做了什么，不超过 60 个字符，不加句号。
    2. 描述：用 Markdown。先一两句说明动机，再用列表列出主要改动；有破坏性变更、迁移步骤或需要注意的地方单独写一节。
    3. 只根据给出的提交和 diff 写，不要编造没出现的改动。

    # Input
    这是分支相对目标分支的提交列表与改动：
    [将你的 git diff 粘贴到这里]

    # Output
    输出 JSON：{"title": "...", "description": "..."}，不要输出别的内容。

    请输出中文
    """
}
