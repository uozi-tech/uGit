import Foundation
import GitKit
import Testing
@testable import uGit

/// 「储藏改动」弹窗的草稿（纯值）：候选文件怎么从更改页的分区来、勾选与两个选项怎么变成交给 git 的请求。
@Suite("储藏改动弹窗的草稿")
struct StashDraftTests {
    /// 已暂存 staged.txt、重命名 new.txt（自 old.txt）；part.txt 暂存后又改过（两个分区都有）；未暂存 work.txt；
    /// 未跟踪 a.txt、dir/b.txt；冲突 clash.txt。
    static let entries = [
        GitStatusEntry(kind: .untracked, path: "a.txt", index: .untracked, worktree: .untracked),
        GitStatusEntry(kind: .untracked, path: "dir/b.txt", index: .untracked, worktree: .untracked),
        GitStatusEntry(kind: .ordinary, path: "work.txt", index: .unmodified, worktree: .modified),
        GitStatusEntry(kind: .ordinary, path: "part.txt", index: .modified, worktree: .modified),
        GitStatusEntry(kind: .ordinary, path: "staged.txt", index: .added, worktree: .unmodified),
        GitStatusEntry(kind: .renamed(similarity: 100), path: "new.txt", originalPath: "old.txt", index: .renamed, worktree: .unmodified),
        GitStatusEntry(kind: .unmerged(.bothModified), path: "clash.txt", index: .updatedButUnmerged, worktree: .updatedButUnmerged),
    ]

    static func sections(_ entries: [GitStatusEntry] = entries) -> [ChangesModel.Section] {
        ChangesModel.sections(for: entries)
    }

    static func item(_ path: String, in section: ChangeSection) throws -> ChangeItem {
        try #require(sections().first { $0.kind == section }?.items.first { $0.path == path })
    }

    @Test("候选文件：按更改页的顺序（已暂存 → 未暂存 → 未跟踪），同一路径只一行，冲突文件不在里面")
    func candidates() throws {
        let files = StashDraft.candidates(in: Self.sections())
        #expect(files.map(\.path) == ["new.txt", "part.txt", "staged.txt", "work.txt", "dir/b.txt", "a.txt"], "更改页是目录树：同层目录在前")
        let part = try #require(files.first { $0.path == "part.txt" })
        #expect(part.isStaged && !part.isUntracked, "暂存后又改过的文件只占一行，记着它有已暂存的改动")
        #expect(files.first { $0.path == "new.txt" }?.originalPath == "old.txt")
        #expect(files.first { $0.path == "new.txt" }?.code == "R")
        #expect(files.filter(\.isUntracked).map(\.path) == ["dir/b.txt", "a.txt"])
        #expect(files.first { $0.path == "work.txt" }?.isStaged == false)
        #expect(!files.contains { $0.path == "clash.txt" })
    }

    @Test("默认全选：不带路径储藏全部改动，含未跟踪；说明去掉首尾空白，空说明不传")
    func everythingByDefault() throws {
        var draft = StashDraft(sections: Self.sections())
        #expect(draft.coverage == .all && draft.selectsEverything)
        #expect(draft.selectedFiles.count == 6 && draft.untrackedCount == 2)
        var request = try #require(draft.request)
        #expect(request == StashRequest(message: nil, paths: [], includeUntracked: true, keepIndex: false, fileCount: 6))
        #expect(request.isEverything)

        draft.message = "  重构到一半\n"
        request = try #require(draft.request)
        #expect(request.message == "重构到一半")
        draft.message = "   "
        #expect(try #require(draft.request).message == nil)
    }

    @Test("从更改页的选中进来：只勾选中的；请求带路径（重命名带原路径、去重），冲突行不算")
    func preselected() throws {
        let picked = [try Self.item("new.txt", in: .staged), try Self.item("part.txt", in: .staged),
                      try Self.item("part.txt", in: .unstaged), try Self.item("a.txt", in: .untracked),
                      try Self.item("clash.txt", in: .conflicted)]
        let draft = StashDraft(sections: Self.sections(), preselected: picked)
        #expect(draft.selectedFiles.map(\.path) == ["new.txt", "part.txt", "a.txt"])
        #expect(draft.coverage == .some)
        #expect(draft.visibleFiles.count == 6, "没选中的文件也列出来，可以再勾")
        let request = try #require(draft.request)
        #expect(request.paths == ["old.txt", "new.txt", "part.txt", "a.txt"])
        #expect(request.includeUntracked && !request.keepIndex && request.fileCount == 3)

        // 选中里没有未跟踪文件：不带 --include-untracked。
        let tracked = StashDraft(sections: Self.sections(), preselected: [try Self.item("work.txt", in: .unstaged)])
        #expect(try #require(tracked.request) == StashRequest(message: nil, paths: ["work.txt"], includeUntracked: false,
                                                               keepIndex: false, fileCount: 1))

        // 只选了冲突文件：一个能储藏的都没有。
        let none = StashDraft(sections: Self.sections(), preselected: [try Self.item("clash.txt", in: .conflicted)])
        #expect(none.coverage == .none && none.request == nil)
    }

    @Test("勾选 / 全选：去掉一个文件就变成按路径储藏；表头勾选框全选 ↔ 全不选")
    func toggling() throws {
        var draft = StashDraft(sections: Self.sections())
        draft.toggle("work.txt")
        #expect(!draft.isChecked("work.txt") && draft.coverage == .some)
        #expect(try #require(draft.request).paths == ["old.txt", "new.txt", "part.txt", "staged.txt", "dir/b.txt", "a.txt"])

        draft.toggleAll()
        #expect(draft.coverage == .all && draft.request?.paths == [])
        draft.toggleAll()
        #expect(draft.coverage == .none && draft.selectedFiles.isEmpty)
        #expect(draft.request == nil, "一个都没勾时不能储藏")
        draft.toggle("a.txt")
        #expect(try #require(draft.request) == StashRequest(message: nil, paths: ["a.txt"], includeUntracked: true,
                                                             keepIndex: false, fileCount: 1))
    }

    @Test("不含未跟踪的文件：未跟踪的从列表里拿掉；其余全选时仍是不带路径的储藏（不带 --include-untracked）")
    func withoutUntracked() throws {
        var draft = StashDraft(sections: Self.sections())
        draft.includeUntracked = false
        #expect(draft.visibleFiles.map(\.path) == ["new.txt", "part.txt", "staged.txt", "work.txt"])
        #expect(draft.coverage == .all)
        #expect(try #require(draft.request) == StashRequest(message: nil, paths: [], includeUntracked: false,
                                                             keepIndex: false, fileCount: 4))
        // 重新包含：原来的勾选还在。
        draft.includeUntracked = true
        #expect(draft.selectedFiles.count == 6 && draft.coverage == .all)

        // 只有未跟踪文件的工作区关掉这个选项：没东西可储藏。
        var onlyUntracked = StashDraft(sections: Self.sections(Array(Self.entries.prefix(2))))
        onlyUntracked.includeUntracked = false
        #expect(onlyUntracked.visibleFiles.isEmpty && onlyUntracked.coverage == .none && onlyUntracked.request == nil)
    }

    @Test("保留已暂存的改动：只在储藏全部、且有已暂存的改动时生效；按路径储藏时请求里不带")
    func keepIndex() throws {
        var draft = StashDraft(sections: Self.sections())
        #expect(draft.canKeepIndex)
        draft.keepIndex = true
        #expect(try #require(draft.request).keepIndex)

        // 去掉一个文件 → 按路径储藏：git 的 --keep-index + pathspec 不可靠，不带。
        draft.toggle("a.txt")
        #expect(!draft.canKeepIndex)
        #expect(try #require(draft.request).keepIndex == false)
        // 勾回来：选择还记着。
        draft.toggle("a.txt")
        #expect(try #require(draft.request).keepIndex)

        // 没有已暂存的改动：选项没有意义。
        var unstagedOnly = StashDraft(sections: Self.sections(Array(Self.entries.prefix(3))))
        unstagedOnly.keepIndex = true
        #expect(!unstagedOnly.canKeepIndex)
        #expect(try #require(unstagedOnly.request).keepIndex == false)
    }

    @Test("确认按钮的文案跟着勾选走")
    func confirmTitle() throws {
        var draft = StashDraft(sections: Self.sections())
        #expect(StashComposerDialog.confirmTitle(for: draft.request) == "储藏全部改动")
        draft.toggle("a.txt")
        #expect(StashComposerDialog.confirmTitle(for: draft.request) == "储藏 5 个文件")
        draft.toggleAll()
        draft.toggleAll()
        #expect(StashComposerDialog.confirmTitle(for: draft.request) == "储藏")
    }

    @Test("没有本地改动的建议卡片：当前分支有储藏时在远端卡片之后、编辑器之前给「查看储藏」")
    func viewStashSuggestion() {
        var context = NoChangesContext(branch: "main", hasCommits: true, hasRemotes: true, syncAction: .push(ahead: 1),
                                       remote: "origin", editorName: "Zed")
        #expect(!context.suggestions.contains { $0.id == "view-stash" })
        context.stash = .init(count: 2, message: "重构到一半")
        #expect(context.suggestions.map(\.id) == ["push", "view-stash", "open-in-editor", "reveal-in-finder"])
        let card = context.suggestions[1]
        #expect(card == .viewStash(count: 2, message: "重构到一半"))
        #expect(!card.isPrimary && !card.needsIdleRepository)
        #expect(card.title == "当前分支有 2 个储藏的改动")
        #expect(card.detail?.contains("重构到一半") == true)
        #expect(card.menuHint.shortcut == "⌘4")
        #expect(NoChangesSuggestion.viewStash(count: 1, message: "x").title == "当前分支有储藏的改动")
    }
}
