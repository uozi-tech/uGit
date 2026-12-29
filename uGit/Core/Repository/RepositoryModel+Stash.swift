import Foundation
import GitKit

/// 储藏的入口：所有地方（更改页的列表菜单 / 行菜单 / 多选、储藏页顶部、「分支 ▸ 储藏改动…」⇧⌘S）都开同一个
/// 「储藏改动」弹窗（`RepositoryDialog.stash`），由它决定说明、储藏哪些文件、带不带未跟踪、留不留暂存区。
/// 更改页底部的「已储藏的改动」条与「没有本地改动」的卡片按 `currentBranchStashes` 显示。
/// 应用 / 恢复 / 删除在 `+Operations`。
extension RepositoryModel {
    // MARK: - 当前分支的储藏

    /// 在当前分支上做的储藏（新的在前）。分离头指针时是那些没有分支名的。
    /// 更改页只提示这些：别的分支上的储藏留在储藏页，不在这里打扰。
    var currentBranchStashes: [GitStashEntry] {
        guard status != nil else { return [] }
        let branch = currentBranchName
        return stashes.filter { $0.branch == branch }
    }

    /// 切到储藏页并选中这个储藏（预览文件与 diff，那里可以应用 / 恢复 / 删除）。
    func showStash(_ entry: GitStashEntry) {
        stashPage.select(entry, repository: root, client: client)
        onRequestSection?(.stashes)
    }

    /// 恢复当前分支最近的那个储藏（应用并删除；冲突时储藏保留）。
    func restoreLatestStash() {
        guard let entry = currentBranchStashes.first else {
            onNotice?(String(localized: "当前分支没有储藏"), .info)
            return
        }
        applyStash(entry, pop: true)
    }

    // MARK: - 储藏改动

    /// 工作区里能储藏的文件数（按路径去重，不含冲突文件）。
    var stashableFileCount: Int {
        StashDraft.candidates(in: changes.sections).count
    }

    /// 有未解决的冲突：git 拒绝储藏（带不带路径都一样），入口置灰并说明原因。
    var hasUnresolvedConflicts: Bool {
        changes.sections.contains { $0.kind == .conflicted && !$0.items.isEmpty }
    }

    /// 打开「储藏改动」弹窗。
    /// - Parameter items: 从更改页的某一行 / 多选进来时只预先勾选这些文件；`nil` = 全部改动。
    func presentStashComposer(preselecting items: [ChangeItem]? = nil) {
        guard status != nil else { return }
        // 弹窗已经开着（连按 ⇧⌘S）：不换一份新草稿，免得冲掉正在写的说明。
        if case .stash = dialog { return }
        guard !hasUnresolvedConflicts else {
            onNotice?(String(localized: "有未解决的冲突，请先在「更改」页解决后再储藏"), .warning)
            return
        }
        let draft = StashDraft(sections: changes.sections, preselected: items)
        guard !draft.files.isEmpty else {
            onNotice?(String(localized: "没有可储藏的改动"), .info)
            return
        }
        dialog = .stash(draft)
    }

    /// 按弹窗的选择储藏。
    func stash(_ request: StashRequest) {
        perform(String(localized: "正在储藏…"), failureTitle: String(localized: "储藏失败")) { [weak self, client, root] in
            let sha = try await client.stashPush(message: request.message, includeUntracked: request.includeUntracked,
                                                 keepIndex: request.keepIndex, paths: request.paths, in: root)
            guard let sha, let self else {
                self?.onNotice?(String(localized: "没有可储藏的改动"), .info)
                return
            }
            // 储藏页选中刚建的这个：切过去（或本来就在储藏页）直接看到它的内容。列表随后的刷新里会有它。
            self.stashPage.select(GitStashEntry(index: 0, sha: sha, message: request.message ?? ""), repository: root, client: client)
            let text = request.isEverything
                ? String(localized: "已储藏全部改动，可在「更改」页底部或「储藏」页恢复")
                : String(localized: "已储藏 \(request.fileCount) 个文件的改动，可在「更改」页底部或「储藏」页恢复")
            self.onNotice?(text, .success)
        }
    }
}
