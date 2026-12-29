import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// PR / Issue 列表：原生表格 + 自绘行（`NativeList`），列表底部接「加载更多」。
///
/// 选中、CI 状态、头像都在 `row` 里读：变了只重算可见行，列表栏的 body 不重跑。
struct HostingItemList<Item: Equatable>: View {
    struct Entry: Identifiable, Equatable {
        let item: Item
        let id: Int
    }

    let items: [Item]
    let number: (Item) -> Int
    /// 行高（参数：条目、内容能用的宽度）。
    let height: (Item, CGFloat) -> CGFloat
    let row: (Item) -> NativeRow
    let onSelect: (Item) -> Void
    let accessibilityLabel: String
    /// 还有下一页时才传 true；`loadMore` 自己观察页号与错误，列表不因它们重建。
    let hasMore: Bool
    /// 底部那一行跟着换新的。
    var loadMoreToken: AnyHashable?
    let loadMore: () -> NSView

    var body: some View {
        NativeList(
            sections: sections,
            metrics: HostingListRowStyle.metrics,
            elementHeight: { entry, width in height(entry.item, width - (HostingListRowStyle.metrics.inset + UD.Space.md) * 2) },
            row: { entry, _ in row(entry.item) },
            onClick: { entry, _ in onSelect(entry.item) },
            accessibilityLabel: accessibilityLabel
        )
    }

    private var sections: [NativeListSection<Entry>] {
        var sections = [NativeListSection(rows: items.map { Entry(item: $0, id: number($0)) })]
        if hasMore { sections.append(NativeListSection(header: .init(height: 44, view: loadMore, token: loadMoreToken), rows: [])) }
        return sections
    }
}

/// PR 与 Issue 行共用的尺寸和小零件。
enum HostingListRowStyle {
    static let metrics = NativeListMetrics(rowHeight: 47, rowSpacing: 2, inset: UD.Space.xxs + 2, bottomPadding: UD.Space.sm, cornerRadius: 6)
    static let verticalPadding: CGFloat = 7
    static let linePitch: CGFloat = 3
    static let titleFont = DrawFont.system(13)
    static let numberFont = DrawFont.mono(11)
    static let metaFont = DrawFont.system(11)

    static func row(_ items: [NativeRow.Item], selected: Bool, accessibility: NativeRow.Accessibility) -> NativeRow {
        NativeRow(items: items, spacing: UD.Space.sm, lineSpacing: UD.Space.xs, linePitch: linePitch, topInset: verticalPadding,
                  leading: UD.Space.md, trailing: UD.Space.md, isSelected: selected, accessibility: accessibility)
    }

    static func meta(number: Int, text: String) -> [NativeRow.Item] {
        [.text(.init(string: "#\(number)", font: numberFont, color: NativeRowInk.text3, priority: 1)),
         .text(.init(string: text, font: metaFont, color: NativeRowInk.text3)),
         .spacer(min: 0)]
    }

    static var metaHeight: CGFloat { max(NativeRowPainter.lineHeight(numberFont), NativeRowPainter.lineHeight(metaFont)) }
}
