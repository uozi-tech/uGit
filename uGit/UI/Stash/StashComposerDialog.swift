import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 「储藏改动」弹窗：说明 + 要储藏的文件（可勾选）+ 选项。所有储藏入口共用这一个
/// （更改页的列表菜单 / 行菜单 / 多选、储藏页顶部、「分支 ▸ 储藏改动…」⇧⌘S，见 `RepositoryModel.presentStashComposer`）。
///
/// 说明框拿焦点，回车即储藏：⇧⌘S → 回车 两下就是「储藏全部改动」。
struct StashComposerDialog: View {
    let repository: RepositoryModel
    let draft: StashDraft

    var body: some View {
        AppKitModal(id: draft.id, width: 480, onDismiss: { repository.dialog = nil }) {
            Self.content(repository: repository, draft: draft)
        }
    }

    static func confirmTitle(for request: StashRequest?) -> String {
        guard let request else { return String(localized: "储藏") }
        return request.isEverything
            ? String(localized: "储藏全部改动")
            : String(localized: "储藏 \(request.fileCount) 个文件")
    }

    static func content(repository: RepositoryModel, draft initial: StashDraft) -> NSView {
        let state = DialogState(initial)
        let message = UDTextFieldView(placeholder: String(localized: "说明（可选）"), text: initial.message)
        message.setAccessibilityIdentifier("stash-message")
        message.onChange = { state.value.message = $0 }
        message.focus()

        let all = UDTriCheckboxView(side: 14, accessibilityName: String(localized: "全选要储藏的文件")) { state.value.toggleAll() }
        let count = UDLabel(style: .note, color: UDNSColor.text2)
        let header = UDDialogStack.row([all, count, UDDialogStack.spacer()], spacing: UD.Space.sm)
        header.edgeInsets = NSEdgeInsets(top: 0, left: UD.Space.sm, bottom: 0, right: UD.Space.sm)
        let list = HostedListView(height: StashFileList.height(for: initial), StashFileList(state: state))

        let untracked = UDCheckboxView(String(localized: "包含未跟踪的文件（\(initial.untrackedCount) 个）"), isOn: initial.includeUntracked)
        untracked.toolTip = String(localized: "关闭后，未被 git 跟踪的新文件保留在工作区（git stash 不带 --include-untracked）")
        untracked.onChange = { state.value.includeUntracked = $0 }
        let keepIndex = UDCheckboxView(String(localized: "保留已暂存的改动"))
        keepIndex.onChange = { state.value.keepIndex = $0 }
        var options: [NSView] = []
        if initial.untrackedCount > 0 { options.append(DialogFormView.row(untracked)) }
        if initial.files.contains(where: \.isStaged) { options.append(DialogFormView.row(keepIndex)) }

        return DialogFormView(
            title: String(localized: "储藏改动"),
            message: String(localized: "暂时收起未提交的改动，相关文件恢复到修改前的状态；之后可在「更改」页底部或「储藏」页恢复。"),
            confirmTitle: confirmTitle(for: initial.request),
            rows: [message, UDDialogStack.group([header, list])] + (options.isEmpty ? [] : [UDDialogStack.group(options, spacing: UD.Space.sm)]),
            onCancel: { repository.dialog = nil }
        ) { dialog in
            let draft = state.value
            let request = draft.request
            all.triState = switch draft.coverage {
            case .all: .on
            case .some: .part
            case .none: .off
            }
            count.text = String(localized: "已选 \(draft.selectedFiles.count) / \(draft.visibleFiles.count) 个文件")
            list.contentHeight = StashFileList.height(for: draft)
            // 不可用时显示成没勾（请求里也不会带 `--keep-index`），重新全选后恢复原来的选择。
            keepIndex.isOn = draft.keepIndex && draft.canKeepIndex
            keepIndex.isEnabled = draft.canKeepIndex
            keepIndex.toolTip = draft.canKeepIndex
                ? String(localized: "已暂存的改动也会存入储藏，但仍保留在暂存区和工作区，只收起未暂存的部分（git stash --keep-index）")
                : String(localized: "仅在储藏全部改动时可用：请先勾选所有文件")
            dialog.confirmTitle = confirmTitle(for: request)
            dialog.canConfirm = request != nil && !repository.isBusy
        } onConfirm: {
            guard let request = state.value.request, !repository.isBusy else { return }
            repository.dialog = nil
            repository.stash(request)
        }
    }
}

private struct StashFileList: View {
    let state: DialogState<StashDraft>

    /// 文件列表最多露出这么多行，再多就在框里滚。
    private static let visibleRowLimit = 8

    static func height(for draft: StashDraft) -> CGFloat {
        let rows = min(max(draft.visibleFiles.count, 1), visibleRowLimit)
        return CGFloat(rows) * (metrics.rowHeight + 1) + (UD.Space.xxs + 2) * 2
    }

    var body: some View {
        let files = state.value.visibleFiles
        Group {
            if files.isEmpty {
                // 只有未跟踪的文件、又关掉了「包含未跟踪的文件」。
                Text("没有已跟踪文件的改动，未跟踪的文件已排除")
                    .udTextStyle(.label)
                    .foregroundStyle(UD.text3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                NativeList(
                    // 第一行上面留 6pt。
                    sections: [NativeListSection(header: .init(height: 5, view: nil), rows: files)],
                    metrics: Self.metrics,
                    row: { file, _ in Self.row(file, checked: state.value.isChecked(file.path)) },
                    onClick: { file, _ in state.value.toggle(file.path) },
                    onCheckbox: { state.value.toggle($0.path) },
                    accessibilityLabel: String(localized: "要储藏的文件")
                )
            }
        }
        .overlay { RoundedRectangle(cornerRadius: UD.Radius.md, style: .continuous).strokeBorder(UD.border, lineWidth: 1).allowsHitTesting(false) }
    }

    // MARK: - 文件行

    private static let metrics = NativeListMetrics(rowHeight: 24, bottomPadding: UD.Space.xs)
    private static let titleFont = DrawFont.system(12.5)
    private static let directoryFont = DrawFont.system(11)
    private static let stagedFont = DrawFont.system(10.5)

    /// 一行文件：勾选框 + 状态徽标 + 文件名 / 目录。整行可点（勾选 / 取消勾选）。
    private static func row(_ file: StashCandidate, checked: Bool) -> NativeRow {
        let path = file.path as NSString
        var items: [NativeRow.Item] = [
            .checkbox(checked ? .on : .off),
            .badge(file.code),
            .text(.init(string: path.lastPathComponent, font: titleFont, color: NativeRowInk.text, priority: 1)),
        ]
        if !path.deletingLastPathComponent.isEmpty {
            items.append(.text(.init(string: path.deletingLastPathComponent, font: directoryFont, color: NativeRowInk.text3, truncation: .byTruncatingHead)))
        }
        items.append(.spacer(min: 0))
        if file.isStaged {
            items.append(.text(.init(string: String(localized: "已暂存"), font: stagedFont, color: NativeRowInk.text3, priority: 2)))
        }
        return NativeRow(
            items: items, toolTip: file.originalPath.map { "\($0) → \(file.path)" } ?? file.path,
            accessibility: .init(label: file.path, value: checked ? String(localized: "要储藏") : String(localized: "不储藏"),
                                 identifier: "stash-file:\(file.path)", isSelected: checked))
    }
}
