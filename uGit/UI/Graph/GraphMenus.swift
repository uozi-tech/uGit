import AppKit
import GitKit

/// 图谱的右键菜单：行菜单（checkout / revert / 建分支 / tag / cherry-pick / 复制）与引用芯片菜单
/// （checkout / merge / 复制）。写操作全部走 `RepositoryModel` 的操作入口与确认框（M2）。
///
/// 菜单项是 `MenuEntry` 值（同历史页），再转成 `NSMenu`：界面测试直接断言项目、调用动作，不用弹出原生菜单。
enum GraphMenus {
    static func entries(for target: GraphHitTarget, repository: RepositoryModel) -> [MenuEntry] {
        switch target {
        case .commit(let commit): commitEntries(commit, repository: repository)
        case .ref(let ref, let commit): refEntries(ref, commit: commit, repository: repository)
        case .worktree(let tip, _): worktreeEntries(tip, repository: repository)
        }
    }

    static func commitEntries(_ commit: GitCommit, repository: RepositoryModel) -> [MenuEntry] {
        let idle = !repository.isBusy
        let isHead = repository.status?.branch.oid == commit.sha
        var entries: [MenuEntry] = [
            MenuEntry(title: String(localized: "检出此提交…"), enabled: idle && !isHead) { repository.confirmCheckoutCommit(commit) },
            MenuEntry(title: String(localized: "还原此提交…"), enabled: idle) { repository.confirmRevert(commit) },
            MenuEntry(title: String(localized: "拣选到当前分支…"), enabled: idle && !isHead) { repository.confirmCherryPick(commit) },
            .separator,
            MenuEntry(title: String(localized: "基于此提交新建分支…"), enabled: idle) { repository.dialog = .createBranch(at: commit) },
            MenuEntry(title: String(localized: "在此提交上打 tag…"), enabled: idle) { repository.dialog = .createTag(at: commit) },
            MenuEntry(title: String(localized: "基于此提交新建工作树…"), enabled: idle) { repository.presentAddWorktree(startPoint: commit.sha) },
            .separator,
            MenuEntry(title: String(localized: "复制 SHA")) {
                repository.copyToPasteboard(commit.sha, notice: String(localized: "已复制 \(commit.shortSHA)"))
            },
            MenuEntry(title: String(localized: "复制标题")) {
                repository.copyToPasteboard(commit.subject, notice: String(localized: "已复制提交标题"))
            },
        ]
        let tags = commit.refs.compactMap { ref -> String? in
            if case .tag(let name) = ref { return name }
            return nil
        }
        if !tags.isEmpty {
            entries.append(MenuEntry(title: tags.count > 1 ? String(localized: "复制 tag") : String(localized: "复制 tag \(tags[0])")) {
                repository.copyToPasteboard(tags.joined(separator: " "), notice: String(localized: "已复制 tag"))
            })
        }
        if let links = repository.webLinks {
            entries.append(.separator)
            entries.append(MenuEntry(title: RepositoryModel.viewOnWebTitle(links)) { repository.openWebPage(links.commitURL(commit.sha)) })
        }
        return entries
    }

    static func refEntries(_ ref: GitRef, commit: GitCommit, repository: RepositoryModel) -> [MenuEntry] {
        let idle = !repository.isBusy
        let name = ref.displayName
        var entries: [MenuEntry] = []
        switch ref {
        case .localBranch(let branch, _):
            let isCurrent = branch == repository.currentBranchName
            entries.append(MenuEntry(title: String(localized: "检出分支 \(branch)"), enabled: idle && !isCurrent) {
                repository.checkout(ref: ref, at: commit)
            })
            entries.append(MenuEntry(title: String(localized: "合并到当前分支…"), enabled: idle && !isCurrent && repository.currentBranchName != nil) {
                repository.confirmMerge(ref: ref)
            })
            entries.append(.separator)
            entries.append(MenuEntry(title: String(localized: "复制分支名")) {
                repository.copyToPasteboard(branch, notice: String(localized: "已复制 \(branch)"))
            })
        case .remoteBranch(_, let branch):
            entries.append(MenuEntry(title: String(localized: "检出为本地分支 \(branch)"), enabled: idle) {
                repository.checkout(ref: ref, at: commit)
            })
            entries.append(MenuEntry(title: String(localized: "合并到当前分支…"), enabled: idle && repository.currentBranchName != nil) {
                repository.confirmMerge(ref: ref)
            })
            entries.append(.separator)
            entries.append(MenuEntry(title: String(localized: "复制分支名")) {
                repository.copyToPasteboard(name, notice: String(localized: "已复制 \(name)"))
            })
        case .tag(let tag):
            entries.append(MenuEntry(title: String(localized: "检出 tag \(tag)…"), enabled: idle) {
                repository.checkout(ref: ref, at: commit)
            })
            entries.append(MenuEntry(title: String(localized: "合并到当前分支…"), enabled: idle && repository.currentBranchName != nil) {
                repository.confirmMerge(ref: ref)
            })
            entries.append(.separator)
            entries.append(MenuEntry(title: String(localized: "复制 tag 名")) {
                repository.copyToPasteboard(tag, notice: String(localized: "已复制 \(tag)"))
            })
        case .detachedHead, .other:
            entries.append(MenuEntry(title: String(localized: "复制 SHA")) {
                repository.copyToPasteboard(commit.sha, notice: String(localized: "已复制 \(commit.shortSHA)"))
            })
        }
        return entries
    }

    /// 工作树芯片：去工作树页看它、复制它的目录。
    static func worktreeEntries(_ tip: GraphWorktreeTip, repository: RepositoryModel) -> [MenuEntry] {
        [
            MenuEntry(title: String(localized: "在工作树页查看「\(tip.name)」")) { repository.revealWorktree(path: tip.path) },
            MenuEntry(title: String(localized: "复制工作树路径")) {
                repository.copyToPasteboard(tip.path, notice: String(localized: "已复制路径"))
            },
        ]
    }

    /// 双击：芯片上检出该引用（本地分支直接切，远端建跟踪分支，tag 先确认）；工作树芯片去工作树页；
    /// 行上不做事（检出提交要走菜单确认）。
    static func activate(_ target: GraphHitTarget, repository: RepositoryModel) {
        if case .worktree(let tip, _) = target {
            repository.revealWorktree(path: tip.path)
            return
        }
        guard !repository.isBusy, case .ref(let ref, let commit) = target else { return }
        if case .localBranch(let branch, _) = ref, branch == repository.currentBranchName { return }
        repository.checkout(ref: ref, at: commit)
    }

    /// 只读版（工作树页的图谱）：选中的工作树多半不是本窗口的仓库，检出、合并、还原这些写操作不放。行上是
    /// 复制 SHA / 标题、在图谱中定位、在托管网站查看（同 `HistoryMenus.referenceEntries`）；芯片上只复制名字。
    static func readOnlyEntries(for target: GraphHitTarget, repository: RepositoryModel) -> [MenuEntry] {
        switch target {
        case .commit(let commit):
            return HistoryMenus.referenceEntries(commit, repository: repository)
        case .ref(let ref, let commit):
            let name = ref == .detachedHead ? commit.sha : ref.displayName
            return [MenuEntry(title: String(localized: "复制 \(name)")) {
                repository.copyToPasteboard(name, notice: String(localized: "已复制 \(name)"))
            }]
        case .worktree(let tip, _):
            // 工作树页里自己的图谱：选中那个工作树（同页内切换），不另跳页。
            return [
                MenuEntry(title: String(localized: "选中工作树「\(tip.name)」")) { repository.worktreesPage.selectedPath = tip.path },
                MenuEntry(title: String(localized: "复制工作树路径")) {
                    repository.copyToPasteboard(tip.path, notice: String(localized: "已复制路径"))
                },
            ]
        }
    }

    static func readOnlyMenu(for target: GraphHitTarget, repository: RepositoryModel) -> NSMenu {
        MenuEntry.menu(readOnlyEntries(for: target, repository: repository))
    }

    static func menu(for target: GraphHitTarget, repository: RepositoryModel) -> NSMenu {
        MenuEntry.menu(entries(for: target, repository: repository))
    }
}
