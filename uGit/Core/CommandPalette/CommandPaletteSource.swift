import Foundation
import GitKit
import HostingKit

/// 把窗口 / 仓库里已经在内存的数据转成 ⌘K 候选（主线程，量小：分支、tag、储藏、工作树、PR、Issue、命令）。
/// 文件与提交量大，由 `CommandPaletteIndex` 在后台读和构造。
enum CommandPaletteSource {
    // MARK: 仓库

    /// 仓库列表，最近打开的在前（同以前的切换器）。
    static func repositoryEntries(_ items: [RepositoryListItem], currentPath: String?) -> [CommandPaletteEntry] {
        RepositorySwitcherFilter.results(for: "", in: items).map { item in
            CommandPaletteEntry(
                group: .repositories, key: item.path, title: item.title, subtitle: item.displayPath,
                symbol: "folder", date: item.lastOpenedAt, isCurrent: item.path == currentPath,
                action: .openRepository(path: item.path),
                keys: [
                    CommandPaletteKey(item.title, weight: 3),
                    CommandPaletteKey(item.name, weight: 3),
                    CommandPaletteKey(item.displayPath, weight: 1, mode: .contiguous),
                ]
            )
        }
    }

    // MARK: 当前仓库

    /// 当前仓库里在内存的候选（顺序即同分时的先后）。
    static func repositoryContent(_ repository: RepositoryModel, hosting: RepositoryHostingModel?) -> [CommandPaletteEntry] {
        commandEntries(repository) + branchEntries(repository) + tagEntries(repository) + stashEntries(repository)
            + worktreeEntries(repository) + pullRequestEntries(hosting) + issueEntries(hosting) + untrackedFileEntries(repository)
    }

    /// 分支：当前分支在最前，其余本地分支按最近提交，再接没被跟踪、也没有同名本地分支的远端分支
    /// （选中即检出成本地分支；被跟踪的远端分支已由对应的本地分支代表）。候选同标题栏分支下拉的「其他」组
    /// （`BranchPickerFilter`），只是不列 `origin/HEAD` 这种符号引用。
    static func branchEntries(_ repository: RepositoryModel) -> [CommandPaletteEntry] {
        let candidates = BranchPickerFilter.filter(repository.branches, query: "").other
            .filter { !($0.isRemote && $0.name == "HEAD") }
        return (candidates.filter(\.isHead) + candidates.filter { !$0.isHead }).map(branchEntry)
    }

    static func branchEntry(_ branch: GitBranch) -> CommandPaletteEntry {
        let action: CommandPaletteAction = switch branch.kind {
        case .local where branch.isHead: .showCurrentBranch(refName: branch.refName)
        case .local: .switchLocalBranch(name: branch.name)
        case .remote(let remote): .checkoutRemoteBranch(remote: remote, branch: branch.name)
        }
        let subtitle = branch.isHead ? String(localized: "当前分支") : (branch.subject.isEmpty ? nil : branch.subject)
        return CommandPaletteEntry(
            group: .branches, key: branch.refName, title: branch.displayName, subtitle: subtitle,
            symbol: branch.isRemote ? "cloud" : "arrow.triangle.branch", date: branch.committerDate,
            isCurrent: branch.isHead, action: action,
            keys: [CommandPaletteKey(branch.displayName, weight: 3)]
        )
    }

    static func tagEntries(_ repository: RepositoryModel) -> [CommandPaletteEntry] {
        repository.tags.map { tag in
            CommandPaletteEntry(
                group: .tags, key: tag.name, title: tag.name,
                subtitle: tag.subject.isEmpty ? String(tag.targetSHA.prefix(7)) : tag.subject,
                symbol: "tag", date: tag.date, action: .showTag(name: tag.name, sha: tag.targetSHA),
                keys: [CommandPaletteKey(tag.name, weight: 3), CommandPaletteKey(tag.subject, weight: 1)]
            )
        }
    }

    static func stashEntries(_ repository: RepositoryModel) -> [CommandPaletteEntry] {
        repository.stashes.map { entry in
            CommandPaletteEntry(
                group: .stashes, key: entry.sha, title: entry.displayMessage,
                subtitle: [entry.selector, entry.branch].compactMap { $0 }.joined(separator: " · "),
                symbol: "tray", date: entry.date, action: .showStash(sha: entry.sha),
                keys: [CommandPaletteKey(entry.displayMessage, weight: 3), CommandPaletteKey(entry.selector, weight: 2)]
            )
        }
    }

    /// 工作树：只列已经读过的（进过工作树页），不为 ⌘K 另跑命令；本窗口的这一个不列。
    static func worktreeEntries(_ repository: RepositoryModel) -> [CommandPaletteEntry] {
        repository.worktreesPage.worktrees
            .filter { !$0.isBare && !WorktreesModel.isSame($0, as: repository.root) }
            .map { worktree in
                let name = (worktree.path as NSString).lastPathComponent
                return CommandPaletteEntry(
                    group: .worktrees, key: worktree.path, title: name,
                    subtitle: [worktree.branchName, RepositoryListItem.abbreviatingHome(worktree.path)].compactMap { $0 }.joined(separator: " · "),
                    symbol: "macwindow.on.rectangle", action: .showWorktree(path: worktree.path),
                    keys: [
                        CommandPaletteKey(name, weight: 3),
                        CommandPaletteKey(worktree.branchName ?? "", weight: 2),
                        CommandPaletteKey(worktree.path, weight: 1),
                    ]
                )
            }
    }

    /// 已经读到的 open PR（不为 ⌘K 发请求）。
    static func pullRequestEntries(_ hosting: RepositoryHostingModel?) -> [CommandPaletteEntry] {
        (hosting?.pullRequests ?? []).map { pullRequest in
            CommandPaletteEntry(
                group: .pullRequests, key: String(pullRequest.number), title: pullRequest.title,
                subtitle: "#\(pullRequest.number) · \(pullRequest.head.ref)",
                symbol: "arrow.triangle.pull", date: pullRequest.updatedAt, action: .showPullRequest(number: pullRequest.number),
                keys: [
                    CommandPaletteKey(pullRequest.title, weight: 3),
                    CommandPaletteKey("#\(pullRequest.number)", weight: 3, mode: .prefixOnly),
                    CommandPaletteKey(String(pullRequest.number), weight: 3, mode: .prefixOnly),
                    CommandPaletteKey(pullRequest.head.ref, weight: 1),
                ]
            )
        }
    }

    /// 已经读到的 open Issue（不为 ⌘K 发请求）。
    static func issueEntries(_ hosting: RepositoryHostingModel?) -> [CommandPaletteEntry] {
        (hosting?.issues.list(.open).items ?? []).map { issue in
            CommandPaletteEntry(
                group: .issues, key: String(issue.number), title: issue.title, subtitle: "#\(issue.number)",
                symbol: "smallcircle.filled.circle", date: issue.updatedAt, action: .showIssue(number: issue.number),
                keys: [
                    CommandPaletteKey(issue.title, weight: 3),
                    CommandPaletteKey("#\(issue.number)", weight: 3, mode: .prefixOnly),
                    CommandPaletteKey(String(issue.number), weight: 3, mode: .prefixOnly),
                ]
            )
        }
    }

    /// 未跟踪文件（`ls-files` 不含，从更改页的分区补）。
    static func untrackedFileEntries(_ repository: RepositoryModel) -> [CommandPaletteEntry] {
        repository.changes.sections.filter { $0.kind == .untracked }.flatMap(\.items).map { CommandPaletteIndex.fileEntry($0.path) }
    }

    // MARK: 命令

    /// 页面跳转（⌘1…⌘9）在前，再接当前可用的命令（不可用的不列，免得选了没反应）。
    static func commandEntries(_ repository: RepositoryModel) -> [CommandPaletteEntry] {
        sectionEntries() + availableCommands(repository)
    }

    static func sectionEntries() -> [CommandPaletteEntry] {
        WorkspaceSection.allCases.map { section in
            CommandPaletteEntry(
                group: .commands, key: "section.\(section.rawValue)", title: String(localized: "前往「\(section.title)」"),
                symbol: section.symbol.outline, shortcut: "⌘\(section.shortcut)", action: .section(section.rawValue),
                keys: [CommandPaletteKey(section.title, weight: 3), CommandPaletteKey(section.rawValue, weight: 2)]
            )
        }
    }

    private static func commandEntry(_ command: CommandPaletteCommand, _ title: String, symbol: String, shortcut: String,
                                     keywords: String) -> CommandPaletteEntry {
        CommandPaletteEntry(
            group: .commands, key: command.rawValue, title: title, symbol: symbol, shortcut: shortcut,
            action: .command(command),
            keys: [CommandPaletteKey(title, weight: 3), CommandPaletteKey(keywords, weight: 2)]
        )
    }

    private static func availableCommands(_ repository: RepositoryModel) -> [CommandPaletteEntry] {
        let onBranch = repository.currentBranchName != nil
        let hasRemotes = !repository.remotes.isEmpty
        var commands: [CommandPaletteEntry] = []
        if hasRemotes {
            commands.append(commandEntry(.fetch, String(localized: "获取"), symbol: "arrow.down.circle", shortcut: "⇧⌘T", keywords: "fetch"))
        }
        if repository.upstreamTarget != nil {
            commands.append(commandEntry(.pull, String(localized: "拉取"), symbol: "arrow.down", shortcut: "⇧⌘P", keywords: "pull"))
        }
        if onBranch && hasRemotes {
            commands.append(commandEntry(.push, String(localized: "推送"), symbol: "arrow.up", shortcut: "⌘P", keywords: "push"))
        }
        commands.append(commandEntry(.newBranch, String(localized: "新建分支…"), symbol: "plus", shortcut: "⇧⌘N", keywords: "new branch create"))
        if repository.hasLocalChanges && !repository.hasUnresolvedConflicts {
            commands.append(commandEntry(.stashChanges, String(localized: "储藏改动…"), symbol: "tray.and.arrow.down", shortcut: "⇧⌘S", keywords: "stash"))
        }
        if onBranch {
            commands.append(commandEntry(.merge, String(localized: "合并到当前分支…"), symbol: "arrow.triangle.merge", shortcut: "⇧⌘M", keywords: "merge"))
            commands.append(commandEntry(.rebase, String(localized: "变基当前分支…"), symbol: "arrow.triangle.swap", shortcut: "⇧⌘E", keywords: "rebase"))
        }
        commands += [
            commandEntry(.refresh, String(localized: "刷新"), symbol: "arrow.clockwise", shortcut: "⌘R", keywords: "refresh reload"),
            commandEntry(.revealRepository, String(localized: "在 Finder 中显示"), symbol: "folder", shortcut: "⇧⌘F", keywords: "finder reveal"),
            commandEntry(.openInEditor, String(localized: "在编辑器中打开"), symbol: "chevron.left.forwardslash.chevron.right", shortcut: "⇧⌘A", keywords: "editor code open"),
            commandEntry(.openInTerminal, String(localized: "在终端中打开"), symbol: "terminal", shortcut: "⌃`", keywords: "terminal shell"),
            commandEntry(.settings, String(localized: "设置…"), symbol: "gearshape", shortcut: "⌘,", keywords: "settings preferences"),
            commandEntry(.addRepository, String(localized: "添加仓库…"), symbol: "plus.rectangle.on.folder", shortcut: "⌘O", keywords: "add repository open"),
            commandEntry(.cloneRepository, String(localized: "克隆仓库…"), symbol: "square.and.arrow.down", shortcut: "⇧⌘O", keywords: "clone"),
            commandEntry(.newRepository, String(localized: "新建仓库…"), symbol: "folder.badge.plus", shortcut: "⌥⌘N", keywords: "new repository init"),
            commandEntry(.scanWorkspace, String(localized: "扫描工作区…"), symbol: "magnifyingglass", shortcut: "⌥⌘O", keywords: "scan workspace"),
        ]
        return commands
    }

    // MARK: 空查询

    /// 空查询的默认列表：最近的仓库、最近切换过的分支、页面跳转与常用命令。没打开仓库时只列全部仓库（同以前）。
    static func defaultResults(repositories: [CommandPaletteEntry], repository: RepositoryModel?) -> CommandPaletteResults {
        guard let repository else {
            return CommandPaletteResults(sections: [CommandPaletteSection(group: .repositories, entries: repositories)])
        }
        // 最近切换过的本地分支（同标题栏分支下拉的「最近」组）；没有就按最近提交取本地分支。
        let groups = BranchPickerFilter.filter(repository.branches, recentNames: repository.recentBranchNames, query: "")
        var recent = groups.recent.filter { !$0.isHead }
        if recent.isEmpty {
            recent = groups.other.filter { !$0.isRemote && !$0.isHead }
        }
        let quick: Set<CommandPaletteCommand> = [.fetch, .pull, .push, .newBranch]
        let commands = commandEntries(repository).filter { entry in
            switch entry.action {
            case .section: true
            case .command(let command): quick.contains(command)
            default: false
            }
        }
        return CommandPaletteResults(sections: [
            CommandPaletteSection(group: .repositories, entries: Array(repositories.prefix(5))),
            CommandPaletteSection(group: .branches, entries: recent.prefix(5).map(branchEntry)),
            CommandPaletteSection(group: .commands, entries: commands),
        ])
    }
}
