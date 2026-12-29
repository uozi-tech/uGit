import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// GitHub.com 设备码登录弹层：打开即取验证码，大号显示、可一键复制；「复制并打开 GitHub」先把码放进剪贴板
/// 再打开输入页；等待授权时可取消，验证码过期可重新获取；左下角可改用访问令牌。登录成功自动关闭。
struct GitHubDeviceSignInSheet: View {
    let onClose: () -> Void
    let onUseToken: () -> Void

    @Environment(HostingServices.self) private var hosting

    var body: some View {
        let signIn = hosting.signIn
        AppKitModal(id: 0, width: 440, onDismiss: close) {
            GitHubDeviceSignInView(signIn: signIn, onClose: close, onUseToken: {
                signIn.cancelGitHubDeviceFlow()
                onUseToken()
            })
        }
        .onAppear {
            if !signIn.deviceFlow.isInProgress { signIn.startGitHubDeviceFlow() }
        }
        .onChange(of: signIn.deviceFlow) { _, state in
            if case .succeeded = state { onClose() }
        }
    }

    private func close() {
        hosting.signIn.cancelGitHubDeviceFlow()
        onClose()
    }
}

final class GitHubDeviceSignInView: NSView {
    private let signIn: SignInCoordinator
    private let codeLabel = UDLabel(style: UDTextStyle(size: 28, line: 36, weight: .semibold, isMonospaced: true), lines: 1, yieldsWidth: true)
    private let codeRow: NSView
    private let openButton: UDButtonView
    private let status = DialogStatusLine()
    private let retryButton: UDButtonView
    private let closeButton: UDButtonView
    private var observation: UDObservation?

    init(signIn: SignInCoordinator, onClose: @escaping () -> Void, onUseToken: @escaping () -> Void) {
        self.signIn = signIn
        codeLabel.isSelectable = true
        let copy = UDButtonView(String(localized: "复制"), style: .ghost, systemImage: "doc.on.doc", height: 28) { signIn.copyGitHubUserCode() }
        let code = UDDialogStack.row([codeLabel, copy], spacing: UD.Space.sm)
        code.edgeInsets = NSEdgeInsets(top: UD.Space.md, left: UD.Space.lg, bottom: UD.Space.md, right: UD.Space.lg)
        codeRow = WellView(code)
        openButton = UDButtonView(String(localized: "复制验证码并打开 GitHub"), systemImage: "arrow.up.forward.square", fillsWidth: true) {
            signIn.openGitHubVerificationPage()
        }
        retryButton = UDButtonView(String(localized: "重试"), height: 28) { signIn.startGitHubDeviceFlow() }
        closeButton = UDButtonView(String(localized: "取消"), style: .secondary, onPress: onClose)
        super.init(frame: .zero)
        let useToken = UDButtonView(String(localized: "改用访问令牌"), style: .link, onPress: onUseToken)
        let content = UDDialogStack.group([codeRow, openButton, status, UDDialogStack.row([retryButton, UDDialogStack.spacer()])], spacing: UD.Space.md)
        pin(UDDialogStack(title: String(localized: "登录 GitHub.com"), rows: [
            UDLabel(String(localized: "在浏览器中打开 GitHub 的设备授权页，输入下面的验证码并授权 uGit。授权完成后这里会自动登录。"),
                    style: .note, color: UDNSColor.text2),
            content,
        ], footer: UDDialogStack.row([useToken, UDDialogStack.spacer(), closeButton], spacing: UD.Space.sm)))
        UDKeyLoop.connect([copy, openButton, retryButton, useToken, closeButton])
        observation = UDObservation { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func render() {
        let state = signIn.deviceFlow
        var code: GitHubDeviceCode?
        var retry: String?
        switch state {
        case .idle, .requestingCode:
            status.show(String(localized: "正在向 GitHub 获取验证码…"), busy: true)
        case .waitingForUser(let value):
            code = value
            status.show(String(localized: "等待你在浏览器中完成授权…（验证码 \(UFormat.time(value.expiresAt)) 前有效）"), busy: true)
        case .finishing:
            status.show(String(localized: "已授权，正在完成登录…"), busy: true)
        case .expired:
            status.show(String(localized: "验证码已过期，请重新获取。"), color: UDNSColor.caution)
            retry = String(localized: "重新获取验证码")
        case .failed(let message):
            status.show(message, color: UDNSColor.danger)
            retry = String(localized: "重试")
        case .succeeded(let login):
            status.show(String(localized: "已登录 \(login)"), color: UDNSColor.success)
        }
        codeLabel.text = code?.userCode ?? ""
        codeLabel.setAccessibilityLabel(code.map { String(localized: "验证码 \($0.userCode)") })
        codeRow.isHidden = code == nil
        openButton.isHidden = code == nil
        if let retry { retryButton.title = retry }
        retryButton.superview?.isHidden = retry == nil
        closeButton.title = state.isInProgress ? String(localized: "取消") : String(localized: "关闭")
    }
}

/// Gitea 登录弹层：填地址，默认「用浏览器登录」（本机回环回调 + 内置公共客户端），左下角可改用访问令牌。
/// 登录成功自动关闭。
struct GiteaSignInSheet: View {
    var initialAddress = ""
    let onClose: () -> Void
    let onUseToken: (String) -> Void

    @Environment(HostingServices.self) private var hosting

    var body: some View {
        let signIn = hosting.signIn
        AppKitModal(id: initialAddress, width: 460, onDismiss: close) {
            Self.content(initialAddress: initialAddress, signIn: signIn, onClose: close, onUseToken: onUseToken)
        }
        .onAppear {
            // 上次留下的失败 / 成功状态不带进新弹层。
            if !signIn.browserFlow.isInProgress { signIn.cancelGiteaBrowserSignIn() }
        }
        .onChange(of: signIn.browserFlow) { _, state in
            if case .succeeded = state { onClose() }
        }
    }

    static func content(initialAddress: String, signIn: SignInCoordinator, onClose: @escaping () -> Void,
                        onUseToken: @escaping (String) -> Void) -> DialogFormView {
        let address = SignInAddressField(kind: .gitea, text: initialAddress)
        if initialAddress.isEmpty { address.field.focus() }
        let status = DialogStatusLine()
        let hint = UDLabel(String(localized: "如果授权页提示「Client ID not registered」，说明该实例停用了内置的 git-credential-oauth 客户端，请改用访问令牌。"),
                           style: .note, color: UDNSColor.text3)
        let progress = UDDialogStack.group([status, hint], spacing: UD.Space.xs)
        let useToken = UDButtonView(String(localized: "改用访问令牌"), style: .link) {
            signIn.cancelGiteaBrowserSignIn()
            onUseToken(address.field.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        return DialogFormView(
            title: String(localized: "登录 Gitea"),
            message: String(localized: "填写 Gitea 的网页地址（非标准端口请写上端口），在浏览器中授权 uGit 访问你的账号。需要 Gitea 1.19 或更新版本。"),
            confirmTitle: String(localized: "用浏览器登录"),
            rows: [address, progress], footerLeading: useToken, onCancel: onClose
        ) { dialog in
            let flow = signIn.browserFlow
            var waiting = false
            switch flow {
            case .idle, .succeeded: break
            case .starting: status.show(String(localized: "正在打开浏览器…"), busy: true)
            case .waitingForBrowser(let web):
                waiting = true
                status.show(String(localized: "已在浏览器中打开 \(web) 的授权页，完成授权后会自动回到 uGit…"), busy: true)
            case .finishing: status.show(String(localized: "已授权，正在完成登录…"), busy: true)
            case .failed(let message): status.show(message, color: UDNSColor.danger)
            }
            let quiet = switch flow {
            case .idle, .succeeded: true
            default: false
            }
            progress.isHidden = quiet
            hint.isHidden = !waiting
            address.field.isEnabled = !flow.isInProgress
            dialog.confirmButton.isHidden = flow.isInProgress
            dialog.canConfirm = !flow.isInProgress
        } onConfirm: {
            guard !signIn.browserFlow.isInProgress else { return }
            signIn.startGiteaBrowserSignIn(address: address.field.text)
        }
    }

    private func close() {
        hosting.signIn.cancelGiteaBrowserSignIn()
        onClose()
    }
}
