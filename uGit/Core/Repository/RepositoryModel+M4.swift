import AppKit
import Foundation
import GitKit

/// 图谱 / 工作树页的对话框与「储藏改动」弹窗（窗口级模态，见 `MainWindowView.modals`）。
enum RepositoryDialog: Identifiable, Equatable {
    /// 基于某个提交新建分支。
    case createBranch(at: GitCommit)
    /// 在某个提交上打 tag。
    case createTag(at: GitCommit)
    /// 新建工作树。
    case addWorktree(WorktreeDraft)
    /// 删除工作树（确认，可选强制）。
    case removeWorktree(GitWorktree)
    /// 锁定工作树（可填原因）。
    case lockWorktree(GitWorktree)
    /// 把工作树挪到新目录。
    case moveWorktree(GitWorktree)
    /// M6：编辑提交说明（reword）。
    case reword(GitCommit)
    /// M6：把选中的提交（新 → 旧）压缩成一个，`message` 是预填的说明。
    case squash([GitCommit], message: String)
    /// M6：选一个本地分支，把提交拣选过去。
    case cherryPickTo([GitCommit])
    /// M6：删除 tag（可选同时删远端）。
    case deleteTag(GitTag)
    /// 储藏改动：说明、勾选文件、选项（`RepositoryModel.presentStashComposer`）。
    case stash(StashDraft)

    var id: String {
        switch self {
        case .createBranch(let commit): "branch:\(commit.sha)"
        case .createTag(let commit): "tag:\(commit.sha)"
        case .addWorktree: "worktree:add"
        case .removeWorktree(let worktree): "worktree:remove:\(worktree.path)"
        case .lockWorktree(let worktree): "worktree:lock:\(worktree.path)"
        case .moveWorktree(let worktree): "worktree:move:\(worktree.path)"
        case .reword(let commit): "reword:\(commit.sha)"
        case .squash(let commits, _): "squash:\(commits.map(\.sha).joined(separator: ","))"
        case .cherryPickTo(let commits): "cherry-pick:\(commits.map(\.sha).joined(separator: ","))"
        case .deleteTag(let tag): "delete-tag:\(tag.name)"
        case .stash(let draft): "stash:\(draft.id.uuidString)"
        }
    }
}

// MARK: - 页面加载

extension RepositoryModel {
    var graphSource: GraphModel.Source {
        GraphModel.Source(repository: root, client: client, remoteNames: remoteNames)
    }

    /// 图谱页第一次出现时才加载；之后 refs 变化自动重读。
    func ensureGraphLoaded() {
        guard !graphRequested else { return }
        graphRequested = true
        graph.reload(graphSource)
        // 图谱上要给别的工作树的 HEAD 挂芯片。
        ensureWorktreesLoaded()
    }

    func ensureWorktreesLoaded() {
        guard !worktreesRequested else { return }
        worktreesRequested = true
        reloadWorktreeList()
    }

    /// 工作树页详情的「未提交的改动」：选中的就是本窗口的仓库时用更改页已有的分区（不另跑 git），
    /// 否则到那个工作树的目录里读。没有选中时清空。
    func refreshWorktreeChanges() {
        let page = worktreesPage
        guard let worktree = page.selected else {
            page.changes.reset()
            return
        }
        if status != nil, WorktreesModel.isSame(worktree, as: root) {
            page.changes.show(worktree, sections: changes.sections, client: client)
        } else {
            page.changes.load(worktree, client: client)
        }
    }

    /// 本仓库 status 刷新后：预览的正是本仓库时跟着换（别的工作树不动）。
    func syncWorktreeChangesWithStatus() {
        let page = worktreesPage
        guard let worktree = page.selected, page.changes.worktreePath == worktree.path,
              WorktreesModel.isSame(worktree, as: root)
        else { return }
        page.changes.show(worktree, sections: changes.sections, client: client)
    }

    /// 配置页出现时读磁盘（草稿有未保存的修改时保留草稿）。
    func loadConfigEditor() {
        configEditor.load(layout: layout, client: client)
    }

    /// refs 变化后：已经打开过的图谱 / 工作树页跟着重读。
    func reloadM4PagesAfterRefsChange() {
        if graphRequested { graph.reload(graphSource) }
        if worktreesRequested { reloadWorktreeList() }
    }
}

// MARK: - 图谱：针对提交 / 引用的操作

extension RepositoryModel {
    /// 分离头指针检出某个提交（先确认：之后的提交不在任何分支上）。
    func confirmCheckoutCommit(_ commit: GitCommit) {
        confirmation = RepositoryConfirmation(
            title: String(localized: "检出提交 \(commit.shortSHA)？"),
            message: String(localized: "会进入「分离头指针」状态：之后的提交不属于任何分支，切换到其他分支前，请先新建分支保留这些提交。工作区的改动会随之带过去，有冲突时 git 会拒绝切换。"),
            confirmTitle: String(localized: "检出"),
            action: { [weak self] in self?.checkoutDetached(commit.sha, label: commit.shortSHA) }
        )
    }

    func checkoutDetached(_ revision: String, label: String) {
        perform(String(localized: "正在检出 \(label)…"), failureTitle: String(localized: "检出失败")) { [weak self, client, root] in
            try await client.checkoutDetached(revision, in: root)
            self?.onNotice?(String(localized: "已检出 \(label)（分离头指针）"), .success)
        }
    }

    func confirmRevert(_ commit: GitCommit) {
        confirmation = RepositoryConfirmation(
            title: String(localized: "还原提交 \(commit.shortSHA)？"),
            message: String(localized: "会在当前分支上生成一个新提交，撤销「\(commit.subject)」的改动；原提交保留在历史里。\(commit.isMerge ? String(localized: "这是合并提交，按第一个父提交还原。") : "")"),
            confirmTitle: String(localized: "还原"),
            action: { [weak self] in self?.revert(commit) }
        )
    }

    func revert(_ commit: GitCommit) {
        perform(String(localized: "正在还原 \(commit.shortSHA)…"), failureTitle: String(localized: "还原失败")) { [weak self, client, root] in
            let outcome = try await client.revert(commit.sha, isMerge: commit.isMerge, in: root)
            self?.report(outcome, success: String(localized: "已还原 \(commit.shortSHA)"), conflictHint: String(localized: "还原 \(commit.shortSHA) 未完成"))
        }
    }

    func confirmCherryPick(_ commit: GitCommit) {
        let target = currentBranchName ?? String(localized: "当前提交")
        confirmation = RepositoryConfirmation(
            title: String(localized: "把 \(commit.shortSHA) 拣选到 \(target)？"),
            message: String(localized: "「\(commit.subject)」的改动会作为一个新提交应用到 \(target)。\(commit.isMerge ? String(localized: "这是合并提交，按第一个父提交拣选。") : "")"),
            confirmTitle: String(localized: "拣选"),
            action: { [weak self] in self?.cherryPick(commit) }
        )
    }

    func cherryPick(_ commit: GitCommit) {
        perform(String(localized: "正在拣选 \(commit.shortSHA)…"), failureTitle: String(localized: "拣选失败")) { [weak self, client, root] in
            let outcome = try await client.cherryPick(commit.sha, isMerge: commit.isMerge, in: root)
            self?.report(outcome, success: String(localized: "已拣选 \(commit.shortSHA)"), conflictHint: String(localized: "拣选 \(commit.shortSHA) 未完成"))
        }
    }

    func createBranch(_ name: String, at commit: GitCommit, checkout: Bool) {
        createBranch(name, startPoint: commit.sha, checkout: checkout)
    }

    func createTag(_ name: String, at commit: GitCommit, message: String?) {
        perform(String(localized: "正在创建 tag…"), failureTitle: String(localized: "创建 tag 失败")) { [weak self, client, root] in
            try await client.createTag(name, at: commit.sha, message: message, in: root)
            self?.onNotice?(String(localized: "已在 \(commit.shortSHA) 上创建 tag \(name)"), .success)
        }
    }

    /// 检出图谱里的一个引用：本地分支切过去，远端分支建跟踪分支，tag / HEAD 分离检出。
    func checkout(ref: GitRef, at commit: GitCommit) {
        switch ref {
        case .localBranch(let name, _):
            requestSwitch(to: .local(name))
        case .remoteBranch(let remote, let branch):
            requestSwitch(to: .remote(remote: remote, branch: branch))
        case .tag(let name):
            confirmation = RepositoryConfirmation(
                title: String(localized: "检出 tag \(name)？"),
                message: String(localized: "会进入「分离头指针」状态：之后的提交不属于任何分支。"),
                confirmTitle: String(localized: "检出"),
                action: { [weak self] in self?.checkoutDetached("refs/tags/\(name)", label: name) }
            )
        case .detachedHead, .other:
            confirmCheckoutCommit(commit)
        }
    }

    /// 合并引用到当前分支（先确认）。
    func confirmMerge(ref: GitRef) {
        let name = ref.displayName
        guard let current = currentBranchName else {
            onNotice?(String(localized: "当前处于分离头指针状态，请先切换到分支再合并"), .warning)
            return
        }
        confirmation = RepositoryConfirmation(
            title: String(localized: "把 \(name) 合并到 \(current)？"),
            message: String(localized: "会在 \(current) 上执行 git merge \(name)；有冲突时停在合并中，可在「更改」页解决或中止。"),
            confirmTitle: String(localized: "合并"),
            action: { [weak self] in self?.mergeRef(name) }
        )
    }

    func mergeRef(_ name: String) {
        perform(String(localized: "正在合并 \(name)…"), failureTitle: String(localized: "合并失败")) { [weak self, client, root] in
            let outcome = try await client.merge(name, in: root)
            self?.report(outcome, success: String(localized: "已把 \(name) 合并到当前分支"), conflictHint: String(localized: "合并 \(name) 未完成"))
        }
    }

    /// 写进系统剪贴板。
    func copyToPasteboard(_ text: String, notice: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(text, forType: .string)
        onNotice?(notice, .info)
    }
}

// MARK: - 工作树

extension RepositoryModel {
    /// 新建工作树弹窗的初始值：默认新分支、路径 `<父目录>/<仓库>-<分支>`。
    /// 打开新建工作树弹窗；`startPoint` 可以是分支、tag 或提交（图谱 / 历史右键「基于此提交新建工作树…」预填 sha）。
    func presentAddWorktree(branch: String = "", startPoint: String = "") {
        // 从别的页发起时工作树列表可能还没读过：弹窗要据它排除已检出的分支、算默认目录。
        ensureWorktreesLoaded()
        var draft = WorktreeDraft()
        draft.branch = branch
        draft.startPoint = startPoint
        draft.path = defaultWorktreePath(for: branch)
        dialog = .addWorktree(draft)
    }

    func defaultWorktreePath(for branch: String) -> String {
        let main = worktreesPage.mainWorktree.map(\.url) ?? root
        return GitWorktreeParser.defaultPath(mainWorktree: main, branch: branch)
    }

    /// 新建；成功后（可选）回调打开它（加入仓库库并在当前窗口打开由 `WindowModel` 处理）。
    func addWorktree(_ draft: WorktreeDraft, onCreated: @escaping (String) -> Void) {
        let path = (draft.path as NSString).expandingTildeInPath
        let branch = draft.branch.trimmingCharacters(in: .whitespaces)
        let start = draft.startPoint.trimmingCharacters(in: .whitespaces)
        perform(String(localized: "正在新建工作树…"), failureTitle: String(localized: "新建工作树失败")) { [weak self, client, root] in
            switch draft.mode {
            case .newBranch:
                try await client.addWorktree(path: path, branch: branch, newBranch: true, startPoint: start.isEmpty ? nil : start, in: root)
            case .existingBranch:
                try await client.addWorktree(path: path, branch: branch, newBranch: false, in: root)
            case .detached:
                try await client.addWorktree(path: path, branch: nil, newBranch: false, startPoint: start.isEmpty ? "HEAD" : start, detach: true, in: root)
            }
            guard let self else { return }
            self.reloadWorktreeList()
            self.onNotice?(String(localized: "已新建工作树 \(RepositoryListItem.abbreviatingHome(path))"), .success)
            if draft.openAfterCreate { onCreated(path) }
        }
    }

    func removeWorktree(_ worktree: GitWorktree, force: Bool, onRemoved: @escaping (String) -> Void) {
        perform(String(localized: "正在删除工作树…"), failureTitle: String(localized: "删除工作树失败")) { [weak self, client, root] in
            try await client.removeWorktree(path: worktree.path, force: force, in: root)
            guard let self else { return }
            self.reloadWorktreeList()
            self.onNotice?(String(localized: "已删除工作树 \(RepositoryListItem.abbreviatingHome(worktree.path))"), .success)
            onRemoved(worktree.path)
        }
    }

    func lockWorktree(_ worktree: GitWorktree, reason: String) {
        perform(String(localized: "正在锁定工作树…"), failureTitle: String(localized: "锁定工作树失败")) { [weak self, client, root] in
            try await client.lockWorktree(path: worktree.path, reason: reason, in: root)
            guard let self else { return }
            self.reloadWorktreeList()
            self.onNotice?(String(localized: "已锁定工作树 \(worktree.displayName)"), .success)
        }
    }

    func unlockWorktree(_ worktree: GitWorktree) {
        perform(String(localized: "正在解锁工作树…"), failureTitle: String(localized: "解锁工作树失败")) { [weak self, client, root] in
            try await client.unlockWorktree(path: worktree.path, in: root)
            guard let self else { return }
            self.reloadWorktreeList()
            self.onNotice?(String(localized: "已解锁工作树 \(worktree.displayName)"), .success)
        }
    }

    /// 挪到 `destination`；成功后回调（仓库列表里有旧路径时换成新的，由 `WindowModel` 处理）。
    func moveWorktree(_ worktree: GitWorktree, to destination: String, onMoved: @escaping (_ from: String, _ to: String) -> Void) {
        let target = (destination as NSString).expandingTildeInPath
        perform(String(localized: "正在移动工作树…"), failureTitle: String(localized: "移动工作树失败")) { [weak self, client, root] in
            try await client.moveWorktree(path: worktree.path, to: target, in: root)
            guard let self else { return }
            if self.worktreesPage.selectedPath == worktree.path { self.worktreesPage.selectedPath = nil }
            self.reloadWorktreeList()
            self.onNotice?(String(localized: "已移到 \(RepositoryListItem.abbreviatingHome(target))"), .success)
            onMoved(worktree.path, target)
        }
    }

    /// 目录被手动挪走（记录可清理）：用户指出新目录后重新接上（`git worktree repair <新目录>`）。
    func repairWorktree(at newLocation: URL) {
        perform(String(localized: "正在修复工作树…"), failureTitle: String(localized: "修复工作树失败")) { [weak self, client, root] in
            try await client.repairWorktrees(paths: [newLocation.path], in: root)
            guard let self else { return }
            self.reloadWorktreeList()
            self.onNotice?(String(localized: "已重新关联 \(RepositoryListItem.abbreviatingHome(newLocation.path))"), .success)
        }
    }

    func pruneWorktrees() {
        perform(String(localized: "正在清理工作树记录…"), failureTitle: String(localized: "清理失败")) { [weak self, client, root] in
            try await client.pruneWorktrees(in: root)
            guard let self else { return }
            self.reloadWorktreeList()
            self.onNotice?(String(localized: "已清理目录不存在的工作树记录"), .success)
        }
    }
}

// MARK: - 本地配置

extension RepositoryModel {
    /// 保存配置编辑器的草稿：先把表单还没写进草稿的修改写进去，校验通过且磁盘没被外部改过才原子覆盖。
    func saveConfig() {
        let editor = configEditor
        guard let file = editor.fileURL else { return }
        perform(String(localized: "正在保存配置…"), failureTitle: String(localized: "保存配置失败")) { [weak self, client] in
            await editor.flushForm()
            let text = editor.text
            let original = editor.original
            do {
                try await client.saveConfigFile(text, to: file, expecting: original)
            } catch GitConfigSaveError.modifiedExternally {
                editor.markExternallyModified()
                throw GitConfigSaveError.modifiedExternally
            }
            editor.didSave(text)
            self?.onNotice?(String(localized: "已保存 \(RepositoryListItem.abbreviatingHome(file.path))"), .success)
        }
    }
}
