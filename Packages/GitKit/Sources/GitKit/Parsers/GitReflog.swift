import Foundation

/// 最近检出过的分支（照 GitHub Desktop `getRecentBranches`）：读 HEAD 的 reflog，按时间倒序取
/// `checkout: moving from A to B` 里的 B；`Branch: renamed refs/heads/A to refs/heads/B` 的旧名 A 排除。
public enum GitRecentBranchesParser {
    /// `git log -g` 而不是 `git reflog show`：可以用 `-n` 封顶，巨大的 reflog 不会拖慢。
    /// `--pretty=oneline --no-abbrev-commit`：每行「完整 sha + 空格 + reflog 说明」，与用户的
    /// `log.abbrevCommit` / `format.pretty` 配置无关。`--`：`HEAD` 不被当成路径。
    public static let arguments = ["log", "-g", "--no-abbrev-commit", "--pretty=oneline", "HEAD", "-n", "2500", "--"]

    public static func parse(_ output: String, limit: Int) -> [String] {
        guard limit > 0 else { return [] }
        var names: [String] = []
        var seen = Set<String>()
        var excluded = Set<String>()
        for line in output.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let entry = entry(String(line)) else { continue }
            if entry.renamed { excluded.insert(entry.from) }
            if !excluded.contains(entry.to), seen.insert(entry.to).inserted {
                names.append(entry.to)
                if names.count == limit { break }
            }
        }
        return names
    }

    /// 一行 reflog 里的切换 / 改名：`<sha> checkout: moving from A to B`、`<sha> Branch: renamed refs/heads/A to refs/heads/B`。
    static func entry(_ line: String) -> (renamed: Bool, from: String, to: String)? {
        let lowered = line.lowercased()
        let renamed: Bool
        let rest: Substring
        if let range = lowered.range(of: "checkout: moving from ") {
            renamed = false
            rest = line[range.upperBound...]
        } else if let range = lowered.range(of: "renamed ") {
            renamed = true
            rest = line[range.upperBound...]
        } else {
            return nil
        }
        guard let separator = rest.range(of: " to ", options: .backwards) else { return nil }
        let from = strip(rest[..<separator.lowerBound])
        let to = strip(rest[separator.upperBound...])
        guard !from.isEmpty, !to.isEmpty else { return nil }
        return (renamed, from, to)
    }

    private static func strip(_ name: Substring) -> String {
        var value = name.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix("refs/heads/") { value.removeFirst("refs/heads/".count) }
        return value
    }
}
