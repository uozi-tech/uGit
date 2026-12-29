import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// 选择面板的内容（标签、负责人、里程碑、评审人）：候选项、读取状态和几句文案。`options` 每次重算时现取，读到的模型变了面板跟着变。
struct HostingPicker {
    struct Option: Identifiable {
        let id: String
        var isSelected = false
        /// VoiceOver 读的行名。
        let spoken: String
        let matches: (String) -> Bool
        /// 勾后面的内容（自绘行，见 `HostingPickerLabel`）。
        let label: [NativeRow.Item]
        let onPick: () -> Void
    }

    let searchPlaceholder: String
    /// 已按显示顺序排好。
    let options: () -> [Option]
    let load: () -> HostingLoadState
    let loadingText: String
    let emptyText: String
    let failedText: (String) -> String
    let isBusy: () -> Bool
    let onRetry: () -> Void
    /// 单选（里程碑）：最上面多一行「无」，选完收起。
    var clear: (() -> Option)?
}

/// 选择面板：搜索框 + 候选列表；选中的打勾。点一行就切换（面板不关，一次能连着改几个；单选的选完收起）。
/// 读取中 / 读取失败（带重试）/ 没有候选 / 没有匹配分开说。放进 `UDDropdownPanel`。
final class HostingPickerView: NSView {
    static let width: CGFloat = 300
    private static let listMaxHeight: CGFloat = 280

    private var observation: UDObservation?

    init(_ picker: HostingPicker, onClose: @escaping () -> Void) {
        super.init(frame: .zero)
        let query = DialogState("")
        func rows() -> [HostingPicker.Option] {
            let needle = query.value.trimmingCharacters(in: .whitespaces).lowercased()
            let options = picker.options()
            return needle.isEmpty ? (picker.clear.map { [$0()] } ?? []) + options : options.filter { $0.matches(needle) }
        }
        let search = UDSearchFieldView(placeholder: picker.searchPlaceholder, showsHotkeyChip: false, showsFocusRing: false) { query.value = $0 }
        let note = UDLabel(style: .note, color: UDNSColor.text3)
        let retry = UDButtonView(String(localized: "重试"), style: .secondary, height: 24, onPress: picker.onRetry)
        let retryRow = UDDialogStack.row([retry, UDDialogStack.spacer()], spacing: 0)
        let list = HostedListView(height: 30, HostingPickerRows(rows: rows, isBusy: picker.isBusy) { option in
            option.onPick()
            if picker.clear != nil { onClose() }
        })
        pin(UDDialogStack.group([search, note, retryRow, list], spacing: UD.Space.sm), inset: UD.Space.md)
        observation = UDObservation {
            let shown = rows(), needle = query.value.trimmingCharacters(in: .whitespaces), load = picker.load()
            // 只剩「无」那一行也算没有候选：读取中、失败照样要说清楚。
            let isEmpty = needle.isEmpty ? picker.options().isEmpty : shown.isEmpty
            var failure: String?
            if case .failed(let message) = load { failure = message }
            note.isHidden = !isEmpty
            note.color = UDNSColor.text3
            retryRow.isHidden = !isEmpty || failure == nil
            if let failure, isEmpty {
                note.text = picker.failedText(failure)
                note.color = UDNSColor.danger
            } else if load == .idle || load == .loading {
                note.text = picker.loadingText
            } else {
                note.text = needle.isEmpty ? picker.emptyText : String(localized: "没有匹配的项")
            }
            list.isHidden = shown.isEmpty
            list.contentHeight = min(CGFloat(shown.count) * HostingPickerRows.metrics.rowHeight, Self.listMaxHeight)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

private struct HostingPickerRows: View {
    let rows: () -> [HostingPicker.Option]
    let isBusy: () -> Bool
    let onPick: (HostingPicker.Option) -> Void

    static let metrics = NativeListMetrics(rowHeight: 30, rowSpacing: 0, inset: 0, bottomPadding: 0)

    private struct Row: Identifiable, Equatable {
        let id: String
        let index: Int
    }

    var body: some View {
        let options = rows()
        NativeList(
            sections: [NativeListSection(rows: options.indices.map { Row(id: options[$0].id, index: $0) })],
            metrics: Self.metrics,
            row: { row, _ in content(options[row.index]) },
            onClick: { row, _ in if !isBusy() { onPick(options[row.index]) } }
        )
    }

    /// 左边勾、右边内容。
    private func content(_ option: HostingPicker.Option) -> NativeRow {
        let check: NativeRow.Item = option.isSelected
            ? .symbol(.init(name: "checkmark", size: 11, weight: .semibold, color: NativeRowInk.accent, width: 14)) : .gap(14)
        return NativeRow(items: [check] + option.label, spacing: UD.Space.sm, leading: UD.Space.xs, trailing: UD.Space.xs, opacity: isBusy() ? 0.6 : 1,
                         accessibility: .init(label: option.spoken, isSelected: option.isSelected))
    }
}

/// 选择面板各种候选的行内容。
enum HostingPickerLabel {
    static let font = DrawFont.system(12.5)
    private static let titleFont = DrawFont.system(12.5, .medium)
    private static let noteFont = DrawFont.system(12)

    static func title(_ string: String) -> NativeRow.Item { .text(.init(string: string, font: titleFont, color: NativeRowInk.text, priority: 1)) }
    static func note(_ string: String) -> NativeRow.Item { .text(.init(string: string, font: noteFont, color: NativeRowInk.text3)) }

    /// 一个人：头像、login、名字。
    static func user(_ user: HostingUser) -> [NativeRow.Item] {
        var items: [NativeRow.Item] = [.avatars(.init(people: [.init(url: user.avatarURL, fallback: user.login)], size: 20)), title(user.login)]
        if let name = user.name, !name.isEmpty, name != user.login { items.append(note(name)) }
        return items
    }

    /// 搜索：login 或名字里有关键字（不分大小写、全半角与变音符）。
    static func matches(_ user: HostingUser, _ needle: String) -> Bool {
        user.login.localizedStandardContains(needle) || (user.name?.localizedStandardContains(needle) ?? false)
    }
}
