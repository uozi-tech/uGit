import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 分组的仓库列表：标题栏下拉与欢迎页共用。原生表格 + 自绘行（`NativeList`）。
///
/// 行：名字（别名优先）+ 次要信息（同名时显示父目录）；悬停时尾部出现「重命名 / 在 Finder 中显示 /
/// 移除」三个图标钮（同样的动作也挂成行的无障碍动作）。当前打开的仓库打勾。不悬停时尾部是指示器（传了 `indicators`
/// 才有，同 GitHub Desktop 的仓库列表）：领先 / 落后上游的提交数「↑2 ↓1」+ 有未提交的改动时一个强调色小圆点。
struct RepositoryLibraryList: View {
    let groups: [RepositoryGrouping.Group]
    let currentPath: String?
    let onOpen: (RepositoryListItem) -> Void
    let onRename: (RepositoryListItem) -> Void
    let onReveal: (RepositoryListItem) -> Void
    let onRemove: (RepositoryListItem) -> Void
    /// 在编辑器 / 终端 / 托管网页打开（右键菜单与命名动作）；nil 时不显示这几项。
    var external: RepositoryRowExternalActions? = nil
    /// 改动 / 领先落后指示器；nil 时不显示。
    var indicators: RepositoryIndicatorStore? = nil
    /// 键盘高亮的行（`Entry[groupID:]` 的键，标题栏下拉用，见 `RepositoryPickerHighlight`）；nil 时没有。
    var highlightedKey: String? = nil
    /// 悬停到某行时把高亮挪过去（传了才挂）。
    var onHighlight: ((String) -> Void)? = nil
    /// 只有键盘 ↑↓ 才给：滚到那一行。
    var scrollTarget: NativeListScrollTarget<String>? = nil
    /// 行底离列表两边的距离、末行下的留白。
    var inset: CGFloat = 0
    var bottomPadding: CGFloat = UD.Space.xs

    @Environment(HostingServices.self) private var hosting: HostingServices?

    /// 同一个仓库会同时出现在「最近」和它自己的组里：行的身份要带上组。
    private struct Row: Identifiable, Equatable {
        let entry: RepositoryGrouping.Entry
        let id: String
        var item: RepositoryListItem { entry.item }
    }

    var body: some View {
        NativeList(
            sections: sections,
            metrics: metrics,
            row: row,
            onClick: { row, _ in onOpen(row.item) },
            menu: { menu($0.item) },
            accessibilityActions: { actions($0.item) },
            accessory: { row, _ in .init(width: Self.buttonsWidth, view: buttons(row.item)) },
            onHover: { row in
                if let row { onHighlight?(row.id) }
            },
            scrollTarget: scrollTarget,
            accessibilityLabel: String(localized: "仓库列表")
        )
    }

    private static let rowHeight: CGFloat = 30
    private static let headerHeight: CGFloat = 23
    /// 三个 22pt 的图标钮，间距 2。
    private static let buttonsWidth: CGFloat = 70

    private var metrics: NativeListMetrics {
        NativeListMetrics(rowHeight: Self.rowHeight, inset: inset, bottomPadding: bottomPadding)
    }

    /// 全部内容的高度（下拉面板按它定高）。
    var contentHeight: CGFloat { metrics.height(of: sections) }

    private var sections: [NativeListSection<Row>] {
        groups.map { group in
            NativeListSection(
                header: .init(height: Self.headerHeight, view: {
                    ListCaptionHeader(group.label, color: UDNSColor.text4, bottomInset: 2, truncation: .byTruncatingMiddle)
                }, token: group.label),
                rows: group.items.map { Row(entry: $0, id: $0[groupID: group.id]) })
        }
    }

    private static let titleFont = DrawFont.system(12.5)
    private static let pathFont = DrawFont.system(10.5)
    private static let countFont = DrawFont.digits(10.5, .medium)

    private func row(_ row: Row, hovered: Bool) -> NativeRow {
        let entry = row.entry
        let isCurrent = entry.item.path == currentPath
        let highlighted = row.id == highlightedKey
        let indicator = indicators?.entry(for: entry.item.path).indicator
        let summary = indicator?.summary
        let showsPath = entry.needsDisambiguation || entry.item.alias != nil
        var lines: [[NativeRow.Item]] = [[.text(.init(string: entry.item.title, font: Self.titleFont, color: NativeRowInk.title(selected: isCurrent)))]]
        if showsPath {
            lines.append([.text(.init(string: entry.item.displayPath, font: Self.pathFont, color: NativeRowInk.text3, truncation: .byTruncatingHead))])
        }
        var items: [NativeRow.Item] = [
            .symbol(.init(name: isCurrent ? "checkmark" : (entry.depth > 0 ? "macwindow.on.rectangle" : "folder"), size: 11.5,
                          weight: isCurrent ? .semibold : .regular, color: isCurrent ? NativeRowInk.accent : NativeRowInk.text3, width: 14)),
            .lines(lines),
        ]
        if hovered {
            items.append(.gap(Self.buttonsWidth))
        } else if let indicator, summary != nil {
            if let text = AheadBehindLabel.text(ahead: indicator.ahead, behind: indicator.behind) {
                items.append(.text(.init(string: text, font: Self.countFont, color: NativeRowInk.text3, priority: 1)))
            }
            if indicator.hasChanges { items.append(.dot(NativeRowInk.accent, 6)) }
        }
        return NativeRow(
            items: items, spacing: UD.Space.sm, linePitch: 0, leading: UD.Space.sm + CGFloat(entry.depth) * 18, isSelected: highlighted,
            // 路径；有改动 / 领先落后时另起一行写明。
            toolTip: [entry.item.displayPath, summary].compactMap { $0 }.joined(separator: "\n"),
            accessibility: .init(
                label: [entry.item.title, showsPath ? entry.item.displayPath : nil, summary].compactMap { $0 }.joined(separator: "，"),
                identifier: "repository-row:\(entry.item.path)", isSelected: highlighted))
    }

    private func buttons(_ item: RepositoryListItem) -> NSView {
        func button(_ symbol: String, _ help: String, style: UDIconButtonView.Style = .plain, _ action: @escaping () -> Void) -> NSView {
            let button = UDIconButtonView(systemImage: symbol, side: 22, style: style, accessibilityName: help, onPress: action)
            button.toolTip = help
            return button
        }
        return ListAccessoryView([
            button("pencil", String(localized: "重命名")) { onRename(item) },
            button("folder", String(localized: "在 Finder 中显示")) { onReveal(item) },
            button("minus.circle", String(localized: "从列表移除"), style: .danger) { onRemove(item) },
        ], spacing: 2)
    }

    /// 右键：与悬停按钮同一组操作（U9，键盘 / 触控板用户不用先悬停）。
    private func menu(_ item: RepositoryListItem) -> NSMenu {
        let menu = NSMenu()
        menu.addItem(MenuAction.item(String(localized: "打开"), systemImage: "arrow.right.circle") { onOpen(item) })
        menu.addItem(.separator())
        menu.addItem(MenuAction.item(String(localized: "重命名…"), systemImage: "pencil") { onRename(item) })
        menu.addItem(MenuAction.item(String(localized: "在 Finder 中显示"), systemImage: "folder") { onReveal(item) })
        if let external {
            menu.addItem(MenuAction.item(String(localized: "在编辑器中打开"), systemImage: "chevron.left.forwardslash.chevron.right") { external.openInEditor(item) })
            menu.addItem(MenuAction.item(String(localized: "在终端中打开"), systemImage: "apple.terminal") { external.openInTerminal(item) })
            if let links = webLinks(item) {
                menu.addItem(MenuAction.item(RepositoryModel.viewOnWebTitle(links), systemImage: "safari") { external.openWebPage(links.repositoryURL) })
            }
        }
        menu.addItem(.separator())
        menu.addItem(MenuAction.item(String(localized: "从列表移除…"), systemImage: "minus.circle") { onRemove(item) })
        return menu
    }

    /// 尾部三个按钮只在悬停时出现，键盘 / 辅助功能够不着：整行按下是打开，其余作为命名动作。
    private func actions(_ item: RepositoryListItem) -> [NativeListAction] {
        var actions = [
            NativeListAction(title: String(localized: "重命名")) { onRename(item) },
            NativeListAction(title: String(localized: "在 Finder 中显示")) { onReveal(item) },
            NativeListAction(title: String(localized: "从列表移除")) { onRemove(item) },
        ]
        if let external {
            actions.append(NativeListAction(title: String(localized: "在编辑器中打开")) { external.openInEditor(item) })
            actions.append(NativeListAction(title: String(localized: "在终端中打开")) { external.openInTerminal(item) })
        }
        return actions
    }

    /// 列表项的托管网页（按记下的 remote 与已登录账号推；认不出的主机为 nil）。
    private func webLinks(_ item: RepositoryListItem) -> HostingWebLinks? {
        guard let remoteURL = item.remoteURL else { return nil }
        return HostingWebLinks.resolve(remoteURL: remoteURL, remoteName: "origin", accounts: hosting?.accounts.accounts ?? [])
    }
}

extension RepositoryGrouping.Entry {
    /// 列表里的行身份：组 + 仓库（同一仓库可在「最近」与所属组各出现一次）。
    subscript(groupID groupID: String) -> String { "\(groupID)|\(id)" }
}

/// 仓库行的外部打开动作（标题栏下拉与欢迎页各自决定打开前要不要先收起面板）。
struct RepositoryRowExternalActions {
    var openInEditor: (RepositoryListItem) -> Void
    var openInTerminal: (RepositoryListItem) -> Void
    var openWebPage: (URL) -> Void

    /// 直接交给窗口。`beforeOpen` 在每个动作前执行（下拉面板先收起）。
    @MainActor
    static func window(_ window: WindowModel, beforeOpen: @escaping () -> Void = {}) -> RepositoryRowExternalActions {
        RepositoryRowExternalActions(
            openInEditor: { beforeOpen(); window.openInEditor($0) },
            openInTerminal: { beforeOpen(); window.openInTerminal($0) },
            openWebPage: { beforeOpen(); window.openWebPage($0) }
        )
    }
}
