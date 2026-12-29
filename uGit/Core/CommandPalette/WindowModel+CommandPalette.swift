import Foundation
import GitKit
import HostingKit

/// ⌘K 选中一项后的动作。都走已有的入口（切分支经 `requestSwitch`，工作区有改动时照常问「带走 / 留下」；
/// 命令同菜单项），这里只负责把候选翻译成那些调用。
extension WindowModel {
    /// `hosting`：当前仓库的托管状态（PR / Issue 用）；测试或没有托管服务时为 nil。
    /// 「设置…」要用 SwiftUI 的 `openSettings`，由界面自己处理，不经这里。
    func performPaletteAction(_ action: CommandPaletteAction, hosting: RepositoryHostingModel? = nil) {
        if case .openRepository(let path) = action {
            open(path: path)
            return
        }
        guard let repository else { return }
        switch action {
        case .openRepository:
            break
        case .switchLocalBranch(let name):
            guard ensureIdle(repository) else { return }
            repository.requestSwitch(to: .local(name))
        case .checkoutRemoteBranch(let remote, let branch):
            guard ensureIdle(repository) else { return }
            repository.requestSwitch(to: .remote(remote: remote, branch: branch))
        case .showCurrentBranch(let refName):
            selectSection(.branches)
            if let branch = repository.branches.first(where: { $0.refName == refName }) {
                repository.branchesPage.select(branch, repository: repository.root, client: repository.client,
                                               remoteNames: repository.remoteNames)
            }
        case .showTag(let name, let sha):
            let onHistory = repository.paletteIndex.snapshot?.commitPositions[sha] != nil
                || repository.history.commits.contains { $0.sha == sha }
            if onHistory {
                repository.showCommitInHistory(sha: sha)
            } else {
                // 不在当前分支的历史里：去分支页（tag 分区在那里）。
                selectSection(.branches)
                showNotice(String(localized: "tag \(name) 指向的提交不在当前分支的历史里"), kind: .info)
            }
        case .showCommit(let sha):
            repository.showCommitInHistory(sha: sha)
        case .showFile(let path):
            // 有改动的文件在「更改」页看 diff；其余在 Finder 中显示（同文件行右键的第一项，不在工作区时它会提示）。
            if let item = ChangesModel.item(forPath: path, in: repository.changes.sections) {
                selectSection(.changes)
                repository.changes.select(item, repository: repository.root, client: repository.client)
            } else {
                repository.revealWorkingTreeFile(path)
            }
        case .showStash(let sha):
            selectSection(.stashes)
            if let entry = repository.stashes.first(where: { $0.sha == sha }) {
                repository.stashPage.select(entry, repository: repository.root, client: repository.client)
            }
        case .showWorktree(let path):
            selectSection(.worktrees)
            repository.worktreesPage.selectedPath = path
        case .showPullRequest(let number):
            selectSection(.pullRequests)
            hosting?.selectedPullRequestNumber = number
        case .showIssue(let number):
            selectSection(.issues)
            if let hosting, let issue = hosting.issues.list(.open).items.first(where: { $0.number == number }) {
                hosting.issues.select(issue)
            }
        case .section(let raw):
            if let section = WorkspaceSection(rawValue: raw) { selectSection(section) }
        case .command(let command):
            perform(command, in: repository)
        }
    }

    private func ensureIdle(_ repository: RepositoryModel) -> Bool {
        guard repository.isBusy else { return true }
        showNotice(String(localized: "请等待当前操作完成"), kind: .warning)
        return false
    }

    private func perform(_ command: CommandPaletteCommand, in repository: RepositoryModel) {
        switch command {
        case .fetch: repository.fetch()
        case .pull: repository.pull()
        case .push: repository.push(force: false)
        case .newBranch:
            selectSection(.branches)
            repository.branchDialog = .create(startPoint: nil)
        case .stashChanges: repository.presentStashComposer()
        case .merge: repository.chooseBranch(for: .merge)
        case .rebase: repository.chooseBranch(for: .rebase)
        case .refresh: repository.refreshNow()
        case .revealRepository: repository.revealRepositoryInFinder()
        case .openInEditor: repository.openInExternalEditor()
        case .openInTerminal: repository.openInTerminal()
        case .settings: break
        case .addRepository: presentAddPanel()
        case .cloneRepository: presentClone()
        case .newRepository: presentNewRepository()
        case .scanWorkspace: presentScanPanel()
        }
    }
}
