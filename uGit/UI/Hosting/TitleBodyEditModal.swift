import AppKit
import SwiftUI
import UDesignKit

/// 填写 / 编辑标题和正文的弹窗内容（PR 与 Issue 的编辑、新建 Issue 共用）。提交中禁用输入与按钮；失败时
/// 弹窗留着、原因显示在按钮上方；标题为空时不能提交。
enum TitleBodyDialog {
    static let width: CGFloat = 600

    struct Status {
        var canSave: Bool
        var isSaving: Bool
        var error: String?
    }

    /// 主按钮与提交中的文字、失败原因前缀（新建时换成「创建」）。
    struct Wording {
        var confirm = String(localized: "保存")
        var busy = String(localized: "正在保存…")
        var errorPrefix = String(localized: "保存失败")
    }

    /// - Parameters:
    ///   - accessory: 放在描述下面（新建 Issue 的标签 / 负责人 / 里程碑）。
    ///   - onEdit: 每次改动都带上当前的标题和正文。
    ///   - status: 读到的模型变了会自动重读。
    static func content(heading: String, titlePlaceholder: String, bodyPlaceholder: String, title: String, body: String, wording: Wording = Wording(),
                        accessory: NSView? = nil, onEdit: @escaping (_ title: String, _ body: String) -> Void, status: @escaping () -> Status,
                        onCancel: @escaping () -> Void, onSave: @escaping () -> Void) -> DialogFormView {
        let titleField = UDTextFieldView(label: String(localized: "标题"), placeholder: titlePlaceholder, text: title)
        let bodyArea = UDTextAreaView(label: String(localized: "描述"), placeholder: bodyPlaceholder, text: body, minHeight: 160, maxHeight: 360)
        titleField.onChange = { onEdit($0, bodyArea.text) }
        bodyArea.onChange = { onEdit(titleField.text, $0) }
        titleField.focus()
        let problem = UDLabel(style: .note)
        problem.isSelectable = true
        return DialogFormView(title: heading, confirmTitle: wording.confirm, rows: [titleField, bodyArea] + (accessory.map { [$0] } ?? []) + [problem],
                              onCancel: onCancel) { dialog in
            let status = status()
            titleField.isEnabled = !status.isSaving
            bodyArea.isEnabled = !status.isSaving
            problem.isHidden = status.error == nil && status.canSave
            problem.color = status.error == nil ? UDNSColor.caution : UDNSColor.danger
            problem.text = status.error.map { String(localized: "\(wording.errorPrefix)：\($0)") } ?? String(localized: "标题不能为空")
            dialog.isBusy = status.isSaving
            dialog.confirmTitle = status.isSaving ? wording.busy : wording.confirm
            dialog.canConfirm = status.canSave
        } onConfirm: { onSave() }
    }
}
