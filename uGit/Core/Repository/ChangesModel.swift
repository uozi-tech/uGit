import Foundation
import Observation
import GitKit

/// 变更列表的分区。一个文件可以同时在「已暂存」和「未暂存」里（暂存后又改过）。
nonisolated enum ChangeSection: Int, CaseIterable, Identifiable {
    case conflicted
    case staged
    case unstaged
    case untracked

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .conflicted: String(localized: "冲突")
        case .staged: String(localized: "已暂存")
        case .unstaged: String(localized: "未暂存")
        case .untracked: String(localized: "未跟踪")
        }
    }
}

/// 变更列表里的一行：分区 + status 条目。
nonisolated struct ChangeItem: Identifiable, Equatable {
    let section: ChangeSection
    let entry: GitStatusEntry
    /// `<分区>:<路径>`。建树、展开、`ForEach` 都按它查表，建一次存下（不在每次读时重新拼）。
    let id: String

    init(section: ChangeSection, entry: GitStatusEntry) {
        self.section = section
        self.entry = entry
        id = "\(section.rawValue):\(entry.path)"
    }

    var path: String { entry.path }

    /// 本分区里这个文件的状态字母（M / A / D / R / C / T / U / ?）。
    var code: Character {
        switch section {
        case .conflicted: return "U"
        case .untracked: return "?"
        case .staged: return entry.index.rawValue
        case .unstaged: return entry.worktree.rawValue
        }
    }

    /// 本行对应的 diff 目标与路径。
    var diffTarget: GitDiffTarget {
        switch section {
        case .conflicted, .unstaged: .workingTree
        case .staged: .staged
        case .untracked: .untracked(path: entry.path)
        }
    }

    /// 在 `repository`（工作区目录）里读本行 diff 的请求。
    func diffRequest(repository: URL) -> DiffLoader.Request {
        DiffLoader.Request(repository: repository, target: diffTarget, paths: diffPaths)
    }

    var diffPaths: [String] {
        switch section {
        case .untracked: []
        // 重命名记在暂存区里：把原路径一起带上，git 才能把两边配成 rename。
        case .staged: [entry.originalPath, entry.path].compactMap { $0 }
        case .conflicted, .unstaged: [entry.path]
        }
    }
}

/// 过滤选项里「新增 / 修改 / 删除」看的改动类型（按本分区的状态字母）。
enum ChangeKind: Equatable, CaseIterable {
    case added, modified, deleted

    var title: String {
        switch self {
        case .added: String(localized: "新增")
        case .modified: String(localized: "修改")
        case .deleted: String(localized: "删除")
        }
    }

    /// 未跟踪算新增；重命名 / 复制 / 类型变化算修改；冲突（U）不属于任何一类。
    init?(code: Character) {
        switch code {
        case "A", "?": self = .added
        case "M", "T", "R", "C": self = .modified
        case "D": self = .deleted
        default: return nil
        }
    }
}

/// 文件列表的过滤选项（「过滤」下拉，可多选）。分区类选项之间取并集，类型类选项之间取并集，两类之间取交集。
enum ChangeFilterOption: Int, CaseIterable, Identifiable {
    case staged, unstaged, untracked, conflicted
    case added, modified, deleted

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .staged: String(localized: "仅已暂存")
        case .unstaged: String(localized: "仅未暂存")
        case .untracked: String(localized: "仅未跟踪")
        case .conflicted: String(localized: "仅冲突")
        case .added: ChangeKind.added.title
        case .modified: ChangeKind.modified.title
        case .deleted: ChangeKind.deleted.title
        }
    }

    var section: ChangeSection? {
        switch self {
        case .staged: .staged
        case .unstaged: .unstaged
        case .untracked: .untracked
        case .conflicted: .conflicted
        case .added, .modified, .deleted: nil
        }
    }

    var kind: ChangeKind? {
        switch self {
        case .added: .added
        case .modified: .modified
        case .deleted: .deleted
        case .staged, .unstaged, .untracked, .conflicted: nil
        }
    }
}

/// 文件列表的过滤：路径子串（不分大小写）+ 选项。纯值，可单测。
struct ChangeFilter: Equatable {
    var text = ""
    var options: Set<ChangeFilterOption> = []

    var isActive: Bool { !NameFilter(text).isEmpty || !options.isEmpty }

    func matches(_ item: ChangeItem) -> Bool { Matcher(self).matches(item) }

    /// 过滤后的分区：没有匹配项的分区整个去掉。
    func apply(to sections: [ChangesModel.Section]) -> [ChangesModel.Section] {
        guard isActive else { return sections }
        let matcher = Matcher(self)
        return sections.compactMap { section in
            guard matcher.accepts(section.kind) else { return nil }
            let items = section.items.filter(matcher.matches)
            return items.isEmpty ? nil : ChangesModel.Section(kind: section.kind, items: items)
        }
    }

    /// 条件只解析一次，再逐个文件比（几万个文件时每敲一个字都要过一遍）。
    private struct Matcher {
        private let sections: Set<ChangeSection>
        private let kinds: Set<ChangeKind>
        private let name: NameFilter

        init(_ filter: ChangeFilter) {
            sections = Set(filter.options.compactMap(\.section))
            kinds = Set(filter.options.compactMap(\.kind))
            name = NameFilter(filter.text)
        }

        func accepts(_ section: ChangeSection) -> Bool { sections.isEmpty || sections.contains(section) }

        func matches(_ item: ChangeItem) -> Bool {
            guard accepts(item.section) else { return false }
            if !kinds.isEmpty {
                guard let kind = ChangeKind(code: item.code), kinds.contains(kind) else { return false }
            }
            return name.matches(item.path)
        }
    }
}

/// 点文件行（分支页的分支行同）时按住的修饰键：⌘ 增减、⇧ 从锚点扩成一段（同 Finder）。
enum ChangeClick: Equatable {
    case plain, toggle, extend
}

/// Changes 页：按分区组织 status 条目，管理选中文件（可多选）、过滤与选中文件的 diff。
@Observable
final class ChangesModel {
    nonisolated struct Section: Identifiable, Equatable {
        var kind: ChangeSection
        var items: [ChangeItem]
        var id: Int { kind.rawValue }
    }

    /// 全部分区（不受过滤影响；提交、全部暂存等按它算）。
    private(set) var sections: [Section] = []
    /// 过滤后的分区：列表、分区计数、键盘移动与「全选」都按它。没在过滤时就是 `sections`（不另存一份）。
    var visibleSections: [Section] { filter.isActive ? filteredSections : sections }
    private var filteredSections: [Section] = []

    /// 过滤条件。改它会重算 `visibleSections`，并把被滤掉的文件移出选中（批量操作不会碰到看不见的文件）。
    private(set) var filter = ChangeFilter()
    /// 请过滤框获得焦点（⌘L）；同一值连按也算新请求。
    private(set) var filterFocusRequest = 0

    /// 选中的行（多选）。`selectedID` / `selectedItem` 只在恰好选中一行时有值（diff 区显示它）。
    private(set) var selectedIDs: Set<String> = []
    /// 键盘光标：↑↓ 从这里走，⇧ 扩选的活动端。
    private(set) var cursorID: String?
    /// ⇧ 扩选的固定端（最近一次单击 / ⌘ 点击的行）。
    private(set) var anchorID: String?
    /// 键盘 ↑↓ 移动选中后要滚到的行。列表只在它变化时 `scrollTo`：鼠标点选、刷新后选中跟随都不滚
    /// （ux-lessons U2 / A2：只有键盘移动选中才滚动跟随）。
    private(set) var keyboardScrollTarget: ScrollTarget?

    // MARK: 目录树（状态）

    /// 每个可见分区的目录树（按过滤后的分区建；分区内容变了才重建，见 `rebuildTree`）。
    private(set) var trees: [ChangeSection: ChangeTree] = [:]
    /// 按折叠状态展开后的全部行（各可见分区依次排）：列表、↑↓、⇧ 连选与 ⌘A 都按它。
    private(set) var treeRows: [ChangeTreeRow] = []
    /// 行 id → `treeRows` 下标（只含看得见的行）。与 `treeRows` 同时更新。
    @ObservationIgnored private var rowIndex: [String: Int] = [:]
    @ObservationIgnored private var sectionRowRanges: [ChangeSection: Range<Int>] = [:]
    /// 折叠的目录（目录行 id）。记在每个仓库自己的模型里，只在这次打开期间有效，不持久化。
    private(set) var collapsedFolders: Set<String> = []

    /// 冲突文件的处理进度（按路径；每次 status 刷新时扫描工作区里的冲突标记，见 `ConflictProgress.scan`）。
    private(set) var conflictProgress: [String: ConflictProgress] = [:]

    /// 全部冲突文件的汇总（状态条、「继续」与提交按钮用）。
    var conflictSummary: ConflictSummary {
        guard let conflicted = sections.first(where: { $0.kind == .conflicted }) else { return ConflictSummary() }
        return ConflictSummary(items: conflicted.items, progress: conflictProgress)
    }

    /// 某个冲突文件的进度；还没扫描到的按「需手动处理」。
    func conflictProgress(for path: String) -> ConflictProgress {
        conflictProgress[path] ?? .manual
    }

    /// status 刷新时与分区一起更新（在 `update(entries:)` 之前调用，界面看到的分区和进度是同一轮的）。
    func updateConflictProgress(_ progress: [String: ConflictProgress]) {
        if progress != conflictProgress { conflictProgress = progress }
    }

    /// HEAD 上的提交（「撤销上一次提交」用；按 `status.branch.oid` 变化重读）。
    private(set) var headCommit: GitCommit?
    @ObservationIgnored private var headTask: Task<Void, Never>?
    @ObservationIgnored private var headOID: String?

    struct ScrollTarget: Equatable {
        var id: String
        /// 同一行连按（到顶 / 到底后再按）也算一次新请求。
        var serial: Int
    }
    let diff = DiffSlot()
    /// diff 区里选中的行（按行暂存 / 丢弃用）。
    let diffSelection = DiffSelection()
    /// 底部提交编辑区。
    let draft = CommitDraft()
    /// 最近一次 `update` / 选择时的仓库与 client（过滤改变选中后要重载 diff）。
    @ObservationIgnored private var context: (repository: URL, client: GitClient)?
    /// 上一次 `update` 用的 status 条目：没变时不重新分区排序（每次刷新都会调 `update`，多数时候条目没变）。
    @ObservationIgnored private var appliedEntries: [GitStatusEntry]?

    /// 文件勾选框的状态：全部暂存 / 部分暂存（暂存后又改过）/ 未暂存。
    static func stagingState(of entry: GitStatusEntry) -> StagingState {
        switch (entry.hasStagedChanges, entry.hasUnstagedChanges) {
        case (true, false): .on
        case (true, true): .part
        default: .off
        }
    }

    enum StagingState: Equatable { case on, part, off }

    /// 进入合并（冲突停下）时，编辑区为空就填上 git 准备好的合并说明；合并结束后清掉。
    func operationStateDidChange(_ state: GitOperationState?) {
        if case .merge(let info) = state, draft.isEmpty, let message = info.message {
            let cleaned = message.split(separator: "\n", omittingEmptySubsequences: false)
                .filter { !$0.hasPrefix("#") }
                .joined(separator: "\n")
            let parts = GitCommitMessage.split(cleaned)
            draft.loadedFromMerge = true
            draft.summary = parts.summary
            draft.body = parts.description
        } else if state == nil, draft.loadedFromMerge {
            draft.reset()
        }
    }

    /// 恰好选中一行时的那一行。
    var selectedID: String? { selectedIDs.count == 1 ? selectedIDs.first : nil }

    var selectedItem: ChangeItem? {
        guard let selectedID else { return nil }
        return Self.item(id: selectedID, in: sections)
    }

    /// 选中的行，按列表顺序。选中的是目录行时是它下面的全部文件（空格、右键、摘要里的批量操作都作用于它们）。
    var selectedItems: [ChangeItem] {
        guard !selectedIDs.isEmpty else { return [] }
        if let folder = selectedFolder { return files(in: folder) }
        return visibleSections.flatMap { $0.items.filter { selectedIDs.contains($0.id) } }
    }

    func isSelected(_ id: String) -> Bool { selectedIDs.contains(id) }

    var totalCount: Int { sections.reduce(0) { $0 + $1.items.count } }
    var visibleCount: Int { visibleSections.reduce(0) { $0 + $1.items.count } }

    /// 把 status 条目分进四个分区（纯函数）。忽略的文件不显示。
    nonisolated static func sections(for entries: [GitStatusEntry]) -> [Section] {
        var buckets: [ChangeSection: [ChangeItem]] = [:]
        for entry in entries {
            switch entry.kind {
            case .unmerged:
                buckets[.conflicted, default: []].append(ChangeItem(section: .conflicted, entry: entry))
            case .untracked:
                buckets[.untracked, default: []].append(ChangeItem(section: .untracked, entry: entry))
            case .ignored:
                continue
            case .ordinary, .renamed, .copied:
                if entry.hasStagedChanges {
                    buckets[.staged, default: []].append(ChangeItem(section: .staged, entry: entry))
                }
                if entry.worktree != .unmodified {
                    buckets[.unstaged, default: []].append(ChangeItem(section: .unstaged, entry: entry))
                }
            }
        }
        // 按目录树的前序排（目录在前、再按名字）：列表画成树，↑↓、⇧ 连选、丢弃后落到「下一项」都按这个顺序。
        return ChangeSection.allCases.compactMap { kind in
            guard let items = buckets[kind], !items.isEmpty else { return nil }
            return Section(kind: kind, items: ChangeTree.treeOrder(items))
        }
    }

    /// status 刷新后调用：重建分区；选中的行还在就留着（单选时重载它的 diff，保留旧内容不闪），
    /// 换了分区的跟着走，全都消失了就落到同分区的下一项。
    ///
    /// `precomputed`：已经在后台按 `entries` 算好的分区；不传就在这里算。
    func update(entries: [GitStatusEntry], sections precomputed: [Section]? = nil, repository: URL, client: GitClient) {
        context = (repository, client)
        let oldVisible = visibleSections
        let previous = oldVisible.flatMap(\.items).filter { selectedIDs.contains($0.id) }
        let previousFolder = selectedFolder
        let first = previous.first.flatMap { item in
            oldVisible.first { $0.kind == item.section }?.items.firstIndex { $0.id == item.id }.map { (item, $0) }
        }
        var changed = false
        if entries != appliedEntries {
            appliedEntries = entries
            let newSections = precomputed ?? Self.sections(for: entries)
            if newSections != sections {
                sections = newSections
                changed = true
            }
        }
        if refilter() || changed { rebuildTree() }
        let visible = visibleSections
        let previousSingle = selectedID

        var kept: [String] = []
        var moved = false
        for item in previous {
            if Self.item(id: item.id, in: visible) != nil {
                kept.append(item.id)
            } else if let target = Self.item(forPath: item.path, in: visible), !kept.contains(target.id) {
                // 文件整个暂存 / 取消暂存后换了分区：选中跟着它走。
                kept.append(target.id)
                moved = true
            }
        }
        if let folder = previousFolder {
            if self.folder(id: folder.id) != nil {
                kept.append(folder.id)
            } else if let target = Self.followOrder.lazy.map({ ChangeTree.folderID(section: $0, path: folder.path) })
                .first(where: { self.folder(id: $0) != nil }) {
                // 目录里的文件整个暂存 / 取消暂存后：选中跟到另一分区的同名目录。
                kept.append(target)
                moved = true
            }
        }
        if kept.isEmpty, let (item, index) = first,
           let next = Self.neighbor(of: index, in: item.section, sections: visible) {
            // 丢弃等操作后文件整个消失：选同分区的下一项（Desktop 的行为，连续处理多个文件不用重新点，U24）。
            kept = [next.id]
            moved = true
        }
        // 选中跟着文件换了分区、落进了折叠的目录：展开它的上级，选中的行总是看得见。
        reveal(kept)
        let ids = Set(kept)
        if ids != selectedIDs { selectedIDs = ids }
        let cursor = cursorID.flatMap { ids.contains($0) ? $0 : nil } ?? kept.first
        if cursor != cursorID { cursorID = cursor }
        if let anchorID, rowIndex[anchorID] == nil { self.anchorID = cursor }

        if let item = selectedItem {
            if moved || item.id != previousSingle { diffSelection.clear() }
            loadDiff(for: item, repository: repository, client: client)
        } else {
            diff.clear()
            diffSelection.clear()
        }
    }

    /// 原来在 `kind` 分区第 `index` 行的文件消失后的落点：同分区的同一位置（即原来的下一项），已是末尾则取
    /// 新的末项；分区整个没了就是 `nil`。
    static func neighbor(of index: Int, in kind: ChangeSection, sections: [Section]) -> ChangeItem? {
        guard let items = sections.first(where: { $0.kind == kind })?.items, !items.isEmpty else { return nil }
        return items[min(index, items.count - 1)]
    }

    /// 同一路径换了分区时的落点：优先未暂存（还能继续按行暂存），其次已暂存、未跟踪、冲突。
    static let followOrder: [ChangeSection] = [.unstaged, .staged, .untracked, .conflicted]

    static func item(forPath path: String, in sections: [Section]) -> ChangeItem? {
        for kind in followOrder {
            if let item = sections.first(where: { $0.kind == kind })?.items.first(where: { $0.path == path }) {
                return item
            }
        }
        return nil
    }

    static func item(id: String, in sections: [Section]) -> ChangeItem? {
        for section in sections {
            if let item = section.items.first(where: { $0.id == id }) { return item }
        }
        return nil
    }

    /// 单击：只选这一行（已经是唯一选中的就什么都不做）。
    func select(_ item: ChangeItem, repository: URL, client: GitClient) {
        click(item, .plain, repository: repository, client: client)
    }

    /// 点文件行：普通单击只选它；⌘ 增减这一行；⇧ 从锚点到这一行连成一段（替换原来的选中）。
    func click(_ item: ChangeItem, _ kind: ChangeClick, repository: URL, client: GitClient) {
        context = (repository, client)
        switch kind {
        case .plain:
            setSelection([item.id], cursor: item.id, anchor: item.id)
        case .toggle:
            // 原来选中的是目录：⌘ 点文件后它被 `setSelection` 拿掉（目录不进多选）。
            var ids = selectedIDs
            if ids.contains(item.id) { ids.remove(item.id) } else { ids.insert(item.id) }
            setSelection(ids, cursor: item.id, anchor: item.id)
        case .extend:
            let anchor = anchorID ?? cursorID ?? item.id
            setSelection(Set(range(from: anchor, to: item.id)), cursor: item.id, anchor: anchor)
        }
    }

    /// ⌘A：选中过滤后看得见的全部文件行（折叠目录里的不算，同 Finder 的列表视图）。
    func selectAll(repository: URL, client: GitClient) {
        context = (repository, client)
        let flat = treeRows.compactMap { $0.isFolder ? nil : $0.id }
        guard !flat.isEmpty else { return }
        let cursor = cursorID.flatMap { ChangeTree.isFolderID($0) ? nil : $0 } ?? flat.first
        let anchor = anchorID.flatMap { ChangeTree.isFolderID($0) ? nil : $0 } ?? flat.first
        setSelection(Set(flat), cursor: cursor, anchor: anchor)
    }

    /// 键盘 ↑↓：在看得见的行（目录行与文件行）里移动光标；`extend`（⇧）时只在文件行之间走，从锚点连成一段。
    func moveSelection(by offset: Int, extend: Bool = false, repository: URL, client: GitClient) {
        context = (repository, client)
        guard !treeRows.isEmpty else { return }
        let current = cursorID.flatMap { rowIndex[$0] } ?? (offset > 0 ? -1 : treeRows.count)
        var target = min(max(current + offset, 0), treeRows.count - 1)
        if extend {
            // 目录行不进多选：跳过它们，到头了就不动。
            let step = offset >= 0 ? 1 : -1
            while treeRows.indices.contains(target), treeRows[target].isFolder { target += step }
            guard treeRows.indices.contains(target) else { return }
            let next = treeRows[target].id
            let anchor = anchorID ?? cursorID ?? next
            setSelection(Set(range(from: anchor, to: next)), cursor: next, anchor: anchor)
            scrollFollow(next)
        } else {
            let next = treeRows[target].id
            setSelection([next], cursor: next, anchor: next)
            scrollFollow(next)
        }
    }

    /// 可见行里 `from`…`to` 之间（含两端）的行（其中的目录行由 `setSelection` 拿掉）；任一端不可见时只取 `to`。
    private func range(from: String, to: String) -> [String] {
        guard let start = rowIndex[from], let end = rowIndex[to] else { return [to] }
        return treeRows[min(start, end)...max(start, end)].map(\.id)
    }

    private func scrollFollow(_ id: String) {
        keyboardScrollTarget = ScrollTarget(id: id, serial: (keyboardScrollTarget?.serial ?? 0) + 1)
    }

    // MARK: 目录树

    /// 一个可见分区展开后的行（列表按分区逐段画）。
    func treeRows(in kind: ChangeSection) -> ArraySlice<ChangeTreeRow> {
        guard let range = sectionRowRanges[kind], range.upperBound <= treeRows.count else { return [] }
        return treeRows[range]
    }

    /// 这个分区有没有目录行（没有时文件行不留折叠箭头的位置）。
    func hasFolders(in kind: ChangeSection) -> Bool { trees[kind]?.hasFolders ?? false }

    func folder(id: String) -> ChangeTreeFolder? {
        guard ChangeTree.isFolderID(id) else { return nil }
        for tree in trees.values {
            if let folder = tree.folder(id: id) { return folder }
        }
        return nil
    }

    /// 一行（文件或目录）的全部祖先目录 id，由近到远；不在任何树里是空数组。
    private func ancestors(of id: String) -> [String] {
        for tree in trees.values {
            let ancestors = tree.ancestors(of: id)
            if !ancestors.isEmpty { return ancestors }
        }
        return []
    }

    /// 恰好选中一个目录行时的那个目录（diff 区显示它的摘要）。
    var selectedFolder: ChangeTreeFolder? { selectedID.flatMap(folder(id:)) }

    /// 目录下（含子目录）的全部文件，按列表顺序（折叠的也算）。
    func files(in folder: ChangeTreeFolder) -> [ChangeItem] {
        trees[folder.section].map { Array($0.files(in: folder)) } ?? []
    }

    func isCollapsed(_ folderID: String) -> Bool { collapsedFolders.contains(folderID) }

    /// 折叠 / 展开一个目录。折叠后看不见的选中行移出选中（全都看不见了就选中这个目录）。
    func setFolder(_ id: String, collapsed: Bool) {
        guard collapsedFolders.contains(id) != collapsed else { return }
        if collapsed { collapsedFolders.insert(id) } else { collapsedFolders.remove(id) }
        reflattenTree()
        if collapsed { dropHiddenSelection(collapsedInto: id) }
    }

    func toggleFolder(_ id: String) {
        setFolder(id, collapsed: !isCollapsed(id))
    }

    /// 折叠 / 展开一个分区（nil：全部分区）里的全部目录。
    func setAllFolders(collapsed: Bool, in kind: ChangeSection? = nil) {
        var folders = collapsedFolders
        for (section, tree) in trees where kind == nil || section == kind {
            for case .folder(let folder, _) in tree.nodes {
                if collapsed { folders.insert(folder.id) } else { folders.remove(folder.id) }
            }
        }
        guard folders != collapsedFolders else { return }
        collapsedFolders = folders
        reflattenTree()
        if collapsed { dropHiddenSelection(collapsedInto: nil) }
    }

    /// 点目录行：选中它（diff 区换成目录摘要）并折叠 / 展开（同 VS Code）。修饰键不起作用：目录不进多选。
    func clickFolder(_ folder: ChangeTreeFolder, repository: URL, client: GitClient) {
        context = (repository, client)
        setSelection([folder.id], cursor: folder.id, anchor: folder.id)
        toggleFolder(folder.id)
    }

    /// 回车：光标在目录行上时折叠 / 展开它。
    @discardableResult
    func toggleCursorFolder() -> Bool {
        guard let cursorID, ChangeTree.isFolderID(cursorID), rowIndex[cursorID] != nil else { return false }
        toggleFolder(cursorID)
        return true
    }

    /// ←：展开的目录折叠起来；已折叠的目录、文件行跳到所在目录。→：折叠的目录展开；已展开的跳到第一个子行。
    /// 返回是否处理了（文件行上按 → 不处理）。
    @discardableResult
    func moveHorizontally(left: Bool, repository: URL, client: GitClient) -> Bool {
        context = (repository, client)
        guard let cursorID, let index = rowIndex[cursorID] else { return false }
        let target: String?
        switch treeRows[index] {
        case .folder(let folder, let collapsed):
            if left {
                guard collapsed else {
                    setFolder(folder.id, collapsed: true)
                    return true
                }
                target = folder.parentID
            } else {
                guard !collapsed else {
                    setFolder(folder.id, collapsed: false)
                    return true
                }
                // 展开的目录下面至少有一个文件：下一行就是它的第一个子行。
                target = treeRows.indices.contains(index + 1) ? treeRows[index + 1].id : nil
            }
        case .file(let item, _):
            guard left else { return false }
            target = ancestors(of: item.id).first
        }
        guard let target, rowIndex[target] != nil else { return false }
        setSelection([target], cursor: target, anchor: target)
        scrollFollow(target)
        return true
    }

    /// 按可见分区重建目录树（分区内容或过滤变了时）并展开成行。
    private func rebuildTree() {
        var built: [ChangeSection: ChangeTree] = [:]
        for section in visibleSections {
            built[section.kind] = ChangeTree(section: section.kind, items: section.items)
        }
        trees = built
        reflattenTree()
    }

    /// 按折叠状态重新展开行（线性）。
    private func reflattenTree() {
        var rows: [ChangeTreeRow] = []
        var ranges: [ChangeSection: Range<Int>] = [:]
        for section in visibleSections {
            guard let tree = trees[section.kind] else { continue }
            let start = rows.count
            rows += tree.rows(collapsed: collapsedFolders)
            ranges[section.kind] = start..<rows.count
        }
        var index: [String: Int] = [:]
        index.reserveCapacity(rows.count)
        for (offset, row) in rows.enumerated() { index[row.id] = offset }
        rowIndex = index
        sectionRowRanges = ranges
        if rows != treeRows { treeRows = rows }
    }

    /// 让这些行看得见：展开它们所在的折叠目录。
    private func reveal(_ ids: some Sequence<String>) {
        var folders = collapsedFolders
        guard !folders.isEmpty else { return }
        for id in ids where rowIndex[id] == nil {
            for ancestor in ancestors(of: id) { folders.remove(ancestor) }
        }
        guard folders != collapsedFolders else { return }
        collapsedFolders = folders
        reflattenTree()
    }

    /// 折叠后：看不见的选中行移出选中；剩下的为空就选中把它们折起来的目录（同 Finder / VS Code）。
    private func dropHiddenSelection(collapsedInto folderID: String?) {
        let hidden = selectedIDs.filter { rowIndex[$0] == nil }
        let cursorHidden = cursorID.map { rowIndex[$0] == nil } ?? false
        guard !hidden.isEmpty || cursorHidden else { return }
        let hiddenRow = cursorHidden ? cursorID : hidden.first
        let fallback = folderID ?? hiddenRow.flatMap { id in ancestors(of: id).first { rowIndex[$0] != nil } }
        var ids = selectedIDs.subtracting(hidden)
        if ids.isEmpty, let fallback { ids = [fallback] }
        let cursor = cursorHidden ? (fallback ?? ids.first) : cursorID
        let anchor = anchorID.flatMap { rowIndex[$0] != nil ? $0 : nil } ?? cursor
        setSelection(ids, cursor: cursor, anchor: anchor)
    }

    /// 改选中：恰好一行时载入它的 diff（与原来是同一行则不重载），否则清空 diff 区（显示「已选 N 个文件」）。
    /// 目录行不进多选：选中多于一行时其中的目录行一律拿掉（⌘ 点击、⇧ 连选都经这里）。
    private func setSelection(_ ids: Set<String>, cursor: String?, anchor: String?) {
        let ids = ids.count > 1 ? ids.filter { !ChangeTree.isFolderID($0) } : ids
        let previousSingle = selectedID
        if ids != selectedIDs { selectedIDs = ids }
        if cursor != cursorID { cursorID = cursor }
        if anchor != anchorID { anchorID = anchor }
        guard let item = selectedItem else {
            if previousSingle != nil {
                diff.clear()
                diffSelection.clear()
            }
            return
        }
        guard item.id != previousSingle else { return }
        diffSelection.clear()
        if let context { loadDiff(for: item, repository: context.repository, client: context.client) }
    }

    // MARK: 过滤

    /// 过滤框的文字（界面直接绑定）。
    var filterText: String {
        get { filter.text }
        set { setFilter(ChangeFilter(text: newValue, options: filter.options)) }
    }

    func toggleFilterOption(_ option: ChangeFilterOption) {
        var options = filter.options
        if options.contains(option) { options.remove(option) } else { options.insert(option) }
        setFilter(ChangeFilter(text: filter.text, options: options))
    }

    /// Esc：清掉文字和全部选项。
    func clearFilter() {
        setFilter(ChangeFilter())
    }

    /// ⌘L：请过滤框获得焦点。
    func requestFilterFocus() {
        filterFocusRequest += 1
    }

    func setFilter(_ newFilter: ChangeFilter) {
        guard newFilter != filter else { return }
        let wasActive = filter.isActive
        filter = newFilter
        // 可见分区变了才重建树：开关过滤（`isActive` 变了）时 `visibleSections` 在 `sections` 与过滤结果之间换，
        // 即使 `filteredSections` 没变（比如原来什么都没匹配到）也得重建。
        if refilter() || wasActive != filter.isActive { rebuildTree() }
        reveal(selectedIDs)
        // 被滤掉的行移出选中：看不见的文件不该被批量操作带上。
        let visible = Set(rowIndex.keys)
        let ids = selectedIDs.intersection(visible)
        guard ids != selectedIDs else { return }
        let cursor = cursorID.flatMap { ids.contains($0) ? $0 : nil } ?? selectedItems.first { ids.contains($0.id) }?.id
        setSelection(ids, cursor: cursor, anchor: anchorID.flatMap { visible.contains($0) ? $0 : nil } ?? cursor)
    }

    /// 重算过滤后的分区；返回它是否变了。
    @discardableResult
    private func refilter() -> Bool {
        let filtered = filter.isActive ? filter.apply(to: sections) : []
        guard filtered != filteredSections else { return false }
        filteredSections = filtered
        return true
    }

    // MARK: 撤销上一次提交

    /// status 刷新后调用：HEAD 变了就重读它的提交（一次 `git log -1`），没变不读。
    func updateHead(oid: String?, repository: URL, client: GitClient) {
        guard oid != headOID else { return }
        headOID = oid
        headTask?.cancel()
        guard let oid else {
            if headCommit != nil { headCommit = nil }
            return
        }
        headTask = Task { [weak self] in
            let commit = try? await client.log(in: repository, limit: 1).first
            guard !Task.isCancelled, let self, self.headOID == oid else { return }
            let resolved = commit?.sha == oid ? commit : nil
            if resolved != self.headCommit { self.headCommit = resolved }
        }
    }

    /// 更改页底部「撤销上一次提交」能不能出现（纯函数）：HEAD 的提交已读到、在分支上、不是合并提交也不是
    /// 第一个提交，还没推到上游（没有上游 / 上游已删也算没推），没有进行中的 merge / rebase，也没在 amend。
    static func undoableCommit(head: GitCommit?, branch: GitBranchStatus?, operation: GitOperationState?,
                               amending: Bool) -> GitCommit? {
        guard let head, let branch, head.sha == branch.oid, case .branch = branch.head,
              !head.isMerge, !head.isRoot, operation == nil, !amending else { return nil }
        if branch.upstream != nil, let aheadBehind = branch.aheadBehind, aheadBehind.ahead == 0 { return nil }
        return head
    }

    func reset() {
        appliedEntries = nil
        sections = []
        filteredSections = []
        trees = [:]
        treeRows = []
        rowIndex = [:]
        sectionRowRanges = [:]
        collapsedFolders = []
        conflictProgress = [:]
        selectedIDs = []
        cursorID = nil
        anchorID = nil
        headTask?.cancel()
        headOID = nil
        headCommit = nil
        diff.clear()
        diffSelection.clear()
        draft.reset()
    }

    private func loadDiff(for item: ChangeItem, repository: URL, client: GitClient) {
        diff.load(item.diffRequest(repository: repository), client: client)
    }
}

/// 提交编辑区的草稿：标题、正文、共同作者、是否 amend，以及只对这一次提交生效的选项（跳过钩子、允许空提交）。
///
/// 每次编辑都回调 `onEdit`（`CommitDraftStore` 接上后按仓库持久化，见 `CommitDraftStore.attach`）。
@Observable
final class CommitDraft {
    var summary = "" { didSet { edited() } }
    var body = "" { didSet { edited() } }
    var coAuthors: [GitCoAuthor] = [] { didSet { edited() } }
    var amend = false
    /// 本次提交跳过 pre-commit / commit-msg 钩子（`git commit --no-verify`）。只对这一份草稿，提交成功后随
    /// `reset()` 复位，不持久化：钩子是仓库的约定，不该一次勾选就一直绕过。
    var skipHooks = false
    /// 本次允许空提交（`git commit --allow-empty`）：没有暂存的改动也能提交。同上，提交成功后复位。
    var allowEmpty = false
    /// 共同作者输入行是否展开。
    var showsCoAuthors = false
    /// 内容是勾选 amend 时从 HEAD 读来的（取消 amend 时清掉）。
    var loadedFromHead = false { didSet { edited() } }
    /// 内容是合并停下时从 `MERGE_MSG` 读来的（合并结束后清掉）。
    var loadedFromMerge = false { didSet { edited() } }

    /// 编辑回调（持久化用）。`restore` 期间不回调。
    @ObservationIgnored var onEdit: ((CommitDraft) -> Void)?
    @ObservationIgnored private var restoring = false

    var isEmpty: Bool {
        summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && body.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && coAuthors.isEmpty
    }

    /// 要持久化的内容：空草稿、从 HEAD / `MERGE_MSG` 读来的说明都是 `nil`（下次会重新读到）。
    var persistableSnapshot: CommitDraftStore.Snapshot? {
        guard !isEmpty, !loadedFromHead, !loadedFromMerge else { return nil }
        return CommitDraftStore.Snapshot(summary: summary, body: body, coAuthors: coAuthors)
    }

    /// 恢复保存的草稿（不触发 `onEdit`）。
    func restore(_ snapshot: CommitDraftStore.Snapshot) {
        restoring = true
        defer { restoring = false }
        summary = snapshot.summary
        body = snapshot.body
        coAuthors = snapshot.gitCoAuthors
        showsCoAuthors = !coAuthors.isEmpty
    }

    /// AI 生成（编辑区「生成」、助手回填）的说明：算作用户的草稿——可继续编辑，按仓库持久化。
    /// 先清掉「从 HEAD / MERGE_MSG 读来」的标记，否则 `persistableSnapshot` 会把它当成可重读的内容不存。
    func fillGenerated(summary: String, body: String) {
        loadedFromHead = false
        loadedFromMerge = false
        self.summary = summary
        self.body = body
    }

    /// 清空草稿。`keepingCommitOptions` 时保留「跳过钩子 / 允许空提交」（只是换掉说明，比如取消 amend 时
    /// 清掉从 HEAD 读来的内容；提交成功、中止合并等收尾时一并复位）。
    func reset(keepingCommitOptions: Bool = false) {
        summary = ""
        body = ""
        coAuthors = []
        amend = false
        if !keepingCommitOptions {
            skipHooks = false
            allowEmpty = false
        }
        showsCoAuthors = false
        loadedFromHead = false
        loadedFromMerge = false
    }

    private func edited() {
        guard !restoring else { return }
        onEdit?(self)
    }
}
