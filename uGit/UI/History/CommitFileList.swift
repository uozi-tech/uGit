import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 文件列表的一行要显示什么：状态字母、路径、重命名前的路径。提交里改动的文件（`GitChangedFile`）与
/// 工作区的改动（`ChangeItem`，工作树页的预览）共用 `CommitFileList` 的行。
protocol FileListEntry: Identifiable, Equatable where ID == String {
    var path: String { get }
    var listCode: Character { get }
    var listOriginalPath: String? { get }
}

extension GitChangedFile: FileListEntry {
    var listCode: Character { status.code }
    var listOriginalPath: String? { oldPath }
}

extension ChangeItem: @MainActor FileListEntry {
    var listCode: Character { code }
    /// 重命名记在暂存区里，只有「已暂存」那一行带原路径。
    var listOriginalPath: String? { section == .staged ? entry.originalPath : nil }
}

/// `CommitFileList` 里的一组文件；`title` 非空时组前有分区标题（工作区改动的已暂存 / 未暂存…）。
struct FileListGroup<Entry: FileListEntry>: Identifiable {
    var title: String?
    var entries: [Entry]
    var id: String { title ?? "" }
}

/// 改动文件的行：状态徽标 + 文件名 + 灰色目录，原生表格自绘（`NativeList`）。历史 / 比较 / 图谱 / 工作树 / 储藏的文件列表共用。
/// 右键菜单与同名的无障碍动作是 `FileRowMenu`（Finder / 默认应用 / 编辑器 / 复制路径）。
struct FileListTable<Entry: FileListEntry>: View {
    /// 右键菜单作用的仓库；nil 时不挂菜单。
    let repository: RepositoryModel?
    let groups: [FileListGroup<Entry>]
    let selectedID: String?
    let onSelect: (Entry) -> Void

    var body: some View {
        NativeList(
            sections: groups.map { group in
                NativeListSection(
                    header: group.title.map { title in
                        .init(height: ListSectionHeader.height, view: { ListSectionHeader(title, count: group.entries.count) }, token: "\(title) \(group.entries.count)")
                    },
                    rows: group.entries)
            },
            row: { entry, _ in row(entry) },
            onClick: { entry, _ in onSelect(entry) },
            menu: { ChangeRowActions.menu(actions($0)) },
            accessibilityActions: { actions($0).filter { !$0.isDivider }.map { NativeListAction(title: $0.title, run: $0.run) } },
            accessibilityLabel: String(localized: "改动的文件")
        )
    }

    private func actions(_ entry: Entry) -> [ChangeRowActions.Action] {
        repository.map { FileRowMenu.actions(repository: $0, path: entry.path) } ?? []
    }

    private func row(_ entry: Entry) -> NativeRow {
        let selected = entry.id == selectedID
        let path = entry.path as NSString
        let name = path.lastPathComponent, directory = path.deletingLastPathComponent
        var items: [NativeRow.Item] = [
            .badge(entry.listCode),
            .text(.init(string: name, font: FileListTableStyle.title, color: NativeRowInk.title(selected: selected), priority: 1)),
        ]
        if !directory.isEmpty {
            items.append(.text(.init(string: directory, font: FileListTableStyle.directory, color: NativeRowInk.text3, truncation: .byTruncatingHead)))
        }
        return NativeRow(
            items: items, isSelected: selected,
            toolTip: entry.listOriginalPath.map { "\($0) → \(entry.path)" } ?? entry.path,
            accessibility: .init(label: [FileStatusBadge.label(for: entry.listCode), name, directory].filter { !$0.isEmpty }.joined(separator: "，"),
                                 identifier: "file-row:\(entry.id)", isSelected: selected))
    }
}

private enum FileListTableStyle {
    static let title = DrawFont.system(12.5)
    static let directory = DrawFont.system(11)
}

/// 改动文件列表：「改动的文件 N」+ 文件行（可分组）。历史页、比较栏、图谱页、工作树页的预览共用。
struct CommitFileList<Entry: FileListEntry>: View {
    /// 右键菜单作用的仓库（`FileRowMenu` 按它的工作区找文件）；文件不在本仓库的工作区里时传 nil，不挂菜单。
    let repository: RepositoryModel?
    var title = String(localized: "改动的文件")
    /// nil：还没读到（不显示数量）。
    let groups: [FileListGroup<Entry>]?
    let isLoading: Bool
    var errorMessage: String?
    /// 标题下的灰色说明（工作区干净、读不了的原因等；nil 不显示）。
    var note: String?
    let selectedID: String?
    let onSelect: (Entry) -> Void

    private var count: Int? { groups?.reduce(0) { $0 + $1.entries.count } }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            AppKitBlock(make: { FileListHeaderView() }, update: {
                $0.show(title: title, count: isLoading ? nil : count, isLoading: isLoading, message: errorMessage ?? note, isError: errorMessage != nil)
            })
            FileListTable(repository: repository, groups: groups ?? [], selectedID: selectedID, onSelect: onSelect)
        }
    }
}

/// 「改动的文件 N」、读取中，下面一行说明或错误。
private final class FileListHeaderView: BlockView {
    private let title = UDLabel(style: UDTextStyle(size: 11, line: 15, weight: .medium), color: UDNSColor.text3, lines: 1)
    private let count = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
    private let spinner = NSProgressIndicator()
    private let message = UDLabel(style: .note)

    init() {
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .mini
        message.isSelectable = true
        let row = UDDialogStack.row([title, count, UDDialogStack.spacer(), spinner], spacing: UD.Space.xs)
        row.heightAnchor.constraint(equalToConstant: 15).isActive = true
        let column = UDDialogStack.group([row, message], spacing: UD.Space.sm)
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.lg), column.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.lg),
            column.topAnchor.constraint(equalTo: topAnchor, constant: UD.Space.sm + 2), column.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -UD.Space.xs),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(title text: String, count number: Int?, isLoading: Bool, message note: String?, isError: Bool) {
        title.text = text
        title.markAsHeading()
        count.isHidden = number == nil
        count.text = number.map(String.init) ?? ""
        spinner.isHidden = !isLoading
        if isLoading { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
        message.isHidden = note == nil
        message.text = note ?? ""
        message.color = isError ? UDNSColor.danger : UDNSColor.text3
    }
}

extension CommitFileList where Entry == GitChangedFile {
    /// 提交 / 比较的改动文件：一组、不分区，按路径选中。
    init(repository: RepositoryModel, files: [GitChangedFile]?, isLoading: Bool, errorMessage: String? = nil,
         selectedPath: String?, onSelect: @escaping (GitChangedFile) -> Void) {
        self.init(repository: repository, groups: files.map { [FileListGroup(entries: $0)] }, isLoading: isLoading,
                  errorMessage: errorMessage, selectedID: selectedPath, onSelect: onSelect)
    }
}

extension GitChangedFile.Status {
    /// 文件行徽标上的字母。
    var code: Character {
        switch self {
        case .added: "A"
        case .deleted: "D"
        case .modified: "M"
        case .typeChanged: "T"
        case .renamed: "R"
        case .copied: "C"
        case .other(let letter): letter
        }
    }
}
