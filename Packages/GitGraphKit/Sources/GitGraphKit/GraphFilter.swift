import Foundation

/// 图谱的搜索与分支过滤。
///
/// 两个条件同时生效时取交集：先按分支过滤得到可见集合，再在其中按搜索词筛选。
/// 过滤后的提交应重新布局（父提交不在可见集合里就画成延伸出屏幕）。
public enum GraphFilter {
    /// 归一化输入：去掉首尾空白并转小写；为空表示不过滤。
    public static func normalize(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    /// 分支过滤：引用名（`GraphRef.name`，不区分大小写的子串匹配）命中的提交，加上它们在已加载集合里的全部祖先。
    ///
    /// - Returns: 可见的 SHA 集合；过滤词为空时返回 `nil`，表示不过滤。
    public static func branchVisibleSHAs(in commits: [GraphCommitInput], branchFilter: String) -> Set<String>? {
        let filter = normalize(branchFilter)
        guard !filter.isEmpty else { return nil }

        var commitBySHA: [String: GraphCommitInput] = [:]
        for commit in commits {
            commitBySHA[commit.sha] = commit
        }

        var stack = commits
            .filter { commit in commit.refs.contains { $0.name.lowercased().contains(filter) } }
            .map(\.sha)
        var visible = Set<String>()

        while let sha = stack.popLast() {
            guard visible.insert(sha).inserted, let commit = commitBySHA[sha] else { continue }
            for parent in commit.parents where commitBySHA[parent] != nil && !visible.contains(parent) {
                stack.append(parent)
            }
        }
        return visible
    }

    /// 搜索：SHA、标题、作者名、任一引用名包含搜索词（不区分大小写）。搜索词为空时总是命中。
    public static func matchesSearch(_ commit: GraphCommitInput, query: String) -> Bool {
        let query = normalize(query)
        guard !query.isEmpty else { return true }
        return commit.sha.lowercased().contains(query)
            || commit.summary.lowercased().contains(query)
            || commit.authorName.lowercased().contains(query)
            || commit.refs.contains { $0.name.lowercased().contains(query) }
    }

    /// 应用两个过滤条件，保持原有顺序。
    public static func visibleCommits(
        _ commits: [GraphCommitInput],
        searchText: String,
        branchFilter: String
    ) -> [GraphCommitInput] {
        let branchVisible = branchVisibleSHAs(in: commits, branchFilter: branchFilter)
        return commits.filter { commit in
            if let branchVisible, !branchVisible.contains(commit.sha) { return false }
            return matchesSearch(commit, query: searchText)
        }
    }
}
