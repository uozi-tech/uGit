import AppKit
import GitKit
import SwiftUI
@testable import uGit

/// 更改页（文件列表 / 提交框 / 右栏）与 Diff 区。
extension UICatalog {
    static let changesSrc = "uGit/UI/Changes/ChangesView.swift"
    static let commitEditorSrc = "uGit/UI/Changes/CommitEditor.swift"
    static let diffSrc = "uGit/UI/Diff/DiffContentView.swift"

    @MainActor static var changes: [UICatalogEntry] {
        [
            shell("更改/列表/未选文件", source: changesSrc, symbol: "ChangesListColumn", note: "三处未暂存改动"),
            shell("更改/列表/过滤命中", source: changesSrc, symbol: "ChangesFilterBar",
                  setup: { $0.repository.changes.filterText = "Note" }),
            shell("更改/列表/过滤后为空", source: changesSrc, symbol: "ChangesListColumn",
                  setup: { $0.repository.changes.filterText = "zzz-不存在" }),
            shell("更改/列表/多选", source: changesSrc, symbol: "MultiSelectionSummary", setup: { s in
                let repository = s.repository
                repository.changes.selectAll(repository: repository.root, client: repository.client)
            }),
            shell("更改/冲突/合并中", source: changesSrc, symbol: "ConflictPanel",
                  note: "README 冲突 + CHANGELOG 已暂存 + 一处未暂存", scenario: .merge,
                  setup: { await selectChange("README.md", in: .conflicted, $0) }),
            shell("更改/冲突/变基中", source: changesSrc, symbol: "ConflictPanel", note: "ours / theirs 换成变基文案",
                  scenario: .rebase, setup: { await selectChange("README.md", in: .conflicted, $0) }),
            shell("更改/无改动/有上游", source: "uGit/UI/Changes/NoChangesView.swift", symbol: "NoChangesView",
                  note: "当前分支有两条储藏：顶部是储藏条", scenario: .clean),
            shell("更改/无改动/分离头指针", source: "uGit/UI/Changes/NoChangesView.swift", symbol: "NoChangesView",
                  scenario: .detached),
            shell("更改/新仓库无提交", source: changesSrc, symbol: "ChangesView", scenario: .empty,
                  setup: { await selectChange("README.md", $0) }),
            shell("更改/提交框/有草稿", .component, source: commitEditorSrc, symbol: "CommitEditor", setup: { s in
                let draft = s.repository.changes.draft
                draft.summary = "feat(store): 置顶优先，按更新时间排序"
                draft.body = "NoteStore 新增 sorted：先比 isPinned，再按 updatedAt 倒序。"
            }),
            shell("更改/提交框/⚙ 选项菜单", .menu, source: commitEditorSrc, symbol: "optionsDropdown",
                  after: { _, host in await UICatalogInteract.click("提交选项", in: host, exact: true) }),
            shell("更改/列表/过滤选项菜单", .menu, source: changesSrc, symbol: "optionItems",
                  after: { _, host in await UICatalogInteract.click("过滤选项", in: host, exact: true) }),
        ]
    }

    @MainActor static var diff: [UICatalogEntry] {
        [
            shell("Diff/统一", .panel, source: "uGit/UI/Diff/DiffDocumentView.swift", symbol: "DiffDocumentView",
                  setup: { await selectChange("NoteStore.swift", $0) }),
            shell("Diff/并排", .panel, source: "uGit/UI/Diff/DiffDocumentView.swift", symbol: "drawSplit",
                  setup: { s in
                      DiffPreferences.shared.viewMode = .split
                      await selectChange("NoteStore.swift", s)
                  }),
            shell("Diff/新增文件", .panel, source: diffSrc, symbol: "DiffContentView", note: "未跟踪文件，不可展开上下文",
                  scenario: .empty, setup: { await selectChange("README.md", $0) }),
            shell("Diff/合并进行中", .panel, source: diffSrc, symbol: "DiffContentView", note: "合并停在冲突时的未暂存文件",
                  scenario: .merge,
                  setup: { await selectChange("Note.swift", in: .unstaged, $0) }),
            shell("Diff/空白下拉", .menu, source: diffSrc, symbol: "whitespaceMenu",
                  setup: { await selectChange("NoteStore.swift", $0) },
                  after: { _, host in await UICatalogInteract.click("空白", in: host) }),
        ]
    }
}
