import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// Changes 页：左栏按「冲突 / 已暂存 / 未暂存 / 未跟踪」分区的文件列表（可多选、可过滤）+「已储藏的改动」条
/// （当前分支有储藏时）+ 底部提交编辑区与「撤销上一次提交」，右栏是选中文件的 diff（可按行 / 按 hunk 暂存、
/// 取消暂存、丢弃）、冲突处理面板，或多选时的批量操作摘要。
struct ChangesView: View {
    let repository: RepositoryModel

    var body: some View {
        HStack(spacing: 0) {
            // 栏宽由外面定：不让 `HStack` 按几种宽度反复问，提交框每多量一个宽度都要多解一遍约束。
            LayoutBarrier {
                VStack(spacing: 0) {
                    AppKitPane { ChangesListView(repository: repository) }
                        .id(ObjectIdentifier(repository))
                    let stashed = repository.currentBranchStashes
                    if let latest = stashed.first {
                        UDPaneDivider(.horizontal)
                        AppKitBlock(make: { StashedChangesStrip(repository: repository) }, update: { $0.show(latest, count: stashed.count) })
                    }
                    UDPaneDivider(.horizontal)
                    CommitEditor(repository: repository, draft: repository.changes.draft)
                    if let commit = repository.undoableCommit {
                        UDPaneDivider(.horizontal)
                        AppKitBlock(make: { UndoCommitStrip(repository: repository) }, update: { $0.show(commit) })
                    }
                }
            }
            .resizablePane(.changesList)
            LayoutBarrier { ChangesDiffColumn(repository: repository) }
        }
    }
}

// MARK: - 文件列表

/// 左栏上半：标题 + 数量 + 更多、过滤条、提示、文件列表（或载入中 / 没有改动 / 全被过滤掉）。
private final class ChangesListView: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        let changes = repository.changes
        let count = UDBadgeView(count: 0), filtered = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        let menu = UDDropdownMenu(width: 200, alignment: .trailing) { Self.menuItems(repository) }
        let more = UDIconButtonView(systemImage: "ellipsis", side: 24, accessibilityName: String(localized: "更多操作"))
        more.toolTip = String(localized: "更多操作")
        more.onPress = { [weak more] in more.map(menu.toggle(from:)) }
        let filterBar = ChangesFilterBar(changes: changes)
        let column = ListColumnView(header: [UDLabel(String(localized: "更改"), style: .emphasis, lines: 1), count, filtered, UDDialogStack.spacer(), more],
                                    blocks: [filterBar, WorkspaceNoticesView(repository: repository)])
        pin(column)
        observation = UDObservation {
            let isFiltering = changes.filter.isActive
            count.text = String(changes.totalCount)
            count.isHidden = isFiltering || changes.totalCount == 0
            filtered.text = "\(changes.visibleCount) / \(changes.totalCount)"
            filtered.isHidden = !isFiltering
            more.isHidden = changes.sections.isEmpty
            filterBar.isHidden = changes.sections.isEmpty && !isFiltering
            if repository.status == nil {
                column.show("loading") { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
            } else if changes.sections.isEmpty {
                column.show("clean") { PlaceholderView(symbol: "checkmark.circle", title: String(localized: "工作区没有改动")) }
            } else if changes.visibleSections.isEmpty {
                // 有改动但全被过滤掉了：和「工作区没有改动」分开说（U14）。
                column.show("filtered") {
                    PlaceholderView(symbol: "line.3.horizontal.decrease.circle", title: String(localized: "没有符合过滤条件的文件"),
                                    button: UDButtonView(String(localized: "清除过滤"), style: .ghost, height: 28) { changes.clearFilter() })
                }
            } else {
                column.showList(ChangesTreeList(repository: repository))
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func menuItems(_ repository: RepositoryModel) -> [UDMenuItem] {
        let kinds = Set(repository.changes.sections.map(\.kind))
        var items: [UDMenuItem] = []
        if kinds.contains(.unstaged) || kinds.contains(.untracked) {
            items.append(UDMenuItem(label: String(localized: "全部暂存"), systemImage: "plus.square.on.square") { repository.stageAll() })
        }
        if kinds.contains(.staged) {
            items.append(UDMenuItem(label: String(localized: "全部取消暂存"), systemImage: "minus.square") { repository.unstageAll() })
        }
        if !kinds.contains(.conflicted) {
            items.append(UDMenuItem(label: String(localized: "储藏改动…"), systemImage: "tray.and.arrow.down", kbd: "⇧⌘S") {
                repository.presentStashComposer()
            })
        }
        if kinds.contains(.unstaged) || kinds.contains(.untracked) {
            items.append(.divider())
            items.append(UDMenuItem(label: String(localized: "丢弃全部未暂存的改动…"), systemImage: "trash", danger: true) { repository.confirmDiscardAll() })
        }
        return items
    }
}

/// 列表上方的过滤条：路径子串（不分大小写）+ 选项下拉（分区 / 改动类型）。⌘L 聚焦，Esc 清空。
private final class ChangesFilterBar: NSView {
    private var observations: [UDObservation] = []

    init(changes: ChangesModel) {
        super.init(frame: .zero)
        let search = UDSearchFieldView(placeholder: String(localized: "过滤文件"), showsHotkeyChip: false) { changes.filterText = $0 }
        search.toolTip = String(localized: "按路径过滤（不区分大小写，⌘L）；按 Esc 清除")
        search.setAccessibilityIdentifier("changes-filter")
        search.onCancel = { changes.clearFilter() }
        let menu = UDDropdownMenu(width: 180, alignment: .trailing) { Self.optionItems(changes) }
        let options = UDIconButtonView(systemImage: "line.3.horizontal.decrease.circle", accessibilityName: String(localized: "过滤选项"))
        options.toolTip = String(localized: "过滤选项")
        options.onPress = { [weak options] in options.map(menu.toggle(from:)) }
        pin(UDDialogStack.row([search, options], spacing: UD.Space.xs))
        var lastRequest = changes.filterFocusRequest
        observations = [
            UDObservation {
                search.text = changes.filterText
                let isOn = !changes.filter.options.isEmpty
                options.systemImage = isOn ? "line.3.horizontal.decrease.circle.fill" : "line.3.horizontal.decrease.circle"
                options.style = isOn ? .filled : .plain
            },
            UDObservation {
                guard changes.filterFocusRequest != lastRequest else { return }
                lastRequest = changes.filterFocusRequest
                search.focus()
            },
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func optionItems(_ changes: ChangesModel) -> [UDMenuItem] {
        var items: [UDMenuItem] = []
        for option in ChangeFilterOption.allCases {
            if option == .added { items.append(.divider()) }
            items.append(UDMenuItem(label: option.title, active: changes.filter.options.contains(option)) {
                changes.toggleFilterOption(option)
            })
        }
        if changes.filter.isActive {
            items.append(.divider())
            items.append(UDMenuItem(label: String(localized: "清除过滤"), systemImage: "xmark.circle") { changes.clearFilter() })
        }
        return items
    }
}

/// 更改列表的分区标题：数量和「全部暂存 / 全部取消暂存」。按分区现查：列表只在行变了时才换组标题，这里自己跟着模型走。
final class ChangeSectionHeader: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel, kind: ChangeSection) {
        super.init(frame: .zero)
        let items = { repository.changes.visibleSections.first { $0.kind == kind }?.items ?? [] }
        let action: QuietTextButton? = switch kind {
        case .staged: QuietTextButton(String(localized: "全部取消暂存")) { repository.unstage(items()) }
        case .unstaged, .untracked: QuietTextButton(String(localized: "全部暂存")) { repository.stage(items()) }
        case .conflicted: nil
        }
        let header = ListSectionHeader(kind.title, trailing: action.map { [$0] } ?? [])
        pin(header)
        observation = UDObservation { [weak header] in header?.count = items().count }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 文件行的操作：「…」下拉与右键菜单共用一份（U9），也挂成行的命名无障碍动作（U8）。
enum ChangeRowActions {
    struct Action {
        var title: String
        var systemImage: String = ""
        var danger = false
        var isDivider = false
        /// 非空时这一项是二级菜单（右键菜单展开成原生子菜单，照 Desktop 的「Ignore Folder」）。`UDMenu` 没有子菜单，
        /// 「…」下拉和无障碍动作里平铺成 `flattened` 的叶子项。
        var children: [Action] = []
        /// 平铺时的完整标题：子菜单项单看标题不够（「a/」平铺成「忽略文件夹 a/」）；nil 时用 `title`。
        var flatTitle: String?
        var run: () -> Void = {}

        static let divider = Action(title: "", isDivider: true)
    }

    /// 子菜单展开成叶子项（标题换成 `flatTitle`），给 `UDMenu` 与无障碍动作用。
    static func flattened(_ actions: [Action]) -> [Action] {
        actions.flatMap { action in
            action.children.isEmpty
                ? [action]
                : action.children.map { child in
                    var leaf = child
                    leaf.title = child.flatTitle ?? child.title
                    leaf.flatTitle = nil
                    return leaf
                }
        }
    }

    /// 多选的批量操作：暂存 / 取消暂存 / 丢弃（先确认、先备份、10 秒可撤销）/ 储藏所选（开「储藏改动」弹窗，
    /// 预先只勾选中的文件）/ 忽略 / 复制路径。每项只作用于选中里适用的那部分（比如「暂存」跳过已暂存分区的行）。
    static func batchActions(repository: RepositoryModel, items: [ChangeItem]) -> [Action] {
        let untracked = items.filter { $0.section == .untracked }
        var actions = primaryActions(repository: repository, items: items)
        actions.append(.divider)
        // 有未解决的冲突时 git 不让储藏（带路径也不行），不给这一项。
        if items.contains(where: { $0.section != .conflicted }), !repository.hasUnresolvedConflicts {
            actions.append(Action(title: String(localized: "储藏所选文件…"), systemImage: "tray.and.arrow.down") {
                repository.presentStashComposer(preselecting: items)
            })
        }
        if !untracked.isEmpty {
            actions.append(Action(title: String(localized: "忽略 \(untracked.count) 个未跟踪文件"), systemImage: "eye.slash") {
                repository.ignore(patterns: untracked.map { GitIgnoreRule.pattern(forPath: $0.path) })
            })
            // 选中的未跟踪文件在同一个文件夹下（比如 `.claude/worktrees/` 里的几个嵌套仓库）：可以直接忽略那个文件夹。
            if untracked.count > 1 {
                actions += ignoreFolderMenu(repository: repository, folders: GitIgnoreRule.commonFolders(of: untracked.map(\.path)))
            }
        }
        actions.append(Action(title: String(localized: "复制 \(items.count) 个路径"), systemImage: "doc.on.doc") { repository.copyPaths(items) })
        return actions
    }

    /// 批量操作里的主要几项：暂存 / 取消暂存 / 标记已解决 / 丢弃。多选与目录的摘要（diff 区）把它们放成按钮；
    /// 单独算，摘要每次重画不用连带算其余项（「忽略文件夹 ▸」要切开每条未跟踪路径）。
    static func primaryActions(repository: RepositoryModel, items: [ChangeItem]) -> [Action] {
        let stageable = items.filter { $0.section == .unstaged || $0.section == .untracked }
        let staged = items.filter { $0.section == .staged }
        let conflicted = items.filter { $0.section == .conflicted }
        var actions: [Action] = []
        if !stageable.isEmpty {
            actions.append(Action(title: String(localized: "暂存 \(stageable.count) 个文件"), systemImage: "plus.square.on.square") {
                repository.stage(stageable)
            })
        }
        if !staged.isEmpty {
            actions.append(Action(title: String(localized: "取消暂存 \(staged.count) 个文件"), systemImage: "minus.square") {
                repository.unstage(staged)
            })
        }
        if !conflicted.isEmpty {
            actions.append(Action(title: String(localized: "标记 \(conflicted.count) 个冲突文件为已解决"), systemImage: "checkmark.circle") {
                repository.markResolved(conflicted)
            })
        }
        if !stageable.isEmpty {
            actions.append(Action(title: String(localized: "丢弃 \(stageable.count) 个文件的改动…"), systemImage: "arrow.uturn.backward", danger: true) {
                repository.confirmDiscard(stageable)
            })
        }
        return actions
    }

    /// 单个文件的操作。
    static func actions(repository: RepositoryModel, item: ChangeItem) -> [Action] {
        var actions: [Action] = []
        switch item.section {
        case .conflicted:
            actions += ConflictActions.actions(repository: repository, item: item)
        case .staged:
            actions.append(Action(title: String(localized: "取消暂存"), systemImage: "minus.square") { repository.unstage([item]) })
            actions += stashAction(repository: repository, item: item)
        case .unstaged:
            actions.append(Action(title: String(localized: "暂存"), systemImage: "plus.square") { repository.stage([item]) })
            actions += stashAction(repository: repository, item: item)
            actions.append(Action(title: String(localized: "丢弃改动…"), systemImage: "arrow.uturn.backward", danger: true) { repository.confirmDiscard([item]) })
        case .untracked:
            actions.append(Action(title: String(localized: "暂存"), systemImage: "plus.square") { repository.stage([item]) })
            actions += stashAction(repository: repository, item: item)
            // 未跟踪的嵌套仓库 / 空目录以 `dir/` 出现在 status 里，规则同样是 `/dir/`。
            let isFolder = item.path.hasSuffix("/")
            actions.append(Action(title: isFolder ? String(localized: "忽略此文件夹") : String(localized: "忽略此文件"), systemImage: "eye.slash") {
                repository.ignore(pattern: GitIgnoreRule.pattern(forPath: item.path))
            })
            if !isFolder, let pattern = GitIgnoreRule.pattern(forExtensionOf: item.path) {
                actions.append(Action(title: String(localized: "忽略所有 \(pattern) 文件"), systemImage: "eye.slash") {
                    repository.ignore(pattern: pattern)
                })
            }
            actions += ignoreFolderMenu(repository: repository, folders: GitIgnoreRule.folders(containing: item.path))
            actions.append(Action(title: String(localized: "移到废纸篓…"), systemImage: "trash", danger: true) { repository.confirmDiscard([item]) })
        }
        if item.section != .conflicted, let submodule = repository.submodules.first(where: { $0.path == item.path }) {
            actions.append(.divider)
            actions.append(Action(title: String(localized: "打开子模块"), systemImage: "shippingbox") { repository.openSubmodule(path: submodule.path) })
            actions.append(Action(title: String(localized: "更新子模块到记录的提交"), systemImage: "arrow.down.circle") {
                repository.updateSubmodules(paths: [submodule.path])
            })
        }
        actions.append(.divider)
        // Finder / 默认应用 / 编辑器 / 复制路径 / 复制相对路径：与历史 / 储藏 / 图谱的文件行同一份（`FileRowMenu`）。
        actions += FileRowMenu.actions(repository: repository, path: item.path, inWorkingTree: item.entry.worktree != .deleted)
        return actions
    }

    /// 「忽略文件夹 ›」：照 Desktop 的「Ignore Folder」子菜单，列出各级上层文件夹，从仓库根往下；点一项写入
    /// `/a/b/`（从根锚定、只匹配目录）。没有上层文件夹（文件就在仓库根）时不给这一项。
    private static func ignoreFolderMenu(repository: RepositoryModel, folders: [String]) -> [Action] {
        guard !folders.isEmpty else { return [] }
        let children = folders.map { folder in
            Action(title: folder, systemImage: "folder", flatTitle: String(localized: "忽略文件夹 \(folder)")) {
                repository.ignore(pattern: GitIgnoreRule.pattern(forPath: folder))
            }
        }
        return [Action(title: String(localized: "忽略文件夹"), systemImage: "folder.badge.minus", children: children)]
    }

    /// 「储藏此文件…」：开「储藏改动」弹窗，预先只勾这一个文件。有未解决的冲突时 git 不让储藏，不给。
    private static func stashAction(repository: RepositoryModel, item: ChangeItem) -> [Action] {
        guard !repository.hasUnresolvedConflicts else { return [] }
        return [Action(title: String(localized: "储藏此文件…"), systemImage: "tray.and.arrow.down") {
            repository.presentStashComposer(preselecting: [item])
        }]
    }

    static func menuItems(_ actions: [Action]) -> [UDMenuItem] {
        flattened(actions).map { action in
            action.isDivider
                ? .divider()
                : UDMenuItem(label: action.title, systemImage: action.systemImage, danger: action.danger, action: action.run)
        }
    }
}

/// 冲突文件的操作（行菜单）。
enum ConflictActions {
    static func actions(repository: RepositoryModel, item: ChangeItem) -> [ChangeRowActions.Action] {
        typealias Action = ChangeRowActions.Action
        let rebasing = repository.operationState?.kind == .rebase
        return [
            Action(title: String(localized: "用默认应用打开"), systemImage: "pencil.and.outline") { repository.openFile(path: item.path) },
            Action(title: String(localized: "用合并工具打开"), systemImage: "arrow.triangle.merge") { repository.openInMergeTool(item) },
            .divider,
            Action(title: rebasing ? String(localized: "使用上游的版本（ours）") : String(localized: "使用当前分支的版本（ours）"), systemImage: "arrow.left.square") {
                repository.resolveConflict(item, side: .ours)
            },
            Action(title: rebasing ? String(localized: "使用正在变基的提交（theirs）") : String(localized: "使用合并进来的版本（theirs）"), systemImage: "arrow.right.square") {
                repository.resolveConflict(item, side: .theirs)
            },
            Action(title: String(localized: "标记为已解决"), systemImage: "checkmark.circle") { repository.markResolved([item]) },
        ]
    }
}

// MARK: - 撤销上一次提交

/// 提交区下方的「刚刚提交」条（照 Desktop `undo-commit.tsx`）：最近一次本地提交的标题与时间 + 「撤销」。
/// 只在 HEAD 还没推到上游、不是合并提交时出现（`ChangesModel.undoableCommit`）。
private final class UndoCommitStrip: BlockView {
    private let time = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let subject = UDLabel(style: .note, color: UDNSColor.text, lines: 1, yieldsWidth: true)
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        let undo = UDButtonView(String(localized: "撤销"), style: .secondary, height: 28) { repository.undoLastCommit() }
        undo.setAccessibilityIdentifier("undo-last-commit")
        pin(UDDialogStack.row([UDDialogStack.group([time, subject], spacing: 1), undo], spacing: UD.Space.sm), vertical: UD.Space.sm, horizontal: UD.Space.md)
        observation = UDObservation {
            undo.isEnabled = !repository.isBusy
            undo.toolTip = repository.isBusy
                ? String(localized: "仓库正在更新，暂时不能撤销")
                : String(localized: "撤销此提交：改动回到暂存区，提交说明填回编辑区（10 秒内可再次撤销）")
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ commit: GitCommit) {
        time.text = String(localized: "提交于 \(UFormat.relative(commit.author.date))")
        subject.text = commit.subject
        subject.toolTip = commit.subject
    }
}

// MARK: - 已储藏的改动

/// 文件列表与提交区之间的「已储藏的改动」条（照 Desktop 更改列表底部的 Stashed Changes）：当前分支上最近的那个
/// 储藏——点开去储藏页看内容，「恢复」直接放回工作区。别的分支上做的储藏不在这里出现（储藏页都有）。
private final class StashedChangesStrip: BlockView {
    private let repository: RepositoryModel
    private let badge = UDBadgeView(count: 0)
    private let detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let link: PressableView
    private let restore = UDButtonView(String(localized: "恢复"), style: .secondary, height: 28)
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        self.repository = repository
        let title = UDDialogStack.row([
            UDLabel(String(localized: "已储藏的改动"), style: UDTextStyle(size: 12, line: 17, weight: .medium), lines: 1), badge, UDDialogStack.spacer(),
        ], spacing: UD.Space.xs)
        link = PressableView(UDDialogStack.row([
            UDSymbolView("tray.full", size: 12, color: UDNSColor.text3), UDDialogStack.group([title, detail], spacing: 1),
        ], spacing: UD.Space.sm))
        super.init(frame: .zero)
        link.setAccessibilityIdentifier("stashed-changes")
        restore.setAccessibilityIdentifier("restore-stashed-changes")
        pin(UDDialogStack.row([link, restore], spacing: UD.Space.sm), vertical: UD.Space.sm, horizontal: UD.Space.md)
        observation = UDObservation { [weak self] in
            guard let self else { return }
            restore.isEnabled = !repository.isBusy
            restore.toolTip = repository.isBusy
                ? String(localized: "仓库正在更新，暂时不能恢复")
                : String(localized: "把储藏的改动放回工作区并删除这个储藏（有冲突时储藏保留）")
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// - Parameters:
    ///   - entry: 当前分支最近的储藏。
    ///   - count: 当前分支一共几个储藏。
    func show(_ entry: GitStashEntry, count: Int) {
        badge.text = String(count)
        badge.isHidden = count < 2
        // 「重构登录页 · 3 分钟前」
        detail.text = [entry.displayMessage, entry.date.map { UFormat.relative($0) }].compactMap { $0 }.joined(separator: " · ")
        link.onPress = { [repository] in repository.showStash(entry) }
        link.toolTip = count > 1
            ? String(localized: "当前分支有 \(count) 个储藏，点击前往「储藏」页查看最近一个")
            : String(localized: "点击前往「储藏」页查看此储藏的内容")
        link.setAccessibilityLabel(String(localized: "已储藏的改动：\(entry.displayMessage)"))
        restore.onPress = { [repository] in repository.applyStash(entry, pop: true) }
    }
}

extension ChangeClick {
    /// 点击时按住的修饰键：⌘ 优先于 ⇧（同时按住时按增减处理，同 Finder）。
    init(modifiers: NSEvent.ModifierFlags) {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        if flags.contains(.command) {
            self = .toggle
        } else if flags.contains(.shift) {
            self = .extend
        } else {
            self = .plain
        }
    }
}

// MARK: - diff 区

private struct ChangesDiffColumn: View {
    let repository: RepositoryModel

    private var changes: ChangesModel { repository.changes }

    var body: some View {
        // 工作区一个改动都没有：换成「没有本地改动」+ 建议卡片（有改动但没选文件时仍是「选择左侧的文件」）。
        if repository.status != nil, changes.sections.isEmpty {
            NoChangesView(repository: repository)
        } else {
            diffColumn
        }
    }

    /// 单个文件：diff 工具条一行放下文件标题、diff 控件与暂存 / 丢弃按钮（没有单独的标题行）。
    /// 多选 / 冲突时没有 diff，只留一行标题。
    private var diffColumn: some View {
        VStack(alignment: .leading, spacing: UD.Space.sm) {
            if changes.selectedIDs.count > 1 {
                VStack(alignment: .leading, spacing: UD.Space.xs) {
                    let count = changes.selectedIDs.count
                    AppKitIntrinsic(make: { UDLabel(style: UDTextStyle(size: 12.5, line: 17, weight: .medium), lines: 1) },
                               update: { $0.text = String(localized: "已选 \(count) 个文件") })
                        .frame(height: DiffToolbarMetrics.rowHeight)
                    let items = changes.selectedItems
                    ChangesSelectionSummary(repository: repository, items: items, systemImage: "doc.on.doc",
                                            title: String(localized: "已选 \(items.count) 个文件"),
                                            breakdown: ChangesSelectionSummary.sectionBreakdown(items),
                                            hint: String(localized: "⌘ 点击增减、⇧ 点击连选；右键可储藏、忽略或复制路径"))
                }
            } else if let folder = changes.selectedFolder {
                ChangesFolderSummary(repository: repository, folder: folder)
            } else if let item = changes.selectedItem, item.section == .conflicted {
                VStack(alignment: .leading, spacing: UD.Space.xs) {
                    AppKitPane(make: { DiffTitleView() }, update: { $0.show(DiffToolbarHeader(item: item)) })
                        .frame(height: DiffToolbarMetrics.rowHeight)
                    AppKitPane { ConflictPanel(repository: repository, item: item) }
                        .id(item.id)
                }
            } else {
                DiffContentView(
                    slot: changes.diff,
                    onForceLoad: { changes.diff.forceLoad(client: repository.client) },
                    selection: changes.diffSelection,
                    actions: lineActions,
                    submoduleActions: .repository(repository),
                    header: DiffToolbarHeader(item: changes.selectedItem),
                    toolbarActions: changes.selectedItem.map(fileActions) ?? []
                )
                if changes.selectedItem != nil, case .loaded(.text(let layout)) = changes.diff.state {
                    lineActionBar(layout)
                }
            }
        }
        .padding(UD.Space.md)
    }

    private var lineActions: DiffLineActions? {
        guard let item = changes.selectedItem else { return nil }
        var actions = DiffLineActions { [weak repository] action, lines in
            repository?.applyLines(lines, action: action)
            repository?.changes.diffSelection.clear()
        }
        switch item.section {
        case .unstaged, .untracked:
            actions.canStage = true
            actions.canDiscard = true
        case .staged:
            actions.canUnstage = true
        case .conflicted:
            return nil
        }
        return actions
    }

    /// 工具条最右的文件级操作（与行右键的「暂存」等同一组动作，只放主要的几项）。
    private func fileActions(_ item: ChangeItem) -> [DiffToolbarAction] {
        let busy = repository.isBusy
        switch item.section {
        case .staged:
            return [DiffToolbarAction(title: String(localized: "取消暂存文件"), systemImage: "minus.square", disabled: busy) {
                repository.unstage([item])
            }]
        case .unstaged, .untracked:
            return [
                DiffToolbarAction(title: String(localized: "丢弃文件…"), systemImage: "arrow.uturn.backward", style: .ghost, disabled: busy) {
                    repository.confirmDiscard([item])
                },
                DiffToolbarAction(title: String(localized: "暂存文件"), systemImage: "plus.square", disabled: busy) { repository.stage([item]) },
            ]
        case .conflicted:
            return []
        }
    }

    /// diff 下方的按行操作栏：选中了改动行时出现操作按钮；忽略空白时写清为什么不能按行操作（M6）；
    /// 都没有时整栏不显示（不放操作提示）。
    @ViewBuilder
    private func lineActionBar(_ layout: DiffLayout) -> some View {
        let lines = changes.diffSelection.lineIDs(in: layout), block = layout.lineStagingBlock
        if block != nil || !lines.isEmpty {
            // 忽略空白时按行操作生成的补丁对不上真实内容：不给按钮，写清原因。
            AppKitPane(make: { DiffLineActionBar() },
                       update: { $0.show(blocked: block?.message, lines: lines, actions: lineActions, isBusy: repository.isBusy) })
                .frame(height: 26)
        }
    }
}

/// 多选与目录行代替 diff 的摘要：图标、标题、分类计数，给出与右键相同的主要批量操作（U9），再加一行提示。
/// 按钮只放暂存 / 取消暂存 / 标记已解决 / 丢弃（`ChangeRowActions.primaryActions`），其余在右键里。
struct ChangesSelectionSummary: View {
    let repository: RepositoryModel
    let items: [ChangeItem]
    let systemImage: String
    let title: String
    /// 分类计数（「已暂存 2 · 未暂存 3」）；空串不显示。
    let breakdown: String
    let hint: String

    var body: some View {
        AppKitPane(make: { ChangesSelectionSummaryView(repository: repository, systemImage: systemImage) },
                            update: { $0.show(items, title: title, breakdown: breakdown, hint: hint) })
            .id(systemImage)
    }

    /// 多选：按分区计数（「已暂存 2 · 未暂存 3」）。
    static func sectionBreakdown(_ items: [ChangeItem]) -> String {
        var counts: [ChangeSection: Int] = [:]
        for item in items { counts[item.section, default: 0] += 1 }
        return ChangeSection.allCases.compactMap { kind in counts[kind].map { "\(kind.title) \($0)" } }
            .joined(separator: " · ")
    }

    /// 目录：按改动类型计数（「新增 2 · 修改 3 · 删除 1」，冲突不计类型）。
    static func kindBreakdown(_ items: [ChangeItem]) -> String {
        var counts: [ChangeKind: Int] = [:]
        for item in items {
            if let kind = ChangeKind(code: item.code) { counts[kind, default: 0] += 1 }
        }
        return ChangeKind.allCases.compactMap { kind in counts[kind].map { "\(kind.title) \($0)" } }
            .joined(separator: " · ")
    }
}

private final class ChangesSelectionSummaryView: NSView {
    private let repository: RepositoryModel
    private let title = UDLabel(style: UDTextStyle(size: 14, line: 20, weight: .semibold))
    private let breakdown = UDLabel(style: .note, color: UDNSColor.text3)
    private let buttons = NSStackView()
    private let hint = UDLabel(style: .label, color: UDNSColor.text3)
    private let items = DialogState<[ChangeItem]>([])
    private var observation: UDObservation?

    init(repository: RepositoryModel, systemImage: String) {
        self.repository = repository
        super.init(frame: .zero)
        for label in [title, breakdown, hint] { label.alignment = .center }
        buttons.spacing = UD.Space.sm
        let stack = NSStackView(views: [UDSymbolView(systemImage, size: 28, weight: .light, color: UDNSColor.text4), title, breakdown, buttons, hint])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = UD.Space.md
        let body = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: body.centerXAnchor), stack.centerYAnchor.constraint(equalTo: body.centerYAnchor),
            stack.widthAnchor.constraint(lessThanOrEqualTo: body.widthAnchor, constant: -UD.Space.xl * 2),
        ])
        pin(WellView(body))
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let isBusy = repository.isBusy
            buttons.arrangedSubviews.forEach { $0.removeFromSuperview() }
            for action in ChangeRowActions.primaryActions(repository: repository, items: items.value) {
                let button = UDButtonView(action.title, style: action.danger ? .ghost : .secondary, height: 28, onPress: action.run)
                button.isEnabled = !isBusy
                buttons.addArrangedSubview(button)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ items: [ChangeItem], title: String, breakdown: String, hint: String) {
        self.title.text = title
        self.breakdown.text = breakdown
        self.breakdown.isHidden = breakdown.isEmpty
        self.hint.text = hint
        if items != self.items.value { self.items.value = items }
    }
}

/// 冲突文件的处理面板（代替 diff）：标题跟着冲突标记的剩余处数变（外部编辑器改完即更新），
/// 标记都清掉后「标记为已解决」是主按钮；还有标记时按它先确认。
private final class ConflictPanel: NSView {
    private let repository: RepositoryModel
    private let item: ChangeItem
    private var observation: UDObservation?

    init(repository: RepositoryModel, item: ChangeItem) {
        self.repository = repository
        self.item = item
        super.init(frame: .zero)
        let ready = UDSymbolView("checkmark.circle.fill", size: 18, color: UDNSColor.success)
        let pending = UDSymbolView("exclamationmark.triangle.fill", size: 18, color: UDNSColor.caution)
        let headlineLabel = UDLabel(style: UDTextStyle(size: 14, line: 20, weight: .semibold), yieldsWidth: true)
        headlineLabel.cell?.setAccessibilityIdentifier("conflict-panel-headline")
        let guidanceLabel = UDLabel(style: .note, color: UDNSColor.text2)
        let title = UDDialogStack.row([
            ready, pending, UDDialogStack.group([headlineLabel, UDLabel(kindDescription, style: .note, color: UDNSColor.text2)], spacing: 2),
        ], spacing: UD.Space.sm)
        let resolved = UDButtonView(String(localized: "标记为已解决"), systemImage: "checkmark") { repository.markResolved([item]) }
        let markEarly = UDButtonView(String(localized: "标记为已解决"), style: .secondary, systemImage: "checkmark") { repository.markResolved([item]) }
        let editor = UDButtonView(String(localized: "用编辑器打开"), style: .secondary, systemImage: "chevron.left.forwardslash.chevron.right") { repository.openInExternalEditor(path: item.path) }
        let defaultApp = UDButtonView(String(localized: "用默认应用打开"), style: .secondary, systemImage: "pencil.and.outline") { repository.openFile(path: item.path) }
        let mergeTool = UDButtonView(String(localized: "用合并工具打开"), style: .secondary, systemImage: "arrow.triangle.merge") { repository.openInMergeTool(item) }
        let ours = UDButtonView("", style: .secondary) { repository.resolveConflict(item, side: .ours) }
        let theirs = UDButtonView("", style: .secondary) { repository.resolveConflict(item, side: .theirs) }
        let resolvedRow = UDDialogStack.row([resolved, UDDialogStack.spacer()], spacing: UD.Space.sm)
        let stack = UDDialogStack.group([
            title, guidanceLabel, resolvedRow,
            UDDialogStack.row([editor, defaultApp, mergeTool, UDDialogStack.spacer()], spacing: UD.Space.sm),
            UDDialogStack.row([ours, theirs, markEarly, UDDialogStack.spacer()], spacing: UD.Space.sm),
        ], spacing: UD.Space.lg)
        let body = NSView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        body.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: body.leadingAnchor, constant: UD.Space.xl), stack.trailingAnchor.constraint(equalTo: body.trailingAnchor, constant: -UD.Space.xl),
            stack.topAnchor.constraint(equalTo: body.topAnchor, constant: UD.Space.xl),
        ])
        pin(WellView(body))
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let progress = progress
            ready.isHidden = !progress.isReady
            pending.isHidden = progress.isReady
            headlineLabel.text = headline
            guidanceLabel.text = guidance
            resolvedRow.isHidden = !progress.isReady
            markEarly.isHidden = progress.isReady
            markEarly.style = progress == .manual ? .primary : .secondary
            ours.title = oursTitle
            theirs.title = theirsTitle
            for button in [resolved, markEarly, editor, defaultApp, mergeTool, ours, theirs] { button.isEnabled = !repository.isBusy }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var progress: ConflictProgress { repository.changes.conflictProgress(for: item.path) }

    private var headline: String {
        switch progress {
        case .markers(0): String(localized: "冲突标记已全部处理")
        case .markers(let count): String(localized: "还有 \(count) 处冲突")
        case .manual: String(localized: "此文件有冲突")
        }
    }

    private var guidance: String {
        switch progress {
        case .markers(0):
            String(localized: "确认内容无误后标记为已解决；直接「继续」或提交时也会自动标记。")
        case .markers:
            String(localized: "在编辑器中处理冲突标记（<<<<<<< / ======= / >>>>>>>），保存后此处自动更新；也可以直接选用一侧的版本。")
        case .manual:
            String(localized: "此类冲突没有可编辑的冲突标记：选用一侧的版本，或处理好文件后标记为已解决。")
        }
    }

    private var rebasing: Bool { repository.operationState?.kind == .rebase }
    private var oursTitle: String { rebasing ? String(localized: "使用上游的版本") : String(localized: "使用当前分支的版本") }
    private var theirsTitle: String { rebasing ? String(localized: "使用正在变基的提交") : String(localized: "使用合并进来的版本") }

    private var kindDescription: String {
        guard case .unmerged(let kind) = item.entry.kind else { return "" }
        switch kind {
        case .bothModified: return String(localized: "双方都修改了")
        case .bothAdded: return String(localized: "双方都新增了")
        case .bothDeleted: return String(localized: "双方都删除了")
        case .addedByUs: return String(localized: "只在当前分支新增")
        case .addedByThem: return String(localized: "只在合并进来的一边新增")
        case .deletedByUs: return String(localized: "当前分支删除了，另一边修改了")
        case .deletedByThem: return String(localized: "另一边删除了，当前分支修改了")
        }
    }
}

extension DiffToolbarHeader {
    /// 更改页 / 工作树预览里一个改动文件的工具条标题：状态徽标 + 路径（暂存区里的重命名是「原路径 → 新路径」）+ 分区名。
    init(item: ChangeItem?) {
        guard let item else {
            self.init()
            return
        }
        let path = item.listOriginalPath.map { "\($0) → \(item.path)" } ?? item.path
        self.init(path: path, statusCode: item.code, detail: item.section.title)
    }
}
