import Foundation
import GitKit

/// 仓库列表分组（移植自 Electron 版 `group-repositories.ts`）。
///
/// - 能识别 remote 的仓库按 owner 分组：github.com 只显示 owner，其他主机显示 `host[:port]: owner`
///   （端口保留，修掉旧版 Gitea 非标准端口的问题）。
/// - 其余按父目录分组。
/// - 主 worktree 也在列表里时，隐藏它的 linked worktree。
/// - 可见仓库多于 `recentThreshold` 个时，顶部加一个「最近」组（最近打开的前 `recentLimit` 个）。
///
/// 组的顺序：最近 → owner 组（按主机、owner）→ 目录组（按路径）；组内按显示名不区分大小写排序。
nonisolated enum RepositoryGrouping {
    static let recentThreshold = 7
    static let recentLimit = 5

    struct Group: Identifiable, Equatable, Sendable {
        enum Kind: Equatable, Sendable {
            case recent
            case owner(host: String, owner: String)
            case folder(String)
        }

        var kind: Kind
        var items: [Entry]

        var id: String { Self.key(for: kind) }

        var label: String {
            switch kind {
            case .recent:
                return String(localized: "最近")
            case .owner(let host, let owner):
                return host == "github.com" ? owner : "\(host): \(owner)"
            case .folder(let path):
                return RepositoryListItem.abbreviatingHome(path)
            }
        }

        /// 排序键：前缀数字决定组的先后（同 Electron 版 `getGroupKey`）。
        static func key(for kind: Kind) -> String {
            switch kind {
            case .recent: "0:recent"
            case .owner(let host, let owner): "1:\(host):\(owner)"
            case .folder(let path): "2:folder:\(path)"
            }
        }
    }

    struct Entry: Identifiable, Equatable, Sendable {
        var item: RepositoryListItem
        /// 同组（或「最近」组里跨组）有重名，需要额外显示路径区分。
        var needsDisambiguation: Bool
        /// 缩进层级：0 = 普通项；1 = 挂在主仓库下的 linked worktree（`WorktreeDisplay.nested`）。
        var depth = 0

        var id: String { item.id }
    }

    /// 主仓库也在列表里时，它的 linked worktree 怎么显示。
    enum WorktreeDisplay: String, CaseIterable, Sendable {
        /// 隐藏（原版行为）。
        case hidden
        /// 作为子项缩进挂在主仓库下面（M4 新增）。
        case nested
    }

    static func groups(for items: [RepositoryListItem], worktreeDisplay: WorktreeDisplay = .hidden) -> [Group] {
        let visible = hidingLinkedWorktrees(items)
        let children = worktreeDisplay == .nested ? linkedWorktreesByMain(items) : [:]
        var buckets: [String: (kind: Group.Kind, items: [RepositoryListItem])] = [:]

        func add(_ kind: Group.Kind, _ item: RepositoryListItem) {
            let key = Group.key(for: kind)
            buckets[key, default: (kind, [])].items.append(item)
        }

        for item in visible {
            add(groupKind(for: item), item)
        }
        if visible.count > recentThreshold {
            let recent = visible
                .filter { $0.lastOpenedAt != nil }
                .sorted { ($0.lastOpenedAt ?? .distantPast) > ($1.lastOpenedAt ?? .distantPast) }
                .prefix(recentLimit)
            for item in recent { add(.recent, item) }
        }

        // 重名统计：「最近」组的项必然也在别的组里，不重复计数。
        var allTitles: [String: Int] = [:]
        for (_, bucket) in buckets where bucket.kind != .recent {
            for item in bucket.items { allTitles[item.title, default: 0] += 1 }
        }

        return buckets.keys.sorted().map { key in
            let bucket = buckets[key]!
            var groupTitles: [String: Int] = [:]
            for item in bucket.items { groupTitles[item.title, default: 0] += 1 }
            let isRecent = bucket.kind == .recent
            let isFolder: Bool
            if case .folder = bucket.kind { isFolder = true } else { isFolder = false }
            let sortedItems = isRecent ? bucket.items : bucket.items.sorted {
                $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending
            }
            return Group(kind: bucket.kind, items: sortedItems.flatMap { item -> [Entry] in
                let entry = Entry(
                    item: item,
                    needsDisambiguation: (isFolder && (groupTitles[item.title] ?? 0) > 1)
                        || (isRecent && (allTitles[item.title] ?? 0) > 1)
                )
                // 「最近」组不展开子项（它们在主仓库所在的组里）。
                guard !isRecent, let linked = children[item.path] else { return [entry] }
                return [entry] + linked.map { Entry(item: $0, needsDisambiguation: false, depth: 1) }
            })
        }
    }

    /// 主仓库路径 → 它在列表里的 linked worktree（按显示名排序）。只收主仓库也在列表里的那些
    /// （也就是 `hidingLinkedWorktrees` 会藏掉的那些）。
    static func linkedWorktreesByMain(_ items: [RepositoryListItem]) -> [String: [RepositoryListItem]] {
        func normalized(_ path: String?) -> String? {
            path.map { ($0 as NSString).standardizingPath }
        }
        var mainByCommon: [String: String] = [:]
        for item in items {
            guard let gitDir = normalized(item.gitDirectory), let common = normalized(item.commonDirectory), gitDir == common else { continue }
            mainByCommon[common] = item.path
        }
        var result: [String: [RepositoryListItem]] = [:]
        for item in items {
            guard let gitDir = normalized(item.gitDirectory), let common = normalized(item.commonDirectory), gitDir != common,
                  let main = mainByCommon[common] else { continue }
            result[main, default: []].append(item)
        }
        return result.mapValues { $0.sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending } }
    }

    static func groupKind(for item: RepositoryListItem) -> Group.Kind {
        if let remote = item.parsedRemote {
            let host = remote.isGitHubDotCom ? "github.com" : remote.hostWithPort
            return .owner(host: host, owner: remote.owner)
        }
        let parent = (item.path as NSString).deletingLastPathComponent
        return .folder(parent.isEmpty ? item.path : parent)
    }

    /// 主 worktree（git 目录 == 公共 git 目录）在列表里时，去掉指向同一公共目录的 linked worktree。
    /// 元数据缺失的项一律保留。
    static func hidingLinkedWorktrees(_ items: [RepositoryListItem]) -> [RepositoryListItem] {
        func normalized(_ path: String?) -> String? {
            path.map { ($0 as NSString).standardizingPath }
        }
        let mainCommonDirs = Set(items.compactMap { item -> String? in
            guard let gitDir = normalized(item.gitDirectory),
                  let common = normalized(item.commonDirectory),
                  gitDir == common
            else { return nil }
            return common
        })
        return items.filter { item in
            guard let gitDir = normalized(item.gitDirectory),
                  let common = normalized(item.commonDirectory),
                  gitDir != common
            else { return true }
            return !mainCommonDirs.contains(common)
        }
    }
}

/// 标题栏仓库下拉的过滤与排序（⌘K 只借用空查询的排序；⌘K 有查询时由 `CommandPaletteSearch` 打分，规则不同）。
///
/// 空查询：按最近打开排序（打开过的在前，再按名字）。有查询时不区分大小写，按「完全相同 > 前缀 > 包含 >
/// 子序列」打分；显示名 / 目录名权重高于路径，路径只认连续子串（整条路径做子序列太松：`uterm` 能在
/// `~/Workspace/uozi/…/store-admin` 里凑出来）。同分再按最近打开排序。
nonisolated enum RepositorySwitcherFilter {
    /// 下拉面板的搜索：只留命中的仓库，去掉空组；搜索时不列「最近」组（命中的仓库都在各自的组里）。
    /// 组按组内最好的命中排序，组内按命中排序（挂在主仓库下的 worktree 跟着主仓库走），最匹配的排在最上面，
    /// 回车打开的也是它。
    static func filter(_ groups: [RepositoryGrouping.Group], query: String) -> [RepositoryGrouping.Group] {
        guard !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return groups }
        let all = groups.flatMap { $0.items.map(\.item) }
        var rank: [String: Int] = [:]
        for (index, item) in results(for: query, in: all).enumerated() where rank[item.id] == nil {
            rank[item.id] = index
        }
        let ranked = groups.compactMap { group -> (group: RepositoryGrouping.Group, best: Int)? in
            guard group.kind != .recent else { return nil }
            // 主仓库连同它下面缩进的 worktree 是一块，块内保持原顺序，块按其中最好的命中排。
            var blocks: [[RepositoryGrouping.Entry]] = []
            for entry in group.items {
                if entry.depth > 0, !blocks.isEmpty { blocks[blocks.count - 1].append(entry) } else { blocks.append([entry]) }
            }
            let matched = blocks.compactMap { block -> (entries: [RepositoryGrouping.Entry], best: Int)? in
                let entries = block.filter { rank[$0.item.id] != nil }
                guard let best = entries.compactMap({ rank[$0.item.id] }).min() else { return nil }
                return (entries, best)
            }
            guard let best = matched.map(\.best).min() else { return nil }
            var group = group
            group.items = matched.sorted { $0.best < $1.best }.flatMap(\.entries)
            return (group, best)
        }
        return ranked.sorted { $0.best < $1.best }.map(\.group)
    }

    static func results(for query: String, in items: [RepositoryListItem]) -> [RepositoryListItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let byRecency: (RepositoryListItem, RepositoryListItem) -> Bool = { lhs, rhs in
            switch (lhs.lastOpenedAt, rhs.lastOpenedAt) {
            case let (l?, r?) where l != r: return l > r
            case (_?, nil): return true
            case (nil, _?): return false
            default: return lhs.title.localizedCaseInsensitiveCompare(rhs.title) == .orderedAscending
            }
        }
        guard !trimmed.isEmpty else {
            return items.sorted(by: byRecency)
        }
        let scored = items.compactMap { item -> (RepositoryListItem, Int)? in
            let score = max(
                score(trimmed, in: item.title.lowercased(), weight: 3),
                score(trimmed, in: item.name.lowercased(), weight: 3),
                score(trimmed, in: item.displayPath.lowercased(), weight: 1, allowsSubsequence: false)
            )
            return score > 0 ? (item, score) : nil
        }
        return scored.sorted { lhs, rhs in
            lhs.1 != rhs.1 ? lhs.1 > rhs.1 : byRecency(lhs.0, rhs.0)
        }.map(\.0)
    }

    /// 0 = 不匹配。
    static func score(_ query: String, in text: String, weight: Int, allowsSubsequence: Bool = true) -> Int {
        if text == query { return 40 * weight }
        if text.hasPrefix(query) { return 30 * weight }
        if text.contains(query) { return 20 * weight }
        return allowsSubsequence && isSubsequence(query, of: text) ? 10 * weight : 0
    }

    static func isSubsequence(_ query: String, of text: String) -> Bool {
        var remaining = text[...]
        for character in query {
            guard let index = remaining.firstIndex(of: character) else { return false }
            remaining = remaining[remaining.index(after: index)...]
        }
        return true
    }
}
