import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 选分支的下拉面板：搜索框 + 「全部」项 + 本地 / 远端分支（按名字包含过滤，不区分大小写）。图谱页的分支过滤用；
/// 工作树页的基准分支也用（「全部」项换成「默认分支」，选它即 `nil`）。
enum BranchFilterPanel {
    struct Row: Identifiable, Equatable {
        var refName: String?
        var title: String
        var systemImage: String?
        var id: String { refName ?? "*" }
    }

    /// 过滤后的分区（纯函数，便于测试）：空查询时「全部」项在最前。
    static func sections(branches: [GitBranch], query: String, allTitle: String? = String(localized: "全部分支")) -> [[Row]] {
        let name = NameFilter(query)
        let matches: (GitBranch) -> Bool = { name.matches($0.displayName) }
        let local = branches.filter { !$0.isRemote && matches($0) }
            .map { Row(refName: $0.refName, title: $0.displayName, systemImage: "arrow.triangle.branch") }
        let remote = branches.filter { $0.isRemote && !$0.name.hasSuffix("/HEAD") && $0.name != "HEAD" && matches($0) }
            .map { Row(refName: $0.refName, title: $0.displayName, systemImage: "cloud") }
        let all = name.isEmpty ? allTitle.map { [[Row(refName: nil, title: $0, systemImage: nil)]] } ?? [] : []
        return (all + [local, remote]).filter { !$0.isEmpty }
    }

    fileprivate static let metrics = NativeListMetrics(rowHeight: 28, rowSpacing: 0, inset: 0, bottomPadding: 0)
    private static let titleFont = DrawFont.system(12.5)

    fileprivate static func content(_ row: Row, selected: String?) -> NativeRow {
        let active = selected == row.refName
        var items: [NativeRow.Item] = []
        if let systemImage = row.systemImage {
            items.append(.symbol(.init(name: systemImage, size: 11.5, color: NativeRowInk.text3, width: 14)))
        }
        items += [
            .text(.init(string: row.title, font: titleFont, color: NativeRowInk.title(selected: active), truncation: .byTruncatingMiddle)),
            .spacer(min: 0),
        ]
        if active { items.append(.symbol(.init(name: "checkmark", size: 11, weight: .semibold, color: NativeRowInk.accent, width: 12))) }
        return NativeRow(items: items, spacing: 8, leading: 9, trailing: 9, isSelected: active, toolTip: row.title,
                         accessibility: .init(label: row.title, isSelected: active))
    }
}

/// 分支面板的内容，放进 `UDDropdownPanel`。
final class BranchFilterPanelView: NSView {
    private var observation: UDObservation?

    init(branches: [GitBranch], selected: String?, allTitle: String? = String(localized: "全部分支"), caption: String = String(localized: "仅显示某个分支及其祖先"),
         onChoose: @escaping (String?) -> Void) {
        super.init(frame: .zero)
        let query = DialogState("")
        func sections() -> [[BranchFilterPanel.Row]] { BranchFilterPanel.sections(branches: branches, query: query.value, allTitle: allTitle) }
        let search = UDSearchFieldView(placeholder: String(localized: "搜索分支"), showsHotkeyChip: false, showsFocusRing: false) { query.value = $0 }
        search.onSubmit = {
            // 回车选第一个命中的分支。
            guard !query.value.isEmpty, let first = sections().first?.first else { return }
            onChoose(first.refName)
        }
        let captionRow = NSView()
        captionRow.pin(UDLabel(caption, style: .label, color: UDNSColor.text3), vertical: 4, horizontal: 8)
        let note = PanelNoteView()
        note.text = String(localized: "没有匹配的分支")
        let list = HostedListView(height: 28, BranchFilterRows(sections: sections, selected: selected, onChoose: onChoose))
        pin(UDDialogStack.group([search, captionRow, note, list], spacing: 4), inset: 4)
        observation = UDObservation {
            let rows = sections()
            note.isHidden = !rows.isEmpty
            list.isHidden = rows.isEmpty
            list.contentHeight = min(BranchFilterPanel.metrics.height(of: BranchFilterRows.sections(rows)), 360)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct BranchFilterRows: View {
    let sections: () -> [[BranchFilterPanel.Row]]
    let selected: String?
    let onChoose: (String?) -> Void

    static func sections(_ rows: [[BranchFilterPanel.Row]]) -> [NativeListSection<BranchFilterPanel.Row>] {
        rows.enumerated().map { index, rows in
            NativeListSection(header: index == 0 ? nil : .init(height: 9, view: { ListDividerView() }), rows: rows)
        }
    }

    var body: some View {
        NativeList(sections: Self.sections(sections()), metrics: BranchFilterPanel.metrics, row: { row, _ in BranchFilterPanel.content(row, selected: selected) },
                   onClick: { row, _ in onChoose(row.refName) }, accessibilityLabel: String(localized: "分支"))
    }
}
