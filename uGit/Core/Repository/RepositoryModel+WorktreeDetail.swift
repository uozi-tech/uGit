import Foundation
import GitKit

/// 工作树页：列表重读、基准分支、详情各标签的加载（docs/worktree-enhancements.md）。
///
/// 详情各标签懒加载：只读当前标签需要的东西；refs 变化后列表重读完再按当前标签安静地重读一次
/// （同一请求时列表 / 图谱保留，内容没变就不动）。
extension RepositoryModel {
    /// 重读工作树列表；读完刷新状态汇总与当前详情标签。
    func reloadWorktreeList() {
        worktreesPage.reload(repository: root, client: client) { [weak self] in
            guard let self else { return }
            self.refreshWorktreeSummaries()
            self.refreshWorktreeDetail()
            self.refreshCleanupHints()
        }
    }

    /// 跳到工作树页并选中 `path`（图谱上的工作树芯片、分支页「在工作树中检出」）。
    func revealWorktree(path: String) {
        ensureWorktreesLoaded()
        worktreesPage.selectedPath = path
        onRequestSection?(.worktrees)
    }

    /// 某个本地分支检出在别的工作树里（不是本窗口这个）时，那个工作树。
    func worktreeCheckingOut(_ branch: GitBranch) -> GitWorktree? {
        guard !branch.isRemote else { return nil }
        return worktreesPage.worktrees.first {
            $0.branchRef == branch.refName && !WorktreesModel.isSame($0, as: root)
        }
    }

    /// 基准分支（完整引用名）：用户选的（还存在的话），否则仓库的默认分支（同标题栏分支下拉：`origin/HEAD` →
    /// main / master，有同名本地分支用本地的）。都没有时为 `nil`。
    var worktreeBaseRef: String? {
        if let override = worktreesPage.baseOverride, branches.contains(where: { $0.refName == override }) {
            return override
        }
        return defaultBranch(hostingDefault: nil)?.refName
    }

    /// 基准分支的显示名（`main`、`origin/main`）。
    var worktreeBaseName: String? {
        guard let ref = worktreeBaseRef else { return nil }
        return branches.first { $0.refName == ref }?.displayName ?? ref
    }

    /// 换基准分支（`nil` 回到默认分支）：汇总与当前标签跟着重读。
    func setWorktreeBase(_ refName: String?) {
        guard worktreesPage.baseOverride != refName else { return }
        worktreesPage.baseOverride = refName
        refreshWorktreeSummaries()
        refreshWorktreeDetail()
    }

    /// 工作树页出现时：从此列表重读后也刷新状态汇总（图谱 / 分支页只要列表，不必跑每个工作树的 status）。
    func ensureWorktreeSummaries() {
        ensureWorktreesLoaded()
        guard !worktreesPage.summariesRequested else { return }
        worktreesPage.summariesRequested = true
        if worktreesPage.hasLoaded { refreshWorktreeSummaries() }
    }

    func refreshWorktreeSummaries() {
        guard worktreesPage.summariesRequested else { return }
        worktreesPage.summaries.refresh(worktreesPage.worktrees, base: worktreeBaseRef, root: root, client: client)
    }

    /// 工作树有没有未提交的改动；读不到为 `nil`。
    func worktreeHasChanges(_ worktree: GitWorktree) -> Bool? {
        worktreeChangeCount(worktree).map { $0 > 0 }
    }

    /// 工作树未提交的文件数：是本窗口的仓库时直接用已读到的 status，否则用状态汇总；读不到为 `nil`。
    func worktreeChangeCount(_ worktree: GitWorktree) -> Int? {
        if WorktreesModel.isSame(worktree, as: root), let status { return status.entries.count }
        return worktreesPage.summaries.summary(for: worktree.path)?.changeCount
    }

    /// 选中的工作树、标签、基准或范围变了（以及列表重读后）：读当前标签需要的东西。
    /// 「改动」总是读（标签上要显示文件数）；「提交」在当前标签是它时读，「概览」列领先基准的前几个提交时
    /// 也读（范围是「仅本分支」时与「提交」标签同一份请求，切过去不再重读）；「图谱」只在当前标签是它时读。
    func refreshWorktreeDetail() {
        let page = worktreesPage
        refreshWorktreeChanges()
        guard let worktree = page.selected else {
            page.history.reset()
            page.graph.reset()
            return
        }
        switch page.detailTab {
        case .changes:
            break
        case .overview:
            // 概览只要「领先基准的提交」：范围是「完整历史」时那份不是它，不为概览另读一遍。
            guard page.commitScope == .unique, let request = worktreeOverviewHistoryRequest(for: worktree) else { return }
            page.history.load(request, repository: root, client: client, remoteNames: remoteNames)
        case .commits:
            guard let request = worktreeHistoryRequest(for: worktree) else {
                page.history.reset()
                return
            }
            page.history.load(request, repository: root, client: client, remoteNames: remoteNames)
        case .graph:
            guard let revisions = worktreeGraphRevisions(for: worktree) else {
                page.graph.reset()
                return
            }
            page.graph.load(graphSource, revisions: revisions)
        }
    }

    /// 「提交」标签的请求；工作树没有 HEAD（裸仓库）时为 `nil`。
    func worktreeHistoryRequest(for worktree: GitWorktree) -> WorktreeHistoryModel.Request? {
        guard let head = worktree.head else { return nil }
        return WorktreeHistoryModel.Request(head: head, base: worktreeBaseRef, scope: worktreesPage.commitScope)
    }

    /// 概览「领先基准的提交」用的请求：有基准、不在基准上、范围是「仅本分支」时就是「提交」标签的那份。
    func worktreeOverviewHistoryRequest(for worktree: GitWorktree) -> WorktreeHistoryModel.Request? {
        guard worktreeBaseRef != nil, !worktreeIsOnBase(worktree), worktreesPage.commitScope == .unique else { return nil }
        return worktreeHistoryRequest(for: worktree)
    }

    /// 「图谱」标签的修订：选中的工作树或全部工作树的 HEAD，加上基准分支。
    func worktreeGraphRevisions(for worktree: GitWorktree) -> [String]? {
        let heads: [String] = switch worktreesPage.graphScope {
        case .selected: [worktree.head].compactMap { $0 }
        case .all: worktreesPage.worktrees.compactMap(\.head)
        }
        guard !heads.isEmpty else { return nil }
        return WorktreeGraphScope.revisions(heads: heads, base: worktreeBaseRef)
    }

    /// 选中的工作树就在基准分支上（「仅本分支」必然为空）。
    func worktreeIsOnBase(_ worktree: GitWorktree) -> Bool {
        guard let branchRef = worktree.branchRef, let base = worktreeBaseRef else { return false }
        return branchRef == base
    }
}
