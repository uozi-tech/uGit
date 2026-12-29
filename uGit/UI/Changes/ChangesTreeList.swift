import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 更改页文件树的缩进：目录行先放折叠箭头，再放勾选框；子行从父目录的勾选框位置开始，同一层的文件行
/// 留出箭头的位置（和同层目录的勾选框对齐）。分区里没有目录时文件行不留这个位置（同原来的平铺列表）。
enum ChangeTreeMetrics {
    static let chevronWidth: CGFloat = 10
    /// 每一层的缩进：一个箭头位 + 行内间距。
    static let step: CGFloat = chevronWidth + UD.Space.xs

    static func folderIndent(_ folder: ChangeTreeFolder) -> CGFloat {
        CGFloat(folder.depth) * step
    }

    static func fileIndent(depth: Int, sectionHasFolders: Bool) -> CGFloat {
        CGFloat(depth + (sectionHasFolders ? 1 : 0)) * step
    }
}

/// 更改页的文件列表：按分区列出目录树，原生表格 + 自绘行（`NativeList`）。
///
/// - 目录行：折叠箭头 + 勾选框（暂存 / 取消暂存整个目录，冲突分区没有）+ 目录图标 + 名字（单子目录链压成
///   `Sources/GitKit/Operations`）+ 文件数。点一下选中并折叠 / 展开（同 VS Code）。
/// - 文件行：暂存勾选框（冲突行是警示图标）+ 状态徽标 + 文件名（目录在树里的目录行上），指针在行上时行尾有丢弃与「…」。
///   单击只选这一行，⌘ 点击增减、⇧ 点击从锚点连选（同 Finder）。
///
/// body 只读「有哪些行」；选中、暂存状态、冲突进度在 `row` 里读，由列表自己观察（见 `NativeList`）。
struct ChangesTreeList: View {
    let repository: RepositoryModel

    private var changes: ChangesModel { repository.changes }

    var body: some View {
        NativeList(
            sections: changes.visibleSections.map { section in
                NativeListSection(
                    header: .init(height: ListSectionHeader.height, view: { ChangeSectionHeader(repository: repository, kind: section.kind) }, token: section.kind),
                    rows: changes.treeRows(in: section.kind))
            },
            row: { row, hovered in
                switch row {
                case .folder(let folder, let collapsed): folderRow(folder, collapsed: collapsed)
                case .file(let item, let depth): fileRow(item, depth: depth, hovered: hovered)
                }
            },
            onClick: click,
            onCheckbox: { row in
                guard !repository.isBusy else { return }
                switch row {
                case .folder(let folder, _): repository.toggleStaging(changes.files(in: folder))
                case .file(let item, _): repository.toggleStaging(item)
                }
            },
            menu: { ChangeRowActions.menu(actions(for: $0), disabled: repository.isBusy) },
            accessibilityActions: accessibilityActions,
            accessory: { row, onOpenChange in
                guard case .file(let item, _) = row else { return nil }
                return NativeListAccessory(
                    width: ChangeRowAccessory.width(item),
                    view: ChangeRowAccessory.view(repository: repository, item: item, actions: { actions(for: row) }, onOpenChange: onOpenChange))
            },
            onKey: handle,
            // 页面（或列表）出现时把焦点交给列表，↑↓ / 空格直接可用；用户正在文本框里打字时不抢（U13）。
            focusesOnAppear: true,
            // 只有键盘 ↑↓ 移动选中才滚动跟随（U2；鼠标点选不滚）。
            scrollTarget: changes.keyboardScrollTarget.map { .init(id: $0.id, serial: $0.serial) },
            accessibilityLabel: String(localized: "更改的文件")
        )
    }

    // MARK: 行

    private static let titleFont = DrawFont.system(12.5)
    private static let countFont = DrawFont.mono(10)
    private static let progressFont = DrawFont.system(10.5)

    private func folderRow(_ folder: ChangeTreeFolder, collapsed: Bool) -> NativeRow {
        let selected = changes.isSelected(folder.id)
        var items: [NativeRow.Item] = [
            .symbol(.init(name: "chevron.right", size: 9, weight: .semibold, color: NativeRowInk.text3,
                          width: ChangeTreeMetrics.chevronWidth, rotation: collapsed ? 0 : 90)),
        ]
        if folder.section != .conflicted { items.append(.checkbox(folder.staging.triState)) }
        items += [
            .symbol(.init(name: collapsed ? "folder.fill" : "folder", size: 12, color: NativeRowInk.text3, width: 16)),
            .text(.init(string: folder.name, font: Self.titleFont, color: selected ? NativeRowInk.accent : NativeRowInk.text2,
                        truncation: .byTruncatingMiddle, priority: 1)),
            .spacer(min: 0),
            .text(.init(string: "\(folder.fileCount)", font: Self.countFont, color: NativeRowInk.text3, priority: 2)),
        ]
        return NativeRow(
            items: items, leading: UD.Space.sm + ChangeTreeMetrics.folderIndent(folder), isSelected: selected,
            toolTip: folder.path, checkboxToolTip: Self.checkboxHelp(folder.staging),
            accessibility: .init(label: String(localized: "\(folder.name)，文件夹，\(folder.fileCount) 个文件"),
                                 value: collapsed ? String(localized: "已折叠") : String(localized: "已展开"),
                                 identifier: "change-folder:\(folder.id)", isSelected: selected))
    }

    private func fileRow(_ item: ChangeItem, depth: Int, hovered: Bool) -> NativeRow {
        let selected = changes.isSelected(item.id)
        let name = (item.path as NSString).lastPathComponent
        var label = "\(name)，\(item.section.title)"
        var items: [NativeRow.Item] = []
        if item.section == .conflicted {
            items.append(.symbol(.init(name: "exclamationmark.triangle.fill", size: 10, color: NativeRowInk.caution, width: 14)))
        } else {
            items.append(.checkbox(ChangesModel.stagingState(of: item.entry).triState))
        }
        items += [
            .badge(item.code),
            .text(.init(string: name, font: Self.titleFont, color: NativeRowInk.title(selected: selected), priority: 1)),
            .spacer(min: 0),
        ]
        if item.section == .conflicted {
            let progress = changes.conflictProgress(for: item.path)
            label += "，\(progress.rowLabel)"
            items.append(.text(.init(string: progress.rowLabel, font: Self.progressFont, color: Self.color(progress), priority: 2)))
        }
        // 行尾给悬停时叠上来的控件留位置；不悬停、但选中的行画一个静态的「…」。
        if hovered {
            items.append(.gap(ChangeRowAccessory.width(item)))
        } else if selected {
            items.append(.symbol(.init(name: "ellipsis", size: 11, weight: .semibold, color: NativeRowInk.text3, width: ChangeRowAccessory.moreWidth)))
        } else {
            items.append(.gap(ChangeRowAccessory.moreWidth))
        }
        return NativeRow(
            items: items,
            leading: UD.Space.sm + ChangeTreeMetrics.fileIndent(depth: depth, sectionHasFolders: changes.hasFolders(in: item.section)),
            trailing: UD.Space.xxs, isSelected: selected,
            toolTip: item.section == .staged ? item.entry.originalPath.map { "\($0) → \(item.path)" } ?? item.path : item.path,
            checkboxToolTip: item.section == .conflicted ? nil : Self.checkboxHelp(ChangesModel.stagingState(of: item.entry), file: true),
            accessibility: .init(label: label, identifier: "change-row:\(item.id)", isSelected: selected))
    }

    private static func color(_ progress: ConflictProgress) -> NSColor {
        switch progress {
        case .markers(0): NativeRowInk.success
        case .markers: NativeRowInk.caution
        case .manual: NativeRowInk.text3
        }
    }

    private static func checkboxHelp(_ staging: ChangesModel.StagingState, file: Bool = false) -> String {
        switch staging {
        case .on: file ? String(localized: "已暂存，点击取消暂存") : String(localized: "已全部暂存，点击取消暂存这个文件夹")
        case .part: file ? String(localized: "部分暂存，点击暂存整个文件") : String(localized: "部分暂存，点击暂存这个文件夹里的全部改动")
        case .off: file ? String(localized: "点击暂存") : String(localized: "点击暂存这个文件夹")
        }
    }

    // MARK: 操作

    private func click(_ row: ChangeTreeRow, modifiers: NSEvent.ModifierFlags) {
        switch row {
        case .folder(let folder, _): changes.clickFolder(folder, repository: repository.root, client: repository.client)
        case .file(let item, _): changes.click(item, ChangeClick(modifiers: modifiers), repository: repository.root, client: repository.client)
        }
    }

    /// 这一行的操作。多选里的行给对全部选中的批量操作（同 Finder）；目录按 id 现查（菜单打开时用最新的树）。
    private func actions(for row: ChangeTreeRow) -> [ChangeRowActions.Action] {
        switch row {
        case .folder(let folder, _):
            changes.folder(id: folder.id).map { ChangeFolderActions.actions(repository: repository, folder: $0) } ?? []
        case .file(let item, _):
            changes.selectedIDs.count > 1 && changes.isSelected(item.id)
                ? ChangeRowActions.batchActions(repository: repository, items: changes.selectedItems)
                : ChangeRowActions.actions(repository: repository, item: item)
        }
    }

    /// 勾选框、多选和悬停才出现的操作都挂成命名动作（U8，VoiceOver 与界面测试都经此驱动）。
    private func accessibilityActions(_ row: ChangeTreeRow) -> [NativeListAction] {
        switch row {
        case .folder(let folder, let collapsed):
            var result = [NativeListAction(title: collapsed ? String(localized: "展开") : String(localized: "折叠")) { changes.toggleFolder(folder.id) }]
            if folder.section != .conflicted {
                result.append(NativeListAction(title: folder.staging == .on ? String(localized: "取消暂存文件夹") : String(localized: "暂存文件夹")) {
                    repository.toggleStaging(changes.files(in: folder))
                })
            }
            return result
        case .file(let item, _):
            func click(_ kind: ChangeClick) { changes.click(item, kind, repository: repository.root, client: repository.client) }
            var result = [
                NativeListAction(title: changes.isSelected(item.id) ? String(localized: "移出选择") : String(localized: "加入选择")) { click(.toggle) },
                NativeListAction(title: String(localized: "连选到这里")) { click(.extend) },
            ]
            if item.section != .conflicted {
                let staged = ChangesModel.stagingState(of: item.entry) == .on
                result.append(NativeListAction(title: staged ? String(localized: "取消暂存") : String(localized: "暂存整个文件")) { repository.toggleStaging(item) })
            }
            return result + ChangeRowActions.flattened(actions(for: row)).filter { !$0.isDivider }.map { NativeListAction(title: $0.title, run: $0.run) }
        }
    }

    private func handle(_ key: NativeListKey) -> Bool {
        let root = repository.root, client = repository.client
        switch key {
        case .down(let extend): changes.moveSelection(by: 1, extend: extend, repository: root, client: client)
        case .up(let extend): changes.moveSelection(by: -1, extend: extend, repository: root, client: client)
        // ← / →：折叠 / 展开目录，或跳到所在目录 / 第一个子行；回车折叠 / 展开光标所在的目录。
        case .left: return changes.moveHorizontally(left: true, repository: root, client: client)
        case .right: return changes.moveHorizontally(left: false, repository: root, client: client)
        case .enter: return changes.toggleCursorFolder()
        // 空格：选中的是目录时作用于它下面的全部文件（`selectedItems`）。
        case .space: repository.toggleStaging(changes.selectedItems)
        case .selectAll: changes.selectAll(repository: root, client: client)
        case .escape:
            guard changes.filter.isActive else { return false }
            changes.clearFilter()
        }
        return true
    }
}

/// 指针在文件行上时行尾的控件：丢弃（未暂存 / 未跟踪）+「…」下拉。只有悬停的那一行有一份。
private enum ChangeRowAccessory {
    static let moreWidth: CGFloat = 22
    private static let discardSize: CGFloat = 20

    private static func canDiscard(_ item: ChangeItem) -> Bool { item.section == .unstaged || item.section == .untracked }

    static func width(_ item: ChangeItem) -> CGFloat {
        moreWidth + (canDiscard(item) ? discardSize + UD.Space.xs : 0)
    }

    static func view(repository: RepositoryModel, item: ChangeItem, actions: @escaping () -> [ChangeRowActions.Action], onOpenChange: @escaping (Bool) -> Void) -> NSView {
        var views: [NSView] = []
        if canDiscard(item) {
            let discard = UDIconButtonView(systemImage: "arrow.uturn.backward", side: discardSize, accessibilityName: String(localized: "丢弃改动")) { repository.confirmDiscard([item]) }
            discard.toolTip = String(localized: "丢弃改动")
            views.append(discard)
        }
        let more = UDIconButtonView(systemImage: "ellipsis", side: moreWidth, weight: .semibold)
        let menu = UDDropdownMenu(width: 210, alignment: .trailing) { ChangeRowActions.menuItems(actions()) }
        menu.onOpenChange = onOpenChange
        more.onPress = { [weak more] in more.map(menu.toggle(from:)) }
        return ListAccessoryView(views + [more], spacing: UD.Space.xs)
    }
}

/// 目录的操作：子树里文件的批量操作（同多选）+ 忽略整个目录（未跟踪）+ Finder / 编辑器 / 复制路径
/// + 折叠 / 展开本分区的全部目录。
enum ChangeFolderActions {
    static func actions(repository: RepositoryModel, folder: ChangeTreeFolder) -> [ChangeRowActions.Action] {
        typealias Action = ChangeRowActions.Action
        let items = repository.changes.files(in: folder)
        var actions = ChangeRowActions.batchActions(repository: repository, items: items)
        if folder.section == .untracked {
            actions.append(Action(title: String(localized: "忽略此文件夹"), systemImage: "eye.slash") {
                // 与「忽略文件夹 ▸」同一写法：`/a/b/`（从根锚定、只匹配目录）。
                repository.ignore(pattern: GitIgnoreRule.pattern(forPath: folder.path + "/"))
            })
        }
        actions.append(.divider)
        actions += FileRowMenu.actions(repository: repository, path: folder.path)
        actions.append(.divider)
        actions.append(Action(title: String(localized: "折叠全部文件夹"), systemImage: "rectangle.compress.vertical") {
            repository.changes.setAllFolders(collapsed: true, in: folder.section)
        })
        actions.append(Action(title: String(localized: "展开全部文件夹"), systemImage: "rectangle.expand.vertical") {
            repository.changes.setAllFolders(collapsed: false, in: folder.section)
        })
        return actions
    }
}

/// 选中目录行时代替 diff：目录路径、文件数与改动类型，给出与目录右键相同的主要批量操作。
struct ChangesFolderSummary: View {
    let repository: RepositoryModel
    let folder: ChangeTreeFolder

    var body: some View {
        let items = repository.changes.files(in: folder)
        VStack(alignment: .leading, spacing: UD.Space.xs) {
            HStack(spacing: UD.Space.xs) {
                Image(systemName: "folder")
                    .font(UD.font(12))
                    .foregroundStyle(UD.text3)
                Text(folder.path + "/")
                    .font(UD.mono(12))
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
            }
            .frame(height: DiffToolbarMetrics.rowHeight)
            ChangesSelectionSummary(repository: repository, items: items, systemImage: "folder",
                                    title: String(localized: "\(folder.section.title) · \(items.count) 个文件"),
                                    breakdown: ChangesSelectionSummary.kindBreakdown(items),
                                    hint: String(localized: "空格暂存或取消暂存整个文件夹，← → 折叠 / 展开；右键可储藏、忽略或复制路径"))
        }
        .accessibilityIdentifier("changes-folder-summary")
    }
}

extension ChangesModel.StagingState {
    /// 勾选框的三态（文件行与目录行共用）。
    var triState: UDTriState {
        switch self {
        case .on: .on
        case .part: .part
        case .off: .off
        }
    }
}
