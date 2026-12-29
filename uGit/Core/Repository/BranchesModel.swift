import Foundation
import Observation
import GitKit

/// Branches 页（只读）：按「当前 / 本地 / 远程」分区、按名字过滤；选中分支后加载它最近的提交。
@Observable
final class BranchesModel {
    enum SectionKind: Int, CaseIterable, Identifiable {
        case current, local, remote
        var id: Int { rawValue }

        var title: String {
            switch self {
            case .current: String(localized: "当前")
            case .local: String(localized: "本地")
            case .remote: String(localized: "远端")
            }
        }
    }

    struct Section: Identifiable, Equatable {
        var kind: SectionKind
        var branches: [GitBranch]
        var id: Int { kind.rawValue }
    }

    static let recentCommitLimit = 50

    /// 选中的分支（完整引用名），可多选。
    private(set) var selectedRefs: Set<String> = []
    /// 唯一选中的分支：详情区显示它；没选或多选时为 nil。
    var selectedRef: String? { selectedRefs.count == 1 ? selectedRefs.first : nil }
    /// ⇧ 点击连选的起点。
    @ObservationIgnored private var anchorRef: String?
    private(set) var recentCommits: [GitCommit] = []
    private(set) var isLoadingCommits = false
    /// 点「最近提交」的一行后在本页看这个提交（头部 + 改动文件 + diff）；`commit == nil` 时显示分支信息与最近提交。
    let commitDetail = CommitDetailModel()

    @ObservationIgnored private var commitsTask: Task<Void, Never>?
    /// 上次算的分区：列表的 body 在每次点行、`isBusy` 变化、清理标记到达时都会重跑，几千个远端分支时
    /// 每次都过滤 + `localizedStandardCompare` 排序太贵。分支数组没换（`==` 先比缓冲区，没换时 O(1)）、
    /// 过滤词没变就直接用。
    @ObservationIgnored private var sectionsCache: (branches: [GitBranch], filter: String, sections: [Section])?

    @ObservationIgnored private var sortedCache: (branches: [GitBranch], sections: [Section])?

    /// `sections(for:filter:)` 的缓存版（界面用）。
    func sections(branches: [GitBranch], filter: String) -> [Section] {
        if let cache = sectionsCache, cache.filter == filter, cache.branches == branches { return cache.sections }
        // 排序（远端按名字的本地化比较）比过滤贵得多：全部分支只排一次，过滤从排好的里挑，顺序不变。
        if sortedCache?.branches != branches { sortedCache = (branches, Self.sections(for: branches, filter: "")) }
        let name = NameFilter(filter)
        let sections = (sortedCache?.sections ?? []).compactMap { section -> Section? in
            guard !name.isEmpty else { return section }
            let branches = section.branches.filter { name.matches($0.displayName) }
            return branches.isEmpty ? nil : Section(kind: section.kind, branches: branches)
        }
        sectionsCache = (branches, filter, sections)
        return sections
    }

    /// 左栏列表的一行：分支或 tag。
    enum ListRow: Identifiable, Equatable {
        case branch(GitBranch)
        case tag(GitTag)

        var id: String {
            switch self {
            case .branch(let branch): "branch:\(branch.id)"
            case .tag(let tag): "tag:\(tag.id)"
            }
        }
    }

    struct ListContent: Equatable {
        var branches: [(kind: SectionKind, rows: [ListRow])] = []
        var tags: [ListRow] = []
        var isEmpty: Bool { branches.isEmpty && tags.isEmpty }

        /// 全部分支行的引用名，从上到下。
        var branchRefs: [String] {
            branches.flatMap(\.rows).compactMap { if case .branch(let branch) = $0 { branch.refName } else { nil } }
        }

        static func == (lhs: ListContent, rhs: ListContent) -> Bool {
            lhs.tags == rhs.tags && lhs.branches.map(\.kind) == rhs.branches.map(\.kind) && zip(lhs.branches, rhs.branches).allSatisfy { $0.rows == $1.rows }
        }
    }

    @ObservationIgnored private var listCache: (branches: [GitBranch], tags: [GitTag], filter: String, content: ListContent)?

    /// 左栏的全部行（分区 + tag）。输入没变就给同一份数组：列表拿它和上次的比，同一块存储是 O(1)。
    func listContent(branches: [GitBranch], tags: [GitTag], filter: String) -> ListContent {
        if let cache = listCache, cache.filter == filter, cache.branches == branches, cache.tags == tags { return cache.content }
        let content = ListContent(
            branches: sections(branches: branches, filter: filter).map { ($0.kind, $0.branches.map(ListRow.branch)) },
            tags: Self.filteredTags(tags, filter: filter).map(ListRow.tag))
        listCache = (branches, tags, filter, content)
        return content
    }

    static func filteredTags(_ tags: [GitTag], filter: String) -> [GitTag] {
        let filter = NameFilter(filter)
        return filter.isEmpty ? tags : tags.filter { filter.matches($0.name) }
    }

    /// 分区（纯函数）：当前分支单独一组；本地分支按最近提交时间倒序；远端分支按名字。
    static func sections(for branches: [GitBranch], filter: String) -> [Section] {
        let filter = NameFilter(filter)
        let matching = filter.isEmpty ? branches : branches.filter { filter.matches($0.displayName) }
        let current = matching.filter(\.isHead)
        let local = matching.filter { !$0.isRemote && !$0.isHead }
            .sorted { ($0.committerDate ?? .distantPast) > ($1.committerDate ?? .distantPast) }
        let remote = matching.filter(\.isRemote)
            .sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        return [
            Section(kind: .current, branches: current),
            Section(kind: .local, branches: local),
            Section(kind: .remote, branches: remote),
        ].filter { !$0.branches.isEmpty }
    }

    func select(_ branch: GitBranch, repository: URL, client: GitClient, remoteNames: Set<String>) {
        anchorRef = branch.refName
        setSelection([branch.refName], repository: repository, client: client, remoteNames: remoteNames)
    }

    /// 点分支行：普通单击只选它；⌘ 增减这一行；⇧ 从锚点到这一行连成一段（替换原来的选中）。
    /// `visible`：列表里从上到下看得见的分支，只有连选时才取。
    func click(_ branch: GitBranch, _ kind: ChangeClick, visible: () -> [String], repository: URL, client: GitClient, remoteNames: Set<String>) {
        var refs: Set<String> = [branch.refName]
        switch kind {
        case .plain:
            anchorRef = branch.refName
        case .toggle:
            refs = selectedRefs.symmetricDifference(refs)
            anchorRef = branch.refName
        case .extend:
            let order = visible()
            if let anchorRef, let start = order.firstIndex(of: anchorRef), let end = order.firstIndex(of: branch.refName) {
                refs = Set(order[min(start, end)...max(start, end)])
            } else {
                anchorRef = branch.refName
            }
        }
        setSelection(refs, repository: repository, client: client, remoteNames: remoteNames)
    }

    /// 过滤后：多选里看不见的移出选中，批量操作不会碰到它们。单选不动（详情照常显示）。
    func limitMultiSelection(to visible: [String], repository: URL, client: GitClient, remoteNames: Set<String>) {
        guard selectedRefs.count > 1 else { return }
        setSelection(selectedRefs.intersection(visible), repository: repository, client: client, remoteNames: remoteNames)
    }

    private func setSelection(_ refs: Set<String>, repository: URL, client: GitClient, remoteNames: Set<String>) {
        guard refs != selectedRefs else { return }
        selectedRefs = refs
        commitDetail.clear()
        if let selectedRef {
            loadCommits(for: selectedRef, repository: repository, client: client, remoteNames: remoteNames)
        } else {
            commitsTask?.cancel()
            recentCommits = []
            isLoadingCommits = false
        }
    }

    /// 分支列表刷新后：不在了的分支移出选中；只选着一个时重读它的提交。
    func update(branches: [GitBranch], repository: URL, client: GitClient, remoteNames: Set<String>) {
        guard !selectedRefs.isEmpty else { return }
        let previous = selectedRef
        let remaining = selectedRefs.intersection(branches.map(\.refName))
        guard !remaining.isEmpty else { return reset() }
        setSelection(remaining, repository: repository, client: client, remoteNames: remoteNames)
        if let selectedRef, selectedRef == previous {
            loadCommits(for: selectedRef, repository: repository, client: client, remoteNames: remoteNames)
        }
    }

    func reset() {
        commitsTask?.cancel()
        selectedRefs = []
        anchorRef = nil
        recentCommits = []
        isLoadingCommits = false
        commitDetail.clear()
    }

    func showCommit(_ commit: GitCommit, repository: URL, client: GitClient) {
        commitDetail.show(commit, repository: repository, client: client)
    }

    /// 从提交详情回到分支信息与最近提交。
    func closeCommit() {
        commitDetail.clear()
    }

    private func loadCommits(for ref: String, repository: URL, client: GitClient, remoteNames: Set<String>) {
        commitsTask?.cancel()
        isLoadingCommits = true
        commitsTask = Task { [weak self] in
            let commits = (try? await client.log(in: repository, range: ref, limit: Self.recentCommitLimit, remoteNames: remoteNames)) ?? []
            guard !Task.isCancelled, let self, self.selectedRef == ref else { return }
            self.recentCommits = commits
            self.isLoadingCommits = false
        }
    }
}
