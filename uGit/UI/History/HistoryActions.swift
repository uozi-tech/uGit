import AppKit
import SwiftUI
import GitKit
import Observation
import UniformTypeIdentifiers

/// 历史表格的操作（M6）：多选、右键菜单、双击、拖拽。引用类型：representable 比较时只比指针。
final class CommitTableActions {
    var repositoryRoot: URL?
    /// 这组动作接在哪个仓库模型上（`HistoryView` 据此判断切换项目后要不要重建）。
    weak var repository: RepositoryModel?
    /// 能不能从表格里拖出提交（拖到分支上拣选、表格内重排）。
    var canDrag = true
    var selectionChanged: ([String]) -> Void = { _ in }
    /// 右键菜单：选中的提交（列表顺序）+ 点中的那一个。
    var menu: ([GitCommit], GitCommit) -> NSMenu? = { _, _ in nil }
    /// 双击（U32：`doubleAction`，单击照常即时选中）。
    var activate: (GitCommit) -> Void = { _ in }
    var canReorder: ([String], String?) -> Bool = { _, _ in false }
    var reorder: ([String], String?) -> Void = { _, _ in }

    init() {}

    /// 历史页用：全部接到 `RepositoryModel`。
    static func history(_ repository: RepositoryModel) -> CommitTableActions {
        let actions = CommitTableActions()
        actions.repositoryRoot = repository.root
        actions.repository = repository
        actions.selectionChanged = { [weak repository] shas in
            guard let repository else { return }
            repository.history.select(shas: shas, repository: repository.root, client: repository.client)
        }
        actions.menu = { [weak repository] selection, clicked in
            repository.map { MenuEntry.menu(HistoryMenus.entries(selection: selection, clicked: clicked, repository: $0)) }
        }
        actions.activate = { [weak repository] commit in repository?.revealInGraph(commit) }
        actions.canReorder = { [weak repository] moving, before in repository?.canReorder(moving, before: before) ?? false }
        actions.reorder = { [weak repository] moving, before in repository?.requestReorder(moving, before: before) }
        return actions
    }
}

extension CommitTableActions {
    /// 只读（工作树页的「提交」）：单击选中看详情；右键只有引用类操作（复制 SHA / 标题、在图谱中定位、
    /// 在托管网站查看）；双击在图谱中定位；不能拖出、不能重排。选中工作树多半不是本窗口的仓库，改写历史去历史页。
    static func readOnly(_ repository: RepositoryModel, select: @escaping (String) -> Void) -> CommitTableActions {
        let actions = CommitTableActions()
        actions.repositoryRoot = repository.root
        actions.repository = repository
        actions.canDrag = false
        actions.selectionChanged = { shas in
            if let sha = shas.last { select(sha) }
        }
        actions.menu = { [weak repository] _, clicked in
            repository.map { MenuEntry.menu(HistoryMenus.referenceEntries(clicked, repository: $0)) }
        }
        actions.activate = { [weak repository] commit in repository?.revealInGraph(commit) }
        return actions
    }
}

/// 一次提交拖拽：拖起时记下被拖的提交，放下的地方（分支行、标题栏、表格本身）同步读取，
/// 不依赖 `NSItemProvider` 的异步回调（同 uAppKit `UPaneDragState` 的做法）。
@Observable
final class CommitDragSession {
    static let shared = CommitDragSession()
    /// 拖拽板上的类型（`Info.plist` 里登记了 `UTExportedTypeDeclarations`）。只在本进程内有意义。
    nonisolated static let typeIdentifier = "com.uozi.ugit.commit"
    nonisolated static let pasteboardType = NSPasteboard.PasteboardType(typeIdentifier)
    nonisolated static let utType = UTType(exportedAs: typeIdentifier)

    private(set) var commits: [GitCommit]?
    private(set) var repository: URL?

    var isDragging: Bool { commits != nil }

    func begin(_ commits: [GitCommit], repository: URL?) {
        self.commits = commits.isEmpty ? nil : commits
        self.repository = repository
    }

    func end() {
        commits = nil
        repository = nil
    }
}

/// 历史页提交行的右键菜单（U9 的剩余部分）。项目是 `MenuEntry` 值，转 `NSMenu` 用 `MenuEntry.menu(_:)`。
enum HistoryMenus {
    static func entries(selection: [GitCommit], clicked: GitCommit, repository: RepositoryModel) -> [MenuEntry] {
        let selection = selection.isEmpty ? [clicked] : selection
        return selection.count > 1
            ? multipleEntries(selection, repository: repository)
            : singleEntries(clicked, repository: repository)
    }

    static func singleEntries(_ commit: GitCommit, repository: RepositoryModel) -> [MenuEntry] {
        let idle = !repository.isBusy
        let canRewrite = repository.canRewriteHistory && repository.currentBranchName != nil
        let isHead = repository.status?.branch.oid == commit.sha
        let commits = repository.history.commits
        let row = commits.firstIndex { $0.sha == commit.sha }
        // 上移 = 变新一位（和上面那个交换）；下移 = 变旧一位。
        let newer = row.flatMap { $0 > 0 ? commits[$0 - 1] : nil }
        let older = row.flatMap { $0 + 1 < commits.count ? commits[$0 + 1] : nil }
        let label = repository.currentBranchName ?? String(localized: "当前提交")
        return [
            MenuEntry(title: String(localized: "检出此提交…"), enabled: idle && !isHead) { repository.confirmCheckoutCommit(commit) },
            MenuEntry(title: String(localized: "还原此提交…"), enabled: idle) { repository.confirmRevert(commit) },
            MenuEntry(title: String(localized: "拣选到其他分支…"), enabled: idle) { repository.dialog = .cherryPickTo([commit]) },
            .separator,
            MenuEntry(title: String(localized: "基于此提交新建分支…"), enabled: idle) { repository.dialog = .createBranch(at: commit) },
            MenuEntry(title: String(localized: "在此提交上打 tag…"), enabled: idle) { repository.dialog = .createTag(at: commit) },
            MenuEntry(title: String(localized: "基于此提交新建工作树…"), enabled: idle) { repository.presentAddWorktree(startPoint: commit.sha) },
            .separator,
            MenuEntry(title: String(localized: "把 \(label) 重置到此提交"), enabled: repository.canRewriteHistory && !isHead, children: [
                MenuEntry(title: String(localized: "软重置（保留改动在暂存区）…")) { repository.requestReset(to: commit, mode: .soft) },
                MenuEntry(title: String(localized: "重置（保留改动在工作区）…")) { repository.requestReset(to: commit, mode: .mixed) },
                MenuEntry(title: String(localized: "硬重置（丢弃改动）…")) { repository.requestReset(to: commit, mode: .hard) },
            ]),
            MenuEntry(title: String(localized: "修改最新提交（amend）"), enabled: idle && isHead) { repository.amendLatestCommit() },
            MenuEntry(title: String(localized: "编辑提交说明…"), enabled: canRewrite && !commit.isMerge) { repository.requestReword(commit) },
            MenuEntry(title: String(localized: "与上一个提交压缩…"), enabled: canRewrite && older != nil && !commit.isMerge && older?.isMerge == false) {
                if let older { repository.requestSquash([commit, older]) }
            },
            MenuEntry(title: String(localized: "上移一位（变新）"), enabled: canRewrite && newer != nil) {
                if let newer { repository.requestReorder([newer.sha], before: commit.sha) }
            },
            MenuEntry(title: String(localized: "下移一位（变旧）"), enabled: canRewrite && older != nil) {
                if let older { repository.requestReorder([commit.sha], before: older.sha) }
            },
            .separator,
        ] + referenceEntries(commit, repository: repository)
    }

    /// 只读的引用类操作：复制 SHA / 标题、在图谱中定位、在 GitHub / Gitea 查看。历史页与分支页「最近提交」共用。
    static func referenceEntries(_ commit: GitCommit, repository: RepositoryModel) -> [MenuEntry] {
        [
            MenuEntry(title: String(localized: "复制 SHA")) {
                repository.copyToPasteboard(commit.sha, notice: String(localized: "已复制 \(commit.shortSHA)"))
            },
            MenuEntry(title: String(localized: "复制标题")) {
                repository.copyToPasteboard(commit.subject, notice: String(localized: "已复制提交标题"))
            },
            MenuEntry(title: String(localized: "在图谱中定位")) { repository.revealInGraph(commit) },
        ] + viewOnWebEntries(commit, repository: repository)
    }

    /// 「在 GitHub / Gitea 查看」：仓库没有托管（认不出的 remote）时不出现。
    static func viewOnWebEntries(_ commit: GitCommit, repository: RepositoryModel) -> [MenuEntry] {
        guard let links = repository.webLinks else { return [] }
        return [MenuEntry(title: RepositoryModel.viewOnWebTitle(links)) { repository.openWebPage(links.commitURL(commit.sha)) }]
    }

    static func multipleEntries(_ commits: [GitCommit], repository: RepositoryModel) -> [MenuEntry] {
        let idle = !repository.isBusy
        let canRewrite = repository.canRewriteHistory && repository.currentBranchName != nil
        let hasMerge = commits.contains(where: \.isMerge)
        return [
            MenuEntry(title: String(localized: "压缩成一个提交…"), enabled: canRewrite && !hasMerge) { repository.requestSquash(commits) },
            MenuEntry(title: String(localized: "拣选 \(commits.count) 个提交到其他分支…"), enabled: idle && !hasMerge) {
                repository.dialog = .cherryPickTo(commits)
            },
            .separator,
            MenuEntry(title: String(localized: "复制 \(commits.count) 个 SHA")) {
                repository.copyToPasteboard(commits.map(\.sha).joined(separator: "\n"), notice: String(localized: "已复制 \(commits.count) 个 SHA"))
            },
        ]
    }
}
