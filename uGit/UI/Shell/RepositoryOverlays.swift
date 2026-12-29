import GitKit
import SwiftUI
import UDesignKit

/// 写操作失败的提示框：说明 + 可滚动的 git 原始输出（hook 输出、推送被拒原因等）。
struct RepositoryAlertModal: View {
    let alert: RepositoryAlert
    let onDismiss: () -> Void
    var onRecover: (RepositoryAlert.Recovery) -> Void = { _ in }
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        AppKitModal(id: alert.id, width: 520, onDismiss: onDismiss) {
            RepositoryAlertView(alert: alert, onDismiss: onDismiss) { recovery in
                onDismiss()
                if recovery == .openAccountSettings {
                    UserDefaults.standard.set(SettingsRoot.Tab.accounts.rawValue, forKey: SettingsRoot.tabKey)
                    openSettings()
                }
                onRecover(recovery)
            }
        }
    }
}

final class RepositoryAlertView: NSView {
    init(alert: RepositoryAlert, onDismiss: @escaping () -> Void, onRecover: @escaping (RepositoryAlert.Recovery) -> Void) {
        super.init(frame: .zero)
        let message = UDLabel(alert.message, style: .note, color: UDNSColor.text2)
        message.isSelectable = true
        let header = UDDialogStack.row([
            UDSymbolView("exclamationmark.octagon", size: 18, weight: .medium, color: UDNSColor.danger),
            UDDialogStack.group([UDLabel(alert.title, style: UDDialogStack.titleStyle), message], spacing: 4),
        ], spacing: UD.Space.lg)
        header.alignment = .top

        var leading: [NSView] = [UDDialogStack.spacer()]
        if let detail = alert.detail {
            leading.insert(UDButtonView(String(localized: "复制输出"), style: .ghost) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(GitErrorPresentation.plainOutput(detail), forType: .string)
            }, at: 0)
        }
        if let recovery = alert.recovery {
            leading.append(UDButtonView(Self.recoveryTitle(recovery), style: .secondary) { onRecover(recovery) })
        }
        let ok = UDButtonView(String(localized: "好"), onPress: onDismiss)
        ok.keyEquivalent = "\r"
        pin(UDDialogStack(rows: [header] + (alert.detail.map { [TerminalOutputView($0, maxHeight: 260)] } ?? []),
                          footer: UDDialogStack.row(leading + [ok], spacing: UD.Space.sm)))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func recoveryTitle(_ recovery: RepositoryAlert.Recovery) -> String {
        switch recovery {
        case .removeLockFile: String(localized: "删除锁文件")
        case .openAccountSettings: String(localized: "打开账号设置")
        }
    }
}

// MARK: - 分支对话框

struct BranchDialogView: View {
    let repository: RepositoryModel
    let dialog: BranchDialog
    /// 可选：部分界面测试不注入托管服务。
    @Environment(HostingServices.self) private var hosting: HostingServices?

    var body: some View {
        let hostingModel = hosting?.model(for: repository)
        let hostingDefault = { hostingModel?.context != nil ? hostingModel?.defaultBranch : nil }
        if case .delete(let branch) = dialog, branch.isRemote {
            AppKitConfirmModal(
                id: dialog.id,
                title: String(localized: "删除远端分支 \(branch.displayName)？"),
                message: String(localized: "会从远端删除此分支（git push --delete），其他人也将看不到它。"),
                confirmTitle: String(localized: "删除"),
                onCancel: { repository.branchDialog = nil },
                onConfirm: {
                    repository.branchDialog = nil
                    repository.deleteRemoteBranch(branch)
                }
            )
        } else {
            AppKitModal(id: dialog.id, width: width, onDismiss: { repository.branchDialog = nil }) {
                let dialogs = BranchDialogs(repository: repository, hostingDefault: hostingDefault)
                return switch dialog {
                case .create(let start): dialogs.create(from: start)
                case .rename(let branch): dialogs.rename(branch)
                case .delete(let branch): dialogs.delete(branch)
                case .deleteMany(let branches): dialogs.delete(branches)
                case .switchWithChanges(let target): dialogs.switchWithChanges(to: target)
                case .chooseBranch(let operation, let preselected): dialogs.choose(for: operation, preselected: preselected)
                }
            }
        }
    }

    private var width: CGFloat {
        if case .chooseBranch = dialog { return 480 }
        return 420
    }
}

/// 分支名的本地预校验（最终以 `git check-ref-format` 为准，失败会在提示框里给出原因）。
enum BranchNameValidation {
    static func message(for name: String, existing: [GitBranch]) -> String? {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        if trimmed.isEmpty { return nil }
        if trimmed.contains(" ") { return String(localized: "分支名不能包含空格") }
        let forbidden = ["..", "~", "^", ":", "?", "*", "[", "\\", "@{"]
        if forbidden.contains(where: trimmed.contains) || trimmed.hasPrefix("-") || trimmed.hasSuffix("/")
            || trimmed.hasSuffix(".lock") || trimmed.hasSuffix(".") || trimmed.hasPrefix("/") {
            return String(localized: "分支名不合法")
        }
        if existing.contains(where: { !$0.isRemote && $0.name == trimmed }) {
            return String(localized: "已有同名分支")
        }
        return nil
    }
}

/// 分支对话框的内容。
struct BranchDialogs {
    let repository: RepositoryModel
    /// 托管平台上设的默认分支（没有托管信息时为 nil）。
    let hostingDefault: () -> String?

    private func close() { repository.branchDialog = nil }

    func create(from start: GitBranch?) -> NSView {
        let repository = repository
        let name = UDTextFieldView(placeholder: String(localized: "分支名，如 feature/login"), monospaced: true)
        let checkout = UDCheckboxView(String(localized: "创建后切换到该分支"), isOn: true)
        name.focus()
        return DialogFormView(
            title: String(localized: "新建分支"),
            message: String(localized: "基于 \(start?.displayName ?? repository.branchLabel ?? "HEAD")"),
            confirmTitle: String(localized: "创建"), rows: [name, DialogFormView.row(checkout)], onCancel: close
        ) { dialog in
            name.errorMessage = BranchNameValidation.message(for: name.text, existing: repository.branches)
            dialog.canConfirm = !name.text.trimmingCharacters(in: .whitespaces).isEmpty && name.errorMessage == nil
        } onConfirm: {
            repository.branchDialog = nil
            repository.createBranch(name.text.trimmingCharacters(in: .whitespaces), startPoint: start?.displayName, checkout: checkout.isOn)
        }
    }

    func rename(_ branch: GitBranch) -> NSView {
        let repository = repository
        let name = UDTextFieldView(placeholder: branch.name, text: branch.name, monospaced: true)
        name.focus()
        return DialogFormView(
            title: String(localized: "重命名分支 \(branch.name)"),
            message: branch.upstream.map { String(localized: "只改本地分支名，远端分支 \($0) 不会改名。") },
            confirmTitle: String(localized: "重命名"), rows: [name], onCancel: close
        ) { dialog in
            let trimmed = name.text.trimmingCharacters(in: .whitespaces)
            name.errorMessage = BranchNameValidation.message(for: name.text, existing: repository.branches.filter { $0.refName != branch.refName })
            dialog.canConfirm = !trimmed.isEmpty && trimmed != branch.name && name.errorMessage == nil
        } onConfirm: {
            repository.branchDialog = nil
            repository.renameBranch(branch, to: name.text.trimmingCharacters(in: .whitespaces))
        }
    }

    /// 删本地分支。删当前分支（「分支 ▸ 删除…」）时先切到默认分支（同 Desktop）；没有可切的默认分支就不能删。
    func delete(_ branch: GitBranch) -> NSView {
        let repository = repository, hostingDefault = hostingDefault
        func fallback() -> GitBranch? {
            guard branch.isHead, let target = repository.defaultBranch(hostingDefault: hostingDefault()),
                  repository.isDistinctFromCurrent(target) else { return nil }
            return target
        }
        let force = UDCheckboxView(String(localized: "即使有未合并的提交也删除（-D）"))
        var options: [NSView] = [DialogFormView.row(force)]
        var alsoRemote: UDCheckboxView?
        if let upstream = branch.upstream, branch.tracking != .gone, repository.splitRemoteBranch(upstream) != nil {
            let box = UDCheckboxView(String(localized: "同时删除远端分支 \(upstream)"))
            alsoRemote = box
            options.append(box)
        }
        return DialogFormView(
            title: String(localized: "删除分支 \(branch.name)？"),
            message: String(localized: "只删除分支引用，提交在一段时间内仍可通过 reflog 找回。"),
            confirmTitle: String(localized: "删除"), confirmStyle: .danger,
            rows: [UDDialogStack.group(options, spacing: UD.Space.sm)], onCancel: close
        ) { dialog in
            guard branch.isHead else { return }
            let target = fallback()
            dialog.message = target.map { String(localized: "这是当前分支：会先切换到 \($0.displayName)（未提交的改动一并带过去），再删除。提交在一段时间内仍可通过 reflog 找回。") }
                ?? String(localized: "这是当前分支，且找不到可切换的默认分支。请先切换到其他分支再删除。")
            dialog.canConfirm = target != nil
        } onConfirm: { [alsoRemote] in
            repository.branchDialog = nil
            repository.deleteBranch(branch, force: force.isOn, alsoRemote: alsoRemote?.isOn ?? false, switchingTo: fallback())
        }
    }

    /// 分支页多选后一起删：列出要删的全部名字；已检出的不删并说明。
    func delete(_ branches: [GitBranch]) -> NSView {
        let repository = repository
        let names = TerminalOutputView(maxHeight: 160)
        names.setAccessibilityLabel(String(localized: "要删除的分支"))
        let force = UDCheckboxView(String(localized: "即使有未合并的提交也删除（-D）"))
        let forceRow = DialogFormView.row(force)
        return DialogFormView(
            title: "", confirmTitle: String(localized: "删除"), confirmStyle: .danger, rows: [names, forceRow], onCancel: close
        ) { dialog in
            let targets = repository.deletableBranches(branches)
            let hasLocal = targets.contains { !$0.isRemote }
            let skipped = branches.count - targets.count
            dialog.title = String(localized: "删除 \(targets.count) 个分支？")
            dialog.message = [
                hasLocal ? String(localized: "本地分支只删除分支引用，提交在一段时间内仍可通过 reflog 找回。") : nil,
                targets.contains(where: \.isRemote) ? String(localized: "远端分支会从远端删除（git push --delete），其他人也将看不到它们。") : nil,
                skipped > 0 ? String(localized: "另有 \(skipped) 个已检出的分支不会删除。") : nil,
            ].compactMap { $0 }.joined(separator: "\n")
            names.text = targets.map(\.displayName).joined(separator: "\n")
            names.isHidden = targets.isEmpty
            forceRow.isHidden = !hasLocal
            dialog.canConfirm = !targets.isEmpty
        } onConfirm: {
            repository.branchDialog = nil
            repository.deleteBranches(repository.deletableBranches(branches), force: force.isOn)
        }
    }

    func switchWithChanges(to target: BranchSwitchTarget) -> NSView {
        let repository = repository
        let current = repository.currentBranchName ?? String(localized: "当前位置")
        let policy = UDRadioCardsView(selection: BranchSwitchChangesPolicy.bring, options: [
            (.bring, String(localized: "把改动带到 \(target.localName)"), String(localized: "先储藏，切换后在新分支上恢复。冲突时改动会留在储藏里。")),
            (.leave, String(localized: "把改动留在 \(current)"), String(localized: "储藏起来再切换，之后可以在「储藏」页恢复。")),
        ])
        return DialogFormView(
            title: String(localized: "切换到 \(target.localName)"),
            message: String(localized: "工作区里有未提交的改动。"),
            confirmTitle: String(localized: "切换"), rows: [policy], onCancel: close
        ) {
            repository.branchDialog = nil
            repository.switchBranch(to: target, changes: policy.selection)
        }
    }
}

// MARK: - 凭据弹窗

/// askpass 弹窗：HTTPS 登录（用户名 + 密码 / token，可存钥匙串）、ssh 口令、主机指纹确认、其他输入。
struct CredentialPromptModal: View {
    let prompt: CredentialPrompt
    let onRespond: (CredentialPromptResponse) -> Void

    var body: some View {
        AppKitModal(id: prompt.id, width: 420, onDismiss: { onRespond(.cancelled) }) {
            CredentialPromptView(prompt: prompt, onRespond: onRespond)
        }
    }
}

final class CredentialPromptView: NSView {
    private let prompt: CredentialPrompt
    private let onRespond: (CredentialPromptResponse) -> Void

    private let usernameField = UDTextFieldView(label: String(localized: "用户名"), placeholder: String(localized: "用户名"))
    private let secretField: UDTextFieldView
    private let saveCheckbox = UDCheckboxView(String(localized: "认证成功后保存到钥匙串"), isOn: true)
    private let submitButton = UDButtonView(String(localized: "继续"))

    init(prompt: CredentialPrompt, onRespond: @escaping (CredentialPromptResponse) -> Void) {
        self.prompt = prompt
        self.onRespond = onRespond
        secretField = switch prompt.kind {
        case .login:
            UDTextFieldView(label: String(localized: "密码或令牌"), placeholder: String(localized: "密码或访问令牌"), isSecure: true, revealable: true)
        case .secret: UDTextFieldView(placeholder: String(localized: "口令"), isSecure: true, revealable: true)
        case .confirmation, .text: UDTextFieldView()
        }
        super.init(frame: .zero)

        let header = UDDialogStack.row([
            UDSymbolView(icon, size: 16, weight: .medium), UDLabel(title, style: UDDialogStack.titleStyle), UDDialogStack.spacer(),
        ], spacing: UD.Space.sm)
        pin(UDDialogStack(rows: [header] + makeRows(), footer: UDDialogStack.footer(buttons: makeButtons())))

        usernameField.onChange = { [weak self] _ in self?.updateSubmit() }
        secretField.onChange = { [weak self] _ in self?.updateSubmit() }
        secretField.onSubmit = { [weak self] in self?.submit() }
        updateSubmit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeRows() -> [NSView] {
        func selectable(_ text: String) -> UDLabel {
            let label = UDLabel(text, style: .code, color: UDNSColor.text2)
            label.isSelectable = true
            return label
        }
        switch prompt.kind {
        case .login(let host, let name, let locked):
            usernameField.text = name ?? ""
            usernameField.isEnabled = !locked
            (locked ? secretField : usernameField).focus()
            UDKeyLoop.connect([usernameField, secretField, saveCheckbox])
            return [UDLabel(String(localized: "\(host.description) 需要认证。密码栏也可填写访问令牌（token）。"), style: .note, color: UDNSColor.text2),
                    usernameField, secretField, UDDialogStack.row([saveCheckbox, UDDialogStack.spacer()])]
        case .secret(_, let detail):
            secretField.focus()
            return [selectable(detail), secretField]
        case .confirmation(let text):
            return [TerminalOutputView(text, maxHeight: 200)]
        case .text(let text):
            secretField.focus()
            return [selectable(text), secretField]
        }
    }

    private func makeButtons() -> [NSView] {
        if case .confirmation = prompt.kind {
            let trust = UDButtonView(String(localized: "信任并继续")) { [onRespond] in onRespond(.confirmed(true)) }
            trust.keyEquivalent = "\r"
            return [UDButtonView(String(localized: "拒绝"), style: .secondary) { [onRespond] in onRespond(.confirmed(false)) }, trust]
        }
        submitButton.onPress = { [weak self] in self?.submit() }
        submitButton.keyEquivalent = "\r"
        return [UDButtonView(String(localized: "取消"), style: .secondary) { [onRespond] in onRespond(.cancelled) }, submitButton]
    }

    private var icon: String {
        switch prompt.kind {
        case .login: "person.badge.key"
        case .secret: "key"
        case .confirmation: "checkmark.shield"
        case .text: "questionmark.bubble"
        }
    }

    private var title: String {
        switch prompt.kind {
        case .login(let host, _, _): String(localized: "登录 \(host.hostWithPort)")
        case .secret(let title, _): title
        case .confirmation: String(localized: "确认远端主机")
        case .text: String(localized: "git 需要输入")
        }
    }

    private var username: String { usernameField.text.trimmingCharacters(in: .whitespaces) }

    private var canSubmit: Bool {
        if case .login = prompt.kind { return !username.isEmpty && !secretField.text.isEmpty }
        return true
    }

    private func updateSubmit() { submitButton.isEnabled = canSubmit }

    private func submit() {
        guard canSubmit else { return }
        if case .login = prompt.kind {
            onRespond(.login(username: username, password: secretField.text, save: saveCheckbox.isOn))
        } else {
            onRespond(.text(secretField.text))
        }
    }
}
