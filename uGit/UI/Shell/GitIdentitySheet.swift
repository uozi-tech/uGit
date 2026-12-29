import AppKit
import GitKit
import HostingKit
import SwiftUI
import UDesignKit

/// 「设置 git 身份」弹窗：姓名 + 邮箱，写到用户级（全部仓库）或只写这个仓库；有托管账号时可一键填入。
struct GitIdentitySheet: View {
    let prompt: GitIdentityPrompt
    /// 可选：部分界面测试不注入托管服务。
    @Environment(HostingServices.self) private var hosting: HostingServices?

    var body: some View {
        AppKitModal(id: prompt.id, width: 460, onDismiss: { if !prompt.isSaving { prompt.cancel() } }) {
            GitIdentityFormView(prompt: prompt, accounts: hosting?.accounts.accounts ?? [])
        }
    }
}

final class GitIdentityFormView: NSView {
    private let prompt: GitIdentityPrompt

    let nameField = UDTextFieldView(label: String(localized: "姓名"), placeholder: String(localized: "提交里显示的作者名"))
    let emailField = UDTextFieldView(label: String(localized: "邮箱"), placeholder: "you@example.com")
    private let scopeControl: UDSegmentedView<GitConfigScope>
    private let errorLabel = UDLabel(style: .note, color: UDNSColor.danger)
    private let validationLabel = UDLabel(style: .note, color: UDNSColor.caution, yieldsWidth: true)
    private let laterButton = UDButtonView(String(localized: "稍后"), style: .secondary)
    let saveButton: UDButtonView
    private var observation: UDObservation?

    init(prompt: GitIdentityPrompt, accounts: [HostingAccount]) {
        self.prompt = prompt
        scopeControl = UDSegmentedView(selection: prompt.scope, options: [
            (.global, String(localized: "所有仓库（用户级）")),
            (.repository, String(localized: "仅此仓库")),
        ]) { prompt.scope = $0 }
        saveButton = UDButtonView("")
        super.init(frame: .zero)
        saveButton.title = saveTitle
        if let account = accounts.first { prompt.fill(from: account) }

        nameField.onChange = { prompt.name = $0 }
        emailField.onChange = { prompt.email = $0 }
        for field in [nameField, emailField] { field.onSubmit = { [weak self] in self?.save() } }
        laterButton.onPress = { prompt.cancel() }
        saveButton.onPress = { [weak self] in self?.save() }
        saveButton.keyEquivalent = "\r"

        var rows: [NSView] = [
            UDDialogStack.group([
                UDLabel(String(localized: "设置 git 身份"), style: UDDialogStack.titleStyle),
                UDLabel(explanation, style: .note, color: UDNSColor.text2),
            ]),
            nameField, emailField,
        ]
        if !accounts.isEmpty { rows.append(makeAccountsRow(accounts)) }
        if prompt.repository != nil {
            scopeControl.setAccessibilityLabel(String(localized: "用于"))
            rows.append(UDDialogStack.group([
                UDLabel(String(localized: "用于"), style: .label, color: UDNSColor.text3),
                UDDialogStack.row([scopeControl, UDDialogStack.spacer()], spacing: 0),
            ]))
        }
        rows.append(errorLabel)
        pin(UDDialogStack(rows: rows, footer: UDDialogStack.footer(message: validationLabel, buttons: [laterButton, saveButton])))
        UDKeyLoop.connect([nameField, emailField, laterButton, saveButton])
        observation = UDObservation { [weak self] in self?.render() }
        nameField.focus()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeAccountsRow(_ accounts: [HostingAccount]) -> NSView {
        let buttons = accounts.prefix(3).map { account in
            UDButtonView(account.login, style: .ghost, height: 24) { [prompt] in
                prompt.name = ""
                prompt.email = ""
                prompt.fill(from: account)
            }
        }
        return UDDialogStack.row([UDLabel(String(localized: "从账号填入"), style: .note, color: UDNSColor.text3)] + buttons + [UDDialogStack.spacer()],
                                 spacing: UD.Space.sm)
    }

    private func render() {
        nameField.text = prompt.name
        emailField.text = prompt.email
        scopeControl.selection = prompt.scope
        errorLabel.text = prompt.errorMessage ?? ""
        errorLabel.isHidden = prompt.errorMessage == nil
        let problem = prompt.validationMessage
        validationLabel.text = prompt.name.isEmpty && prompt.email.isEmpty ? "" : problem ?? ""
        laterButton.isEnabled = !prompt.isSaving
        saveButton.isLoading = prompt.isSaving
        saveButton.isEnabled = problem == nil && !prompt.isSaving
    }

    private func save() {
        guard prompt.validationMessage == nil else { return }
        Task { [prompt] in await prompt.save() }
    }

    private var explanation: String {
        switch prompt.reason {
        case .onboarding:
            String(localized: "提交会用这里的姓名和邮箱署名（git 的 user.name / user.email）。托管平台按邮箱把提交关联到你的账号。")
        case .beforeCommit:
            String(localized: "尚未设置 git 身份。git 会用系统用户名和主机名生成署名，推送后无法关联到你的账号；请先设置再提交。")
        case .newRepository:
            String(localized: "首个提交需要署名。设置后继续创建；选「稍后」仍会创建仓库，但暂不提交。")
        case .operationFailed:
            String(localized: "刚才的操作需要创建提交，但 git 无法获取你的身份。设置后请重试该操作。")
        }
    }

    private var saveTitle: String {
        switch prompt.reason {
        case .beforeCommit: String(localized: "保存并提交")
        case .newRepository: String(localized: "保存并继续")
        case .onboarding, .operationFailed: String(localized: "保存")
        }
    }
}
