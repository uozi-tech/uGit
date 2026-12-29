import AppKit
import Foundation
import Testing
import GitKit
@testable import uGit

/// 更改列表的多选、过滤与「撤销上一次提交」的出现条件（纯逻辑，不跑 git；diff 载入落空不影响断言）。
@Suite("更改列表：多选 / 过滤 / 撤销上一次提交")
struct ChangesSelectionTests {
    private static let root = FileManager.default.temporaryDirectory.appendingPathComponent("ugit-selection-\(UUID().uuidString)")
    private static let client = GitClient()

    /// 未跟踪 a、b、c，未暂存 d.txt（修改）、e.txt（删除），已暂存 F.swift（新增）、g.txt（重命名自 old.txt）。
    static let entries = [
        GitStatusEntry(kind: .untracked, path: "a.txt", index: .untracked, worktree: .untracked),
        GitStatusEntry(kind: .untracked, path: "b.txt", index: .untracked, worktree: .untracked),
        GitStatusEntry(kind: .untracked, path: "src/c.txt", index: .untracked, worktree: .untracked),
        GitStatusEntry(kind: .ordinary, path: "d.txt", index: .unmodified, worktree: .modified),
        GitStatusEntry(kind: .ordinary, path: "e.txt", index: .unmodified, worktree: .deleted),
        GitStatusEntry(kind: .ordinary, path: "Src/F.swift", index: .added, worktree: .unmodified),
        GitStatusEntry(kind: .renamed(similarity: 100), path: "g.txt", originalPath: "old.txt", index: .renamed, worktree: .unmodified),
    ]

    static func makeModel(_ entries: [GitStatusEntry] = entries) -> ChangesModel {
        let model = ChangesModel()
        model.update(entries: entries, repository: root, client: client)
        return model
    }

    static func item(_ model: ChangesModel, _ path: String) throws -> ChangeItem {
        try #require(model.sections.flatMap(\.items).first { $0.path == path })
    }

    static func paths(_ model: ChangesModel) -> [String] { model.selectedItems.map(\.path) }

    // MARK: 多选

    @Test("单击只选一行；⌘ 点击增减；⇧ 点击从锚点连成一段（跨分区，按列表顺序）")
    func clickSelection() throws {
        let model = Self.makeModel()
        model.click(try Self.item(model, "a.txt"), .plain, repository: Self.root, client: Self.client)
        #expect(model.selectedItem?.path == "a.txt")

        model.click(try Self.item(model, "src/c.txt"), .toggle, repository: Self.root, client: Self.client)
        #expect(Self.paths(model) == ["src/c.txt", "a.txt"], "按列表（目录树）顺序：src/ 目录在根文件前")
        #expect(model.selectedItem == nil, "多选时没有单个选中项，diff 区显示摘要")
        if case .idle = model.diff.state {} else { Issue.record("多选时 diff 区应清空：\(model.diff.state)") }

        // ⌘ 再点一次：移出；只剩一行时它就是单选项。
        model.click(try Self.item(model, "src/c.txt"), .toggle, repository: Self.root, client: Self.client)
        #expect(model.selectedItem?.path == "a.txt")

        // ⇧：锚点是最近一次 ⌘ 点击的 c；从 c 连到已暂存分区的 F（列表是目录树：已暂存 Src/F、g → 未暂存 → 未跟踪 src/c、a、b；目录行不进连选）。
        model.click(try Self.item(model, "Src/F.swift"), .extend, repository: Self.root, client: Self.client)
        #expect(Self.paths(model) == ["Src/F.swift", "g.txt", "d.txt", "e.txt", "src/c.txt"])
        // 换个终点：替换原来那段，锚点不动。
        model.click(try Self.item(model, "e.txt"), .extend, repository: Self.root, client: Self.client)
        #expect(Self.paths(model) == ["e.txt", "src/c.txt"])

        model.click(try Self.item(model, "d.txt"), .plain, repository: Self.root, client: Self.client)
        #expect(Self.paths(model) == ["d.txt"])
    }

    @Test("⌘A 全选可见行；⇧↓ / ⇧↑ 从锚点扩选，普通 ↓ 回到单选")
    func keyboardSelection() throws {
        let model = Self.makeModel()
        model.selectAll(repository: Self.root, client: Self.client)
        #expect(model.selectedIDs.count == 7)

        model.click(try Self.item(model, "d.txt"), .plain, repository: Self.root, client: Self.client)
        model.moveSelection(by: 1, extend: true, repository: Self.root, client: Self.client)
        model.moveSelection(by: 1, extend: true, repository: Self.root, client: Self.client)
        #expect(Self.paths(model) == ["d.txt", "e.txt", "src/c.txt"], "⇧↓ 跳过目录行 src/")
        #expect(model.keyboardScrollTarget?.id == (try Self.item(model, "src/c.txt")).id, "键盘扩选也滚动跟随光标")
        model.moveSelection(by: -1, extend: true, repository: Self.root, client: Self.client)
        #expect(Self.paths(model) == ["d.txt", "e.txt"])

        model.moveSelection(by: 1, repository: Self.root, client: Self.client)
        #expect(model.selectedFolder?.path == "src", "普通 ↓ 也走到目录行上：选中目录、diff 区没有单文件")
        #expect(model.selectedItem == nil)
        model.moveSelection(by: 1, repository: Self.root, client: Self.client)
        #expect(model.selectedItem?.path == "src/c.txt")
    }

    @Test("刷新：多选里还在的留着，换了分区的跟着走；全都消失落到下一项")
    func selectionSurvivesRefresh() throws {
        let model = Self.makeModel()
        model.click(try Self.item(model, "a.txt"), .plain, repository: Self.root, client: Self.client)
        model.click(try Self.item(model, "b.txt"), .toggle, repository: Self.root, client: Self.client)

        // a、b 被暂存：换到已暂存分区，选中跟着走。
        var entries = Self.entries.filter { $0.path != "a.txt" && $0.path != "b.txt" }
        entries.append(GitStatusEntry(kind: .ordinary, path: "a.txt", index: .added, worktree: .unmodified))
        entries.append(GitStatusEntry(kind: .ordinary, path: "b.txt", index: .added, worktree: .unmodified))
        model.update(entries: entries, repository: Self.root, client: Self.client)
        #expect(model.selectedItems.map(\.id) == ["\(ChangeSection.staged.rawValue):a.txt", "\(ChangeSection.staged.rawValue):b.txt"])

        // 再选未暂存的 d、e，然后两个都被丢弃：落到同分区下一项——分区没了就清空。
        model.click(try Self.item(model, "d.txt"), .plain, repository: Self.root, client: Self.client)
        model.click(try Self.item(model, "e.txt"), .toggle, repository: Self.root, client: Self.client)
        model.update(entries: entries.filter { $0.path != "d.txt" && $0.path != "e.txt" }, repository: Self.root, client: Self.client)
        #expect(model.selectedIDs.isEmpty)
    }

    @Test("点击修饰键：⌘ 增减、⇧ 连选，同时按住按 ⌘")
    func clickModifiers() {
        #expect(ChangeClick(modifiers: []) == .plain)
        #expect(ChangeClick(modifiers: .command) == .toggle)
        #expect(ChangeClick(modifiers: .shift) == .extend)
        #expect(ChangeClick(modifiers: [.command, .shift]) == .toggle)
        #expect(ChangeClick(modifiers: [.option, .capsLock]) == .plain)
    }

    @Test("储藏所选：带上重命名的原路径、去重、跳过冲突")
    func stashPaths() throws {
        let model = Self.makeModel()
        let conflict = ChangeItem(section: .conflicted, entry: GitStatusEntry(kind: .unmerged(.bothModified), path: "x.txt",
                                                                               index: .updatedButUnmerged, worktree: .updatedButUnmerged))
        let items = [try Self.item(model, "g.txt"), try Self.item(model, "a.txt"), try Self.item(model, "a.txt"), conflict]
        // 储藏走「储藏改动」弹窗的草稿：预先只勾选中的文件，路径按列表顺序（已暂存 → 未暂存 → 未跟踪）。
        let draft = StashDraft(sections: model.sections, preselected: items)
        #expect(draft.request?.paths == ["old.txt", "g.txt", "a.txt"])
        #expect(draft.request?.fileCount == 2)
    }

    // MARK: 过滤

    @Test("过滤：路径子串不分大小写；分区选项取并集；类型选项与分区选项取交集")
    func filterMatching() throws {
        let sections = ChangesModel.sections(for: Self.entries)
        func visible(_ filter: ChangeFilter) -> [String] { filter.apply(to: sections).flatMap(\.items).map(\.path) }

        #expect(!ChangeFilter().isActive)
        #expect(!ChangeFilter(text: "  ").isActive)
        #expect(visible(ChangeFilter(text: "SRC/")) == ["Src/F.swift", "src/c.txt"])
        #expect(visible(ChangeFilter(options: [.untracked])) == ["src/c.txt", "a.txt", "b.txt"])
        #expect(visible(ChangeFilter(options: [.staged, .unstaged])) == ["Src/F.swift", "g.txt", "d.txt", "e.txt"])
        // 新增 = A 与未跟踪；修改含重命名；删除只看 D。
        #expect(visible(ChangeFilter(options: [.added])) == ["Src/F.swift", "src/c.txt", "a.txt", "b.txt"])
        #expect(visible(ChangeFilter(options: [.modified])) == ["g.txt", "d.txt"])
        #expect(visible(ChangeFilter(options: [.deleted])) == ["e.txt"])
        #expect(visible(ChangeFilter(text: "z", options: [.added, .staged])) == [])
        #expect(visible(ChangeFilter(text: "f", options: [.added, .staged])) == ["Src/F.swift"])
        // 没有匹配项的分区整个去掉（分区计数反映过滤）。
        #expect(ChangeFilter(options: [.deleted]).apply(to: sections).map(\.kind) == [.unstaged])
        #expect(ChangeFilter(options: [.conflicted]).apply(to: sections).isEmpty)
    }

    @Test("过滤改变可见行：⌘A / ↓ 只走可见行；被滤掉的行移出选中；清除后全部回来")
    func filterRestrictsSelection() throws {
        let model = Self.makeModel()
        model.selectAll(repository: Self.root, client: Self.client)
        model.filterText = "TXT"
        #expect(model.visibleCount == 6)
        #expect(model.totalCount == 7)
        #expect(!model.selectedItems.contains { $0.path == "Src/F.swift" })
        #expect(model.selectedIDs.count == 6)

        model.toggleFilterOption(.untracked)
        #expect(model.visibleSections.map(\.kind) == [.untracked])
        #expect(Self.paths(model) == ["src/c.txt", "a.txt", "b.txt"])

        // 只剩一行可见：它成了单选项（diff 区显示它）。
        model.filterText = "b."
        #expect(model.selectedItem?.path == "b.txt")

        model.clearFilter()
        #expect(!model.filter.isActive)
        #expect(model.visibleCount == 7)
        #expect(model.selectedItem?.path == "b.txt")

        model.requestFilterFocus()
        #expect(model.filterFocusRequest == 1)
    }

    @Test("过滤什么都没匹配到再清除：树按全部分区重建（过滤后的分区前后都是空，可见分区仍变了）")
    func clearingEmptyFilterRebuildsTree() {
        let model = Self.makeModel()
        let rows = model.treeRows
        model.filterText = "不存在的文件"
        #expect(model.visibleSections.isEmpty && model.treeRows.isEmpty)
        model.clearFilter()
        #expect(model.treeRows == rows)
        // 反过来：从没在过滤直接切到什么都不匹配。
        model.toggleFilterOption(.conflicted)
        #expect(model.treeRows.isEmpty)
    }

    @Test("status 条目没变的刷新：分区不重算，但仍按原样保留选中")
    func unchangedEntriesKeepSections() throws {
        let model = Self.makeModel()
        model.click(try Self.item(model, "d.txt"), .plain, repository: Self.root, client: Self.client)
        let sections = model.sections
        model.update(entries: Self.entries, repository: Self.root, client: Self.client)
        #expect(model.sections == sections)
        #expect(model.selectedItem?.path == "d.txt")
        // 重置后再给同一批条目：要重新分区（不能沿用重置前的缓存）。
        model.reset()
        model.update(entries: Self.entries, repository: Self.root, client: Self.client)
        #expect(model.sections == sections)
    }

    @Test("没在过滤时 visibleSections 就是 sections（不另存一份，刷新不多算）")
    func unfilteredSharesSections() {
        let model = Self.makeModel()
        #expect(model.visibleSections == model.sections)
    }

    // MARK: 撤销上一次提交

    static func commit(_ sha: String = "head", parents: [String] = ["parent"]) -> GitCommit {
        let signature = GitSignature(name: "t", email: "t@t", date: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        return GitCommit(sha: sha, parents: parents, author: signature, committer: signature, refs: [], subject: "标题", body: "正文")
    }

    @Test("「撤销上一次提交」只在 HEAD 没推到上游、不是合并 / 第一个提交、没有进行中操作、没在 amend 时出现")
    func undoVisibility() {
        let head = Self.commit()
        func branch(upstream: String? = nil, ahead: Int? = nil, oid: String = "head", detached: Bool = false) -> GitBranchStatus {
            GitBranchStatus(oid: oid, head: detached ? .detached : .branch("main"), upstream: upstream,
                            aheadBehind: ahead.map { .init(ahead: $0, behind: 0) })
        }
        func visible(_ status: GitBranchStatus?, commit: GitCommit? = head, operation: GitOperationState? = nil, amending: Bool = false) -> Bool {
            ChangesModel.undoableCommit(head: commit, branch: status, operation: operation, amending: amending) != nil
        }
        #expect(visible(branch()), "没有上游：算没推")
        #expect(visible(branch(upstream: "origin/main", ahead: 1)), "领先上游：HEAD 没推")
        #expect(visible(branch(upstream: "origin/main", ahead: nil)), "上游已删（gone）：算没推")
        #expect(!visible(branch(upstream: "origin/main", ahead: 0)), "已推送")
        #expect(!visible(branch(), commit: Self.commit(parents: ["p1", "p2"])), "合并提交")
        #expect(!visible(branch(), commit: Self.commit(parents: [])), "第一个提交")
        #expect(!visible(branch(), commit: nil), "HEAD 还没读到")
        #expect(!visible(branch(oid: "other")), "读到的提交已经不是 HEAD")
        #expect(!visible(branch(detached: true)), "分离头指针")
        #expect(!visible(branch(), operation: .rebase(GitRebaseInfo(branch: "main", onto: nil, step: 1, total: 2))), "变基进行中")
        #expect(!visible(branch(), amending: true), "正在修改上一次提交")
    }

    @Test("撤销后填回的说明：标题 + 正文")
    func undoneMessage() {
        #expect(RepositoryModel.fullMessage(of: Self.commit()) == "标题\n\n正文")
        let bare = GitCommit(sha: "x", parents: ["p"], author: Self.commit().author, committer: Self.commit().author, refs: [], subject: "只有标题", body: "")
        #expect(RepositoryModel.fullMessage(of: bare) == "只有标题")
    }

    // MARK: 提交区

    @Test("标题长度软提示：72 字以内没有，超过才提示（按字符数）")
    func summaryLengthHint() {
        #expect(CommitEditorHints.summaryLengthHint(String(repeating: "字", count: 72)) == nil)
        #expect(CommitEditorHints.summaryLengthHint(String(repeating: "a", count: 73))?.contains("73") == true)
    }

    @Test("大文件检查：只列出超过阈值的普通文件，按大小降序")
    func largeFiles() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ugit-large-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try Data(count: 10).write(to: directory.appendingPathComponent("small.bin"))
        try Data(count: 300).write(to: directory.appendingPathComponent("big.bin"))
        try Data(count: 200).write(to: directory.appendingPathComponent("mid.bin"))
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("dir"), withIntermediateDirectories: true)
        let large = await RepositoryModel.largeFiles(["small.bin", "mid.bin", "big.bin", "dir", "missing.bin"], root: directory, threshold: 100)
        #expect(large.map(\.path) == ["big.bin", "mid.bin"])
        #expect(large.map(\.size) == [300, 200])
    }
}
