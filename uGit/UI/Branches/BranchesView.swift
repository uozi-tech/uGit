import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// Branches 页：左栏「当前 / 本地 / 远程」分区 + tag 列表 + 过滤；右栏选中分支的信息、操作与最近提交。
struct BranchesView: View {
    let repository: RepositoryModel
    @Environment(\.openCleanup) private var openCleanup

    var body: some View {
        HStack(spacing: 0) {
            AppKitPane { BranchListView(repository: repository, openCleanup: openCleanup) }
                .id(ObjectIdentifier(repository))
                .resizablePane(.branchesList)
            LayoutBarrier { BranchDetailColumn(repository: repository) }
        }
        .onAppear {
            repository.ensureCleanupHints()
            // 标出在别的工作树里检出的分支（只读列表，不跑各工作树的 status）。
            repository.ensureWorktreesLoaded()
        }
    }
}

/// 左栏：标题 + 数量 + 清理 / 新建、过滤框、列表（或载入中 / 空 / 失败）。
private final class BranchListView: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel, openCleanup: OpenCleanupAction) {
        super.init(frame: .zero)
        let page = repository.branchesPage, filter = DialogState("")
        let count = UDBadgeView(count: 0)
        let create = UDIconButtonView(systemImage: "plus", side: 24, accessibilityName: String(localized: "新建分支")) {
            repository.branchDialog = .create(startPoint: nil)
        }
        create.toolTip = String(localized: "新建分支（⇧⌘N）")
        let search = UDSearchFieldView(placeholder: String(localized: "过滤分支"), showsHotkeyChip: false) {
            filter.value = $0
            let content = page.listContent(branches: repository.branches, tags: repository.tags, filter: $0)
            page.limitMultiSelection(to: content.branchRefs, repository: repository.root, client: repository.client, remoteNames: repository.remoteNames)
        }
        let column = ListColumnView(header: [
            UDLabel(String(localized: "分支"), style: .emphasis, lines: 1), count, UDDialogStack.spacer(),
            CleanupEntryButtonView(repository: repository, openCleanup: openCleanup), create,
        ], blocks: [search])
        pin(column)
        observation = UDObservation {
            count.text = String(repository.branches.count)
            create.isEnabled = !repository.isBusy
            if column.showRefsPlaceholder(repository) { return }
            if page.listContent(branches: repository.branches, tags: repository.tags, filter: filter.value).isEmpty {
                let text = repository.branches.isEmpty ? String(localized: "还没有分支") : String(localized: "没有匹配的分支")
                column.show(["empty", text]) { PlaceholderView(symbol: "arrow.triangle.branch", title: text) }
            } else {
                column.showList(BranchRows(repository: repository, filter: filter))
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct BranchRows: View {
    let repository: RepositoryModel
    let filter: DialogState<String>

    var body: some View {
        BranchListTable(repository: repository, content: repository.branchesPage.listContent(branches: repository.branches, tags: repository.tags, filter: filter.value))
    }
}

/// 左栏列表：分支分区 + tag，原生表格 + 自绘行（`NativeList`）。单击选中（⌘ 增减、⇧ 连选），双击切换 / 检出，历史页的提交可以拖到本地分支上。
/// body 只管有哪些行；选中、清理标记、所在工作树在 `row` 里读，变了只重画那几行。
private struct BranchListTable: View {
    let repository: RepositoryModel
    let content: BranchesModel.ListContent

    private var page: BranchesModel { repository.branchesPage }

    private static let metrics = NativeListMetrics(rowHeight: 38)
    private static let tagRowHeight: CGFloat = 36

    var body: some View {
        NativeList(
            sections: content.branches.map { section in
                NativeListSection(header: .init(height: ListSectionHeader.height, view: { ListSectionHeader(section.kind.title, count: section.rows.count) }, token: section.rows.count),
                                  rows: section.rows)
            } + (content.tags.isEmpty ? [] : [
                NativeListSection(header: .init(height: ListSectionHeader.height, view: { TagSectionHeader(repository: repository, count: content.tags.count) }, token: content.tags.count),
                                  rows: content.tags, rowHeight: Self.tagRowHeight),
            ]),
            metrics: Self.metrics,
            row: { row, _ in
                switch row {
                case .branch(let branch): branchRow(branch)
                case .tag(let tag): tagRow(tag)
                }
            },
            onClick: { row, modifiers in
                if case .branch(let branch) = row { click(branch, ChangeClick(modifiers: modifiers)) }
            },
            // U32：双击切换（本地分支）/ 检出（远端分支），单击照常即时选中。
            onDoubleClick: { row in
                if case .branch(let branch) = row { BranchActions.activate(repository: repository, branch: branch) }
            },
            menu: { row in
                switch row {
                case .branch(let branch):
                    // 多选里的行给对全部选中的批量操作（同更改页）；没选中的行只管它自己。
                    if page.selectedRefs.count > 1, page.selectedRefs.contains(branch.refName) {
                        BranchActions.menu(BranchActions.batchActions(repository: repository, branches: repository.selectedBranches)) {
                            repository.isBusy && $0.danger
                        }
                    } else {
                        BranchActions.menu(BranchActions.actions(repository: repository, branch: branch)) { _ in repository.isBusy }
                    }
                case .tag(let tag):
                    BranchActions.menu(TagActions.actions(repository: repository, tag: tag)) { repository.isBusy && $0.systemImage != "doc.on.doc" }
                }
            },
            accessibilityActions: { row in
                guard case .branch(let branch) = row else { return [] }
                return [
                    NativeListAction(title: page.selectedRefs.contains(branch.refName) ? String(localized: "移出选择") : String(localized: "加入选择")) {
                        click(branch, .toggle)
                    },
                    NativeListAction(title: String(localized: "连选到这里")) { click(branch, .extend) },
                ]
            },
            drop: NativeListDrop(types: [CommitDragSession.pasteboardType]) { row in
                guard case .branch(let branch) = row else { return false }
                return !branch.isRemote && !repository.isBusy
            } perform: { row in
                guard case .branch(let branch) = row else { return false }
                return repository.dropCommits(onto: branch.name)
            },
            accessibilityLabel: String(localized: "分支")
        )
    }

    private func click(_ branch: GitBranch, _ kind: ChangeClick) {
        page.click(branch, kind, visible: { content.branchRefs }, repository: repository.root, client: repository.client,
                   remoteNames: repository.remoteNames)
    }

    private static let titleFont = DrawFont.system(12.5)
    private static let headTitleFont = DrawFont.system(12.5, .semibold)
    private static let subtitleFont = DrawFont.system(10.5)
    private static let worktreeFont = DrawFont.system(10.5, .medium)
    private static let mergedFont = DrawFont.system(9.5, .medium)
    private static let goneFont = DrawFont.system(10)
    private static let trackingFont = DrawFont.mono(10)

    private func branchRow(_ branch: GitBranch) -> NativeRow {
        let selected = page.selectedRefs.contains(branch.refName)
        let subtitle = [branch.committerDate.map { UFormat.relative($0) }, branch.subject.isEmpty ? nil : branch.subject]
            .compactMap { $0 }.joined(separator: " · ")
        var second: [NativeRow.Item] = []
        var labels = [branch.displayName]
        // 在别的工作树里检出（与图谱的工作树芯片同一青色）。
        if let worktree = repository.worktreeCheckingOut(branch)?.displayName {
            second.append(.symbol(.init(name: "macwindow.on.rectangle", size: 9, weight: .medium, color: GraphRowContent.worktreeChipText, width: 12)))
            second.append(.text(.init(string: worktree, font: Self.worktreeFont, color: GraphRowContent.worktreeChipText,
                                      truncation: .byTruncatingMiddle, priority: 1)))
            labels.append(String(localized: "在工作树 \(worktree) 中检出"))
        }
        second.append(.text(.init(string: subtitle, font: Self.subtitleFont, color: NativeRowInk.text3)))
        labels.append(subtitle)

        var items: [NativeRow.Item] = [
            .symbol(.init(name: branch.isRemote ? "cloud" : branch.isHead ? "checkmark.circle.fill" : "arrow.triangle.branch", size: 11.5,
                          color: branch.isHead ? NativeRowInk.success : selected ? NativeRowInk.accent : NativeRowInk.text3, width: 14)),
            .lines([
                [.text(.init(string: branch.displayName, font: branch.isHead ? Self.headTitleFont : Self.titleFont,
                             color: NativeRowInk.title(selected: selected), truncation: .byTruncatingMiddle))],
                second,
            ]),
            .spacer(min: 0),
        ]
        var toolTip = ""
        let hints = repository.cleanupHints
        if let hint = hints.branch(branch.refName), hint.showsMergedBadge {
            items.append(.chip(.init(string: String(localized: "已合并"), font: Self.mergedFont,
                                     color: hint.verdict == .safe ? NativeRowInk.success : NativeRowInk.caution,
                                     fill: NativeRowInk.badge, height: 15, radius: 3)))
            toolTip = CleanupMergedBadge.help(hint, base: hints.base)
            labels.append(toolTip)
        }
        switch branch.tracking {
        case .none: break
        case .gone:
            items.append(.text(.init(string: String(localized: "上游已删除"), font: Self.goneFont, color: NativeRowInk.caution, priority: 2)))
            labels.append(String(localized: "上游已删除"))
        case .aheadBehind(let ahead, let behind):
            let text = [ahead > 0 ? "↑\(ahead)" : nil, behind > 0 ? "↓\(behind)" : nil].compactMap { $0 }.joined(separator: " ")
            if !text.isEmpty {
                items.append(.chip(.init(string: text, font: Self.trackingFont, color: NativeRowInk.text2, fill: NativeRowInk.chip)))
                labels.append(text)
            }
        }
        return NativeRow(items: items, spacing: UD.Space.sm, isSelected: selected, toolTip: toolTip,
                         accessibility: .init(label: labels.filter { !$0.isEmpty }.joined(separator: "，"),
                                              identifier: "branch-row:\(branch.refName)", isSelected: selected))
    }

    /// tag 行（只读）：名字、目标提交、时间。
    private func tagRow(_ tag: GitTag) -> NativeRow {
        let detail = [String(tag.targetSHA.prefix(7)), tag.date.map { UFormat.relative($0) }, tag.subject.isEmpty ? nil : tag.subject]
            .compactMap { $0 }.joined(separator: " · ")
        return NativeRow(
            items: [
                .symbol(.init(name: tag.isAnnotated ? "tag.fill" : "tag", size: 11, color: NativeRowInk.text3, width: 14)),
                .lines([
                    [.text(.init(string: tag.name, font: Self.titleFont, color: NativeRowInk.text))],
                    [.text(.init(string: detail, font: Self.subtitleFont, color: NativeRowInk.text3))],
                ]),
            ],
            spacing: UD.Space.sm, highlightsOnHover: false,
            toolTip: tag.isAnnotated ? String(localized: "附注 tag") : String(localized: "轻量 tag"),
            accessibility: .init(label: "\(tag.name)，\(detail)", identifier: "tag-row:\(tag.name)", isButton: false))
    }
}

private final class TagSectionHeader: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel, count: Int) {
        super.init(frame: .zero)
        let push = UDIconButtonView(systemImage: "arrow.up.to.line", side: 22, accessibilityName: String(localized: "推送全部 tag")) { repository.pushAllTags() }
        pin(ListSectionHeader(String(localized: "标签"), count: count, trailing: [push]))
        observation = UDObservation { [weak push] in
            let remote = repository.defaultRemote
            push?.isHidden = remote == nil
            push?.toolTip = remote.map { String(localized: "推送全部 tag 到 \($0)") }
            push?.isEnabled = !repository.isBusy
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// tag 的操作（列表右键）。
enum TagActions {
    static func actions(repository: RepositoryModel, tag: GitTag) -> [BranchActions.Action] {
        var actions: [BranchActions.Action] = [
            BranchActions.Action(title: String(localized: "检出此 tag…"), systemImage: "arrow.uturn.right") { repository.checkoutTag(tag) },
        ]
        if let remote = repository.defaultRemote {
            actions.append(BranchActions.Action(title: String(localized: "推送到 \(remote)"), systemImage: "arrow.up.to.line") {
                repository.pushTag(tag)
            })
        }
        actions.append(BranchActions.Action(title: String(localized: "复制 tag 名"), systemImage: "doc.on.doc") {
            repository.copyToPasteboard(tag.name, notice: String(localized: "已复制 \(tag.name)"))
        })
        actions.append(BranchActions.Action(title: String(localized: "删除…"), systemImage: "trash", danger: true) {
            repository.dialog = .deleteTag(tag)
        })
        if let remote = repository.defaultRemote {
            actions.append(BranchActions.Action(title: String(localized: "仅删除 \(remote) 上的此 tag…"), systemImage: "icloud.slash", danger: true) {
                repository.confirmDeleteRemoteTag(tag)
            })
        }
        return actions
    }
}

/// 分支的操作（详情区的按钮 / 下拉与列表右键共用）。
enum BranchActions {
    /// 双击分支行：本地分支切过去，远端分支检出为本地分支；当前分支不做事；检出在别的工作树里的分支
    /// 切不过来（git 拒绝），去工作树页看那个工作树。
    static func activate(repository: RepositoryModel, branch: GitBranch) {
        if let worktree = repository.worktreeCheckingOut(branch) {
            repository.revealWorktree(path: worktree.path)
            return
        }
        guard !repository.isBusy, !branch.isHead else { return }
        switch branch.kind {
        case .local: repository.requestSwitch(to: .local(branch.name))
        case .remote(let remote): repository.requestSwitch(to: .remote(remote: remote, branch: branch.name))
        }
    }

    struct Action {
        var title: String
        var systemImage: String
        var danger = false
        var run: () -> Void
    }

    /// 选中分支可做的操作；第一个是主操作（切换 / 检出）。
    static func actions(repository: RepositoryModel, branch: GitBranch) -> [Action] {
        var actions: [Action] = []
        let isHead = branch.isHead
        switch branch.kind {
        case .local:
            if let worktree = repository.worktreeCheckingOut(branch) {
                // 已在别的工作树里检出：git 不让本窗口再切过去，主操作换成去看那个工作树。
                actions.append(Action(title: String(localized: "在工作树「\(worktree.displayName)」中查看"), systemImage: "macwindow.on.rectangle") {
                    repository.revealWorktree(path: worktree.path)
                })
            } else if !isHead {
                actions.append(Action(title: String(localized: "切换到此分支"), systemImage: "arrow.uturn.right") {
                    repository.requestSwitch(to: .local(branch.name))
                })
            }
        case .remote(let remote):
            actions.append(Action(title: String(localized: "检出为本地分支"), systemImage: "arrow.down.right.circle") {
                repository.requestSwitch(to: .remote(remote: remote, branch: branch.name))
            })
        }
        if !isHead, repository.currentBranchName != nil {
            let current = repository.currentBranchName ?? ""
            // 先进选分支对话框（预选此分支）看预览再执行（同 Desktop 的 choose-branch）。
            actions.append(Action(title: String(localized: "合并到 \(current)…"), systemImage: "arrow.triangle.merge") {
                repository.chooseBranch(for: .merge, preselected: branch)
            })
            actions.append(Action(title: String(localized: "压缩合并到 \(current)…"), systemImage: "square.stack.3d.down.right") {
                repository.chooseBranch(for: .squashMerge, preselected: branch)
            })
            actions.append(Action(title: String(localized: "把 \(current) 变基到此分支…"), systemImage: "arrow.triangle.branch") {
                repository.chooseBranch(for: .rebase, preselected: branch)
            })
        }
        actions.append(Action(title: String(localized: "基于此分支新建分支…"), systemImage: "plus") {
            repository.branchDialog = .create(startPoint: branch)
        })
        if !branch.isRemote {
            actions.append(Action(title: String(localized: "重命名…"), systemImage: "pencil") {
                repository.branchDialog = .rename(branch)
            })
        }
        // 「在 GitHub / Gitea 查看」：分支要在托管的那个 remote 上（本地分支看它的上游）。
        if let links = repository.webLinks, let remoteName = links.remoteBranchName(for: branch) {
            actions.append(Action(title: RepositoryModel.viewOnWebTitle(links), systemImage: "safari") {
                repository.openWebPage(links.branchURL(remoteName))
            })
        }
        if !isHead {
            actions.append(Action(title: branch.isRemote ? String(localized: "删除远端分支…") : String(localized: "删除…"),
                                  systemImage: "trash", danger: true) {
                repository.branchDialog = .delete(branch)
            })
        }
        return actions
    }

    /// 多选时的操作。
    static func batchActions(repository: RepositoryModel, branches: [GitBranch]) -> [Action] {
        var actions = [
            Action(title: String(localized: "复制 \(branches.count) 个分支名"), systemImage: "doc.on.doc") {
                repository.copyToPasteboard(branches.map(\.displayName).joined(separator: "\n"),
                                            notice: String(localized: "已复制 \(branches.count) 个分支名"))
            },
        ]
        let deletable = repository.deletableBranches(branches)
        if !deletable.isEmpty {
            actions.append(Action(title: String(localized: "删除 \(deletable.count) 个分支…"), systemImage: "trash", danger: true) {
                repository.branchDialog = .deleteMany(branches)
            })
        }
        return actions
    }

    /// 原生右键菜单。
    static func menu(_ actions: [Action], isDisabled: (Action) -> Bool) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for action in actions {
            let item = MenuAction.item(action.title, systemImage: action.systemImage, handler: action.run)
            item.isEnabled = !isDisabled(action)
            menu.addItem(item)
        }
        return menu
    }
}

/// 分支详情的「最近提交」：点一行在本页看这个提交的详情（头部 + 改动文件 | diff，不跳页），
/// 右键复制 SHA / 标题、在图谱中定位、在托管网站查看。
private struct RecentCommitList: View {
    let repository: RepositoryModel
    let commits: [GitCommit]
    let onSelect: (GitCommit) -> Void

    private static let metrics = NativeListMetrics(rowHeight: 28, rowSpacing: 1, inset: UD.Space.xxs + 2)
    private static let titleFont = DrawFont.system(12.5)
    private static let metaFont = DrawFont.system(11)
    private static let shaFont = DrawFont.mono(11)

    var body: some View {
        NativeList(
            sections: [NativeListSection(rows: commits)],
            metrics: Self.metrics,
            row: { commit, _ in Self.row(commit) },
            onClick: { commit, _ in onSelect(commit) },
            menu: { MenuEntry.menu(entries($0)) },
            accessibilityActions: { entries($0).filter { !$0.isSeparator }.map { entry in NativeListAction(title: entry.title) { entry.action?() } } },
            accessibilityLabel: String(localized: "最近提交")
        )
    }

    /// 查看详情 + 历史页的引用类操作（复制 SHA / 标题、在图谱中定位、在托管网站查看）。
    private func entries(_ commit: GitCommit) -> [MenuEntry] {
        [MenuEntry(title: String(localized: "查看提交详情")) { onSelect(commit) }, .separator] + HistoryMenus.referenceEntries(commit, repository: repository)
    }

    private static func row(_ commit: GitCommit) -> NativeRow {
        let author = CommitAuthors.attribution(commit), date = UFormat.relative(commit.author.date)
        return NativeRow(
            items: [
                .text(.init(string: commit.shortSHA, font: shaFont, color: NativeRowInk.text3, priority: 2)),
                .text(.init(string: commit.subject, font: titleFont, color: NativeRowInk.text, priority: 1)),
                .spacer(min: UD.Space.sm),
                .text(.init(string: author, font: metaFont, color: NativeRowInk.text3)),
                .text(.init(string: date, font: metaFont, color: NativeRowInk.text3, width: 72, alignment: .right)),
            ],
            spacing: UD.Space.sm, toolTip: commit.subject,
            accessibility: .init(label: [commit.shortSHA, commit.subject, author, date].joined(separator: "，"), hint: String(localized: "查看此提交的详情")))
    }
}

/// 「最近提交」小标题，读取中转圈。
private final class RecentCommitsHeader: NSView {
    private var observation: UDObservation?

    init(page: BranchesModel) {
        super.init(frame: .zero)
        let title = UDLabel(String(localized: "最近提交"), style: UDTextStyle(size: 11, line: 15, weight: .medium), color: UDNSColor.text3, lines: 1)
        title.markAsHeading()
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        pin(UDDialogStack.row([title, UDDialogStack.spacer(), spinner], spacing: UD.Space.sm), vertical: 0, horizontal: UD.Space.lg)
        observation = UDObservation {
            spinner.isHidden = !page.isLoadingCommits
            if page.isLoadingCommits { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 看提交详情时顶上的一条：返回分支信息与最近提交。
private final class BranchBackBar: NSView {
    private let label = UDLabel(style: UDTextStyle(size: 12, line: 17, weight: .medium), color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let press: PressableView

    init(onBack: @escaping () -> Void) {
        let content = UDDialogStack.row([UDSymbolView("chevron.left", size: 10, weight: .semibold, color: UDNSColor.text2), label], spacing: UD.Space.xs)
        content.heightAnchor.constraint(equalToConstant: 26).isActive = true
        press = PressableView(content, hoverOutset: UD.Space.sm)
        super.init(frame: .zero)
        press.onPress = onBack
        press.toolTip = String(localized: "返回分支信息与最近提交")
        pin(UDDialogStack.row([press, UDDialogStack.spacer()], spacing: 0), vertical: 0, horizontal: UD.Space.lg)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ branch: GitBranch) {
        label.text = String(localized: "\(branch.displayName) 的最近提交")
        press.setAccessibilityLabel(label.text)
    }
}

private struct BranchDetailColumn: View {
    let repository: RepositoryModel

    private var page: BranchesModel { repository.branchesPage }

    var body: some View {
        if page.selectedRefs.count > 1 {
            AppKitPane { BranchSelectionView(repository: repository) }
        } else if let ref = page.selectedRef, let branch = repository.branches.first(where: { $0.refName == ref }) {
            if let commit = page.commitDetail.commit {
                VStack(alignment: .leading, spacing: 0) {
                    AppKitPane(make: { BranchBackBar(onBack: page.closeCommit) }, update: { $0.show(branch) })
                        .frame(height: 40)
                    UDPaneDivider(.horizontal)
                    CommitInspector(repository: repository, detail: page.commitDetail, commit: commit)
                }
            } else {
                VStack(alignment: .leading, spacing: 0) {
                    AppKitBlock(make: { BranchHeaderView(repository: repository) }, update: { $0.show(branch) })
                    UDPaneDivider(.horizontal)
                    AppKitPane { RecentCommitsHeader(page: page) }
                        .frame(height: 32)
                    RecentCommitList(repository: repository, commits: page.recentCommits, onSelect: showCommit)
                }
            }
        } else {
            AppKitPane { PlaceholderView(symbol: "arrow.triangle.branch", title: String(localized: "选择左侧的分支查看详情")) }
        }
    }

    private func showCommit(_ commit: GitCommit) {
        page.showCommit(commit, repository: repository.root, client: repository.client)
    }
}

/// 多选：个数、批量操作和操作提示。
private final class BranchSelectionView: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        let title = UDLabel(style: UDTextStyle(size: 13, line: 18, weight: .medium)), buttons = NSStackView()
        buttons.spacing = UD.Space.sm
        let stack = NSStackView(views: [UDSymbolView("arrow.triangle.branch", size: 26, weight: .light, color: UDNSColor.text4), title, buttons,
                                        UDLabel(String(localized: "⌘ 点击增减、⇧ 点击连选"), style: .note, color: UDNSColor.text3)])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = UD.Space.md
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: widthAnchor, constant: -UD.Space.xl * 2),
        ])
        observation = UDObservation {
            let branches = repository.selectedBranches, isBusy = repository.isBusy
            title.text = String(localized: "已选 \(branches.count) 个分支")
            buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for action in BranchActions.batchActions(repository: repository, branches: branches) {
                let button = UDButtonView(action.title, style: action.danger ? .danger : .secondary, systemImage: action.systemImage, height: 28, onPress: action.run)
                button.isEnabled = !(action.danger && isBusy)
                buttons.addArrangedSubview(button)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 选中分支的信息：名字 + 标记 + 操作，下面几行「标签 + 值」。
private final class BranchHeaderView: BlockView {
    private let repository: RepositoryModel
    private let name = UDLabel(style: .section, yieldsWidth: true)
    private let headChip = UDBadgeView(chip: String(localized: "当前分支"), tint: UDNSColor.success)
    private let remoteChip = UDBadgeView(chip: String(localized: "远端"))
    private let primary = UDButtonView("", height: 28)
    private let more = UDButtonView(String(localized: "更多"), style: .secondary, systemImage: "ellipsis", height: 28)
    private let commit = InfoRow(String(localized: "最新提交"), lines: 2)
    private let date = InfoRow(String(localized: "时间"))
    private let upstream = InfoRow(String(localized: "上游"), truncation: .byTruncatingMiddle)
    private let worktree = InfoRow(String(localized: "工作树"), truncation: .byTruncatingMiddle)
    private let moreMenu = UDDropdownMenu(width: 240, alignment: .trailing) { [] }
    private let branch = DialogState<GitBranch?>(nil)
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        self.repository = repository
        super.init(frame: .zero)
        name.isSelectable = true
        name.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        more.onPress = { [weak self] in self.map { $0.moreMenu.toggle(from: $0.more) } }
        let title = UDDialogStack.row([name, headChip, remoteChip, UDDialogStack.spacer(), primary, more], spacing: UD.Space.sm)
        pin(UDDialogStack.group([title, commit, date, upstream, worktree], spacing: UD.Space.sm), inset: UD.Space.lg)
        observation = UDObservation { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ branch: GitBranch) { if branch != self.branch.value { self.branch.value = branch } }

    private func render() {
        guard let branch = branch.value else { return }
        name.text = branch.displayName
        headChip.isHidden = !branch.isHead
        remoteChip.isHidden = !branch.isRemote
        commit.value = "\(String(branch.sha.prefix(10)))  \(branch.subject)"
        date.value = branch.committerDate.map { "\(UFormat.dateTime($0)) · \(branch.authorName)" }
        upstream.value = branch.upstream.map { [$0, Self.text(branch.tracking)].compactMap(\.self).joined(separator: "  ") }
        worktree.value = repository.worktreeCheckingOut(branch).map {
            String(localized: "已在「\($0.displayName)」中检出 · \(RepositoryListItem.abbreviatingHome($0.path))")
        }

        let actions = BranchActions.actions(repository: repository, branch: branch), isBusy = repository.isBusy
        let main = actions.first.flatMap { ["arrow.uturn.right", "arrow.down.right.circle"].contains($0.systemImage) ? $0 : nil }
        primary.isHidden = main == nil
        primary.isEnabled = !isBusy
        if let main {
            primary.title = main.title
            primary.systemImage = main.systemImage
            primary.onPress = main.run
        }
        let rest = main == nil ? actions : Array(actions.dropFirst())
        more.isHidden = rest.isEmpty
        moreMenu.items = {
            rest.map { UDMenuItem(label: $0.title, systemImage: $0.systemImage, danger: $0.danger, action: isBusy ? nil : $0.run) }
        }
        heightChanged()
    }

    private static func text(_ tracking: GitBranch.Tracking) -> String? {
        switch tracking {
        case .none: nil
        case .gone: String(localized: "上游已删除")
        case .aheadBehind(let ahead, let behind): AheadBehindLabel.text(ahead: ahead, behind: behind) ?? String(localized: "已同步")
        }
    }

    /// 「标签 + 值」一行；值为 nil 时整行不占位。
    private final class InfoRow: NSView {
        var value: String? {
            didSet {
                label.text = value ?? ""
                label.toolTip = value
                isHidden = value == nil
            }
        }
        private let label: UDLabel

        init(_ title: String, lines: Int = 1, truncation: NSLineBreakMode = .byTruncatingTail) {
            label = UDLabel(style: .note, color: UDNSColor.text2, lines: lines, truncation: truncation, yieldsWidth: true)
            label.isSelectable = true
            super.init(frame: .zero)
            let caption = UDLabel(title, style: .label, color: UDNSColor.text3, lines: 1)
            caption.widthAnchor.constraint(equalToConstant: 56).isActive = true
            let row = UDDialogStack.row([caption, label], spacing: UD.Space.sm)
            row.alignment = .firstBaseline
            pin(row)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}
