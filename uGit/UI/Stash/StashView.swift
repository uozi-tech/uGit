import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 储藏页：左栏 stash 列表（工作区有改动时顶部是一条摘要 + 「储藏…」，开「储藏改动」弹窗）；
/// 右栏选中 stash 的文件与 diff，可应用 / 恢复 / 删除。
struct StashView: View {
    let repository: RepositoryModel

    var body: some View {
        HStack(spacing: 0) {
            AppKitPane { StashListView(repository: repository) }
                .id(ObjectIdentifier(repository))
                .resizablePane(.stashList)
            LayoutBarrier { StashDetailColumn(repository: repository) }
        }
    }
}

/// 左栏：标题 + 数量、工作区摘要条、列表（或载入中 / 空 / 失败）。
private final class StashListView: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        let count = UDBadgeView(count: 0)
        let column = ListColumnView(header: [UDLabel(String(localized: "储藏"), style: .emphasis, lines: 1), count, UDDialogStack.spacer()],
                                    blocks: [StashBannerView(repository: repository)])
        pin(column)
        observation = UDObservation {
            count.text = String(repository.stashes.count)
            count.isHidden = repository.stashes.isEmpty
            if column.showRefsPlaceholder(repository) { return }
            if repository.stashes.isEmpty {
                column.show("empty") {
                    PlaceholderView(symbol: "tray", title: String(localized: "没有储藏"),
                                    detail: String(localized: "可在「更改」页的文件菜单或「分支 ▸ 储藏改动…」（⇧⌘S）中暂时收起未提交的改动"))
                }
            } else {
                column.showList(StashRows(repository: repository))
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct StashRows: View {
    let repository: RepositoryModel

    private var page: StashModel { repository.stashPage }

    var body: some View {
        NativeList(
            sections: [NativeListSection(rows: repository.stashes)],
            metrics: Self.metrics,
            row: { entry, _ in Self.row(entry, selected: entry.sha == page.selectedSHA) },
            onClick: { entry, _ in page.select(entry, repository: repository.root, client: repository.client) },
            accessibilityLabel: String(localized: "储藏")
        )
        .padding(.top, UD.Space.sm)
    }

    private static let metrics = NativeListMetrics(rowHeight: 38, inset: UD.Space.xxs + 2)
    private static let titleFont = DrawFont.system(12.5)
    private static let metaFont = DrawFont.system(10.5)

    private static func row(_ entry: GitStashEntry, selected: Bool) -> NativeRow {
        let meta = [entry.selector, entry.branch, entry.date.map { UFormat.relative($0) }].compactMap { $0 }.joined(separator: " · ")
        return NativeRow(
            items: [
                .symbol(.init(name: "tray.full", size: 11.5, color: selected ? NativeRowInk.accent : NativeRowInk.text3, width: 14)),
                .lines([
                    [.text(.init(string: entry.displayMessage, font: titleFont, color: NativeRowInk.title(selected: selected)))],
                    [.text(.init(string: meta, font: metaFont, color: NativeRowInk.text3))],
                ]),
            ],
            spacing: UD.Space.sm, isSelected: selected, toolTip: entry.message,
            accessibility: .init(label: "\(entry.displayMessage)，\(meta)", isSelected: selected))
    }
}

/// 储藏页顶部：工作区有改动时的一条摘要（几个文件、各分区几个）+ 「储藏…」，点了开「储藏改动」弹窗
/// （说明、勾选文件、选项都在那里）。工作区干净时不占地方；有未解决的冲突时说明为什么不能储藏。
private final class StashBannerView: NSView {
    private let title = UDLabel(style: UDTextStyle(size: 12, line: 17, weight: .medium), lines: 1, yieldsWidth: true)
    private let detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        wantsLayer = true
        let resolve = UDButtonView(String(localized: "解决冲突"), style: .secondary, height: 28) { repository.onRequestSection?(.changes) }
        let stash = UDButtonView(String(localized: "储藏…"), style: .secondary, systemImage: "tray.and.arrow.down", height: 28) { repository.presentStashComposer() }
        stash.toolTip = String(localized: "储藏工作区的改动，可填写说明并选择文件（⇧⌘S）")
        stash.setAccessibilityIdentifier("stash-working-tree")
        let row = UDDialogStack.row([UDDialogStack.group([title, detail], spacing: 1), resolve, stash], spacing: UD.Space.sm)
        row.translatesAutoresizingMaskIntoConstraints = false
        addSubview(row)
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.md), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.md),
            row.topAnchor.constraint(equalTo: topAnchor, constant: UD.Space.sm), row.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -UD.Space.sm),
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier("stash-working-tree-banner")
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let count = repository.stashableFileCount
            let conflicted = repository.hasUnresolvedConflicts
            isHidden = count == 0 && !conflicted
            title.text = conflicted ? String(localized: "工作区有未解决的冲突") : String(localized: "工作区有 \(count) 个文件的改动")
            detail.text = conflicted ? String(localized: "解决冲突后才能储藏") : Self.breakdown(repository.changes.sections)
            resolve.isHidden = !conflicted
            stash.isHidden = conflicted
            stash.isEnabled = !repository.isBusy
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        // 大块区域不铺灰底，用细边框分组。
        NSColor(UD.border).setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UD.Radius.md, yRadius: UD.Radius.md).stroke()
    }

    /// 「已暂存 2 · 未暂存 3 · 未跟踪 1」（按更改页的分区；冲突分区不算）。
    static func breakdown(_ sections: [ChangesModel.Section]) -> String {
        sections.filter { $0.kind != .conflicted && !$0.items.isEmpty }
            .map { "\($0.kind.title) \($0.items.count)" }
            .joined(separator: " · ")
    }
}

private struct StashDetailColumn: View {
    let repository: RepositoryModel

    private var page: StashModel { repository.stashPage }

    var body: some View {
        if let sha = page.selectedSHA, let entry = repository.stashes.first(where: { $0.sha == sha }) {
            VStack(alignment: .leading, spacing: 0) {
                AppKitBlock(make: { StashHeaderView(repository: repository, entry: entry) }, update: { $0.show(entry) })
                    .id(ObjectIdentifier(repository))
                UDPaneDivider(.horizontal)
                HStack(spacing: 0) {
                    fileList
                        .frame(width: 240)
                    UDPaneDivider()
                    DiffContentView(slot: page.diff, onForceLoad: {}, emptyHint: String(localized: "选择文件查看改动"),
                                    header: .init(path: page.selectedPath, placeholder: String(localized: "未选择文件")))
                        .padding(UD.Space.md)
                }
            }
        } else {
            AppKitPane { PlaceholderView(symbol: "tray.full", title: String(localized: "选择左侧的储藏查看内容")) }
        }
    }

    @ViewBuilder
    private var fileList: some View {
        if page.isLoading {
            AppKitPane { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
        } else if let error = page.errorMessage {
            AppKitPane { PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: error, titleColor: UDNSColor.danger) }
                .id(error)
        } else {
            FileListTable(repository: repository, groups: [FileListGroup(entries: page.files.map(StashFileEntry.init))],
                          selectedID: page.selectedPath) { page.selectFile($0.path) }
                .padding(.top, UD.Space.sm)
        }
    }

    static func code(for file: GitFileDiff) -> Character {
        switch file.change {
        case .added: "A"
        case .deleted: "D"
        case .renamed: "R"
        case .copied: "C"
        case .modeChanged: "T"
        case .modified: "M"
        }
    }
}

/// 选中储藏的说明与来历，右边「删除… / 应用 / 恢复」。
private final class StashHeaderView: BlockView {
    private let entry: DialogState<GitStashEntry>
    private var observation: UDObservation?

    init(repository: RepositoryModel, entry initial: GitStashEntry) {
        let entry = DialogState(initial)
        self.entry = entry
        super.init(frame: .zero)
        let title = UDLabel(style: .section, yieldsWidth: true), meta = UDLabel(style: UDTextStyle(size: 11.5, line: 17), color: UDNSColor.text3, yieldsWidth: true)
        for label in [title, meta] { label.isSelectable = true }
        title.markAsHeading()
        let drop = UDButtonView(String(localized: "删除…"), style: .ghost, height: 28) { repository.confirmDropStash(entry.value) }
        let apply = UDButtonView(String(localized: "应用"), style: .secondary, height: 28) { repository.applyStash(entry.value, pop: false) }
        apply.toolTip = String(localized: "应用改动并保留这个储藏")
        let pop = UDButtonView(String(localized: "恢复"), height: 28) { repository.applyStash(entry.value, pop: true) }
        pop.toolTip = String(localized: "应用改动并删除这个储藏")
        let texts = UDDialogStack.group([title, meta], spacing: UD.Space.xs)
        texts.setHuggingPriority(.init(1), for: .horizontal)
        let row = UDDialogStack.row([texts, drop, apply, pop], spacing: UD.Space.sm)
        row.alignment = .top
        pin(row, inset: UD.Space.lg)
        observation = UDObservation { [weak self] in
            let current = entry.value
            title.text = current.displayMessage
            title.markAsHeading()
            meta.text = [current.selector, current.branch.map { String(localized: "来自 \($0)") }, current.date.map { UFormat.dateTime($0) }, String(current.sha.prefix(10))]
                .compactMap { $0 }.joined(separator: " · ")
            for button in [drop, apply, pop] { button.isEnabled = !repository.isBusy }
            self?.heightChanged()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ entry: GitStashEntry) { if self.entry.value != entry { self.entry.value = entry } }
}

/// 储藏里的一个文件（行只要路径和状态，不带整份 diff：列表比较新旧时不用逐行比 diff）。
private struct StashFileEntry: @MainActor FileListEntry {
    let path: String
    let listCode: Character
    let listOriginalPath: String?
    var id: String { path }

    init(_ file: GitFileDiff) {
        path = file.path
        listCode = StashDetailColumn.code(for: file)
        listOriginalPath = file.oldPath != file.newPath ? file.oldPath : nil
    }
}
