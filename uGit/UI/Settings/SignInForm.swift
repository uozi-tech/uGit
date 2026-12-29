import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// 「地址 + 个人访问令牌」登录弹层（GitHub.com 令牌登录、GitHub Enterprise、Gitea）。
/// 提交后先用令牌调 `/user`、`/user/emails` 校验，成功才保存账号。
/// GitHub.com 设备码、Gitea 浏览器登录的弹层里「改用访问令牌」也打开它（Gitea 带上已填的地址）。
struct SignInForm: View {
    let kind: SignInKind
    var initialAddress = ""
    let onClose: () -> Void

    @Environment(HostingServices.self) private var hosting
    @State private var submission = DialogState(DialogSubmission())

    var body: some View {
        AppKitModal(id: [kind.id, initialAddress], width: 440, onDismiss: { if !submission.value.isRunning { onClose() } }) {
            Self.content(kind: kind, initialAddress: initialAddress, signIn: hosting.signIn, submission: submission, onClose: onClose)
        }
    }

    static func content(kind: SignInKind, initialAddress: String, signIn: SignInCoordinator, submission: DialogState<DialogSubmission>,
                        onClose: @escaping () -> Void) -> DialogFormView {
        let address = SignInAddressField(kind: kind, text: initialAddress)
        let token = UDTextFieldView(label: String(localized: "个人访问令牌"), placeholder: String(localized: "粘贴令牌"), monospaced: true,
                                    isSecure: true, revealable: true)
        let needsAddress = kind != .gitHubDotCom
        // 带着地址打开时焦点直接给令牌框。
        (needsAddress && initialAddress.isEmpty ? address.field : token).focus()
        return DialogFormView(title: String(localized: "登录 \(kind.title)"), message: explanation(kind), confirmTitle: String(localized: "登录"),
                              rows: (needsAddress ? [address] : []) + [token], onCancel: onClose) { dialog in
            token.errorMessage = submission.value.error
            dialog.isBusy = submission.value.isRunning
            dialog.confirmTitle = dialog.isBusy ? String(localized: "登录中…") : String(localized: "登录")
        } onConfirm: {
            let (address, token) = (address.field.text, token.text)
            submission.run({ _ = try await signIn.signIn(kind: kind, address: address, token: token) }, onSuccess: onClose)
        }
    }

    private static func explanation(_ kind: SignInKind) -> String {
        switch kind {
        case .gitHubDotCom:
            String(localized: "在 GitHub 的「Settings › Developer settings › Personal access tokens」中生成令牌，需要 repo、read:org、user、workflow 权限。")
        case .gitHubEnterprise:
            String(localized: "填写 GitHub Enterprise 的网页地址，以及在该实例上生成的个人访问令牌。")
        case .gitea:
            String(localized: "填写 Gitea 的网页地址（非标准端口请写上端口），以及在「设置 › 应用」中生成的访问令牌（需要仓库与用户的读写权限）。")
        }
    }
}

/// 「地址」输入框，下面跟着写出由它得到的 API 地址。
final class SignInAddressField: NSView {
    let field: UDTextFieldView
    private let kind: SignInKind
    private let api = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)

    init(kind: SignInKind, text: String) {
        self.kind = kind
        field = UDTextFieldView(label: String(localized: "地址"), placeholder: kind == .gitea ? "https://git.example.com:3000" : "https://github.example.com",
                                text: text, monospaced: true)
        super.init(frame: .zero)
        pin(UDDialogStack.group([field, api], spacing: UD.Space.sm))
        field.onChange = { [weak self] _ in self?.showAPI() }
        showAPI()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func showAPI() {
        let typed = !field.text.trimmingCharacters(in: .whitespaces).isEmpty
        let endpoint = typed ? kind.endpoint(address: field.text)?.endpointString : nil
        api.text = endpoint.map { String(localized: "API：\($0)") } ?? ""
        api.isHidden = endpoint == nil
    }
}
