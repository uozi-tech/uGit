import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// 设置 → 账号：已登录账号列表（刷新资料 / 移除）与三种登录入口。
///
/// - GitHub.com：配置了 OAuth App（client id）时默认设备码登录（`GitHubDeviceSignInSheet`）；
///   没配置时说明原因，只提供个人访问令牌；
/// - GitHub Enterprise：地址 + 个人访问令牌；
/// - Gitea：填地址后默认用浏览器授权（`GiteaSignInSheet`，内置公共客户端 + 本机回环回调），可改用访问令牌。
///
/// 账号用于克隆 / PR / CI / 头像，以及 push / pull 时按主机（含端口）自动提供凭据。
struct AccountsSettingsView: View {
    /// 当前打开的登录弹层。
    enum SignInSheet: Equatable {
        case gitHubDevice
        case giteaBrowser(address: String)
        case token(SignInKind, address: String)
    }

    @Environment(HostingServices.self) private var hosting

    @State private var sheet: SignInSheet?
    @State private var removal: HostingAccount?
    @State private var activity = DialogState(AccountActivity())

    var body: some View {
        SettingsPage(make: makePage)
            .overlay { modals }
    }

    // MARK: - 页面

    private func makePage() -> SettingsPageView {
        let (hosting, activity) = (hosting, activity)
        let signedIn = SettingsRowList<[AccountRowKey]>(UDSettingsGroupView(title: String(localized: "已登录"), rows: []))
        return SettingsPageView(
            title: String(localized: "账号"),
            subtitle: String(localized: "登录 GitHub 或 Gitea 后，可以浏览托管仓库、查看 PR 与 CI 状态，推送、拉取时自动使用账号令牌。"),
            sections: [signedIn.group, UDSettingsGroupView(title: String(localized: "添加账号"), rows: addRows())]
        ) {
            signedIn.group.footer = activity.value.error ?? String(localized: "令牌保存在「钥匙串访问」里（服务名 uGit - <API 地址>）；移除账号会同时删除令牌。")
            let keys = hosting.accounts.accounts.map {
                AccountRowKey(account: $0, needsReauthentication: hosting.accounts.needsReauthentication($0), isRefreshing: activity.value.refreshing.contains($0.identifier))
            }
            signedIn.update(keys) {
                keys.isEmpty ? [UDSettingsBlockView(UDLabel(String(localized: "还没有登录任何账号"), color: UDNSColor.text3))] : keys.map(accountRow)
            }
        }
    }

    /// 一行账号：头像、显示名 + login、平台与地址，右侧刷新 / 移除。
    private func accountRow(_ key: AccountRowKey) -> NSView {
        let account = key.account
        let name = NSMutableAttributedString(string: account.friendlyName, attributes: [.font: UDTextStyle.body.nsFont, .foregroundColor: UDNSColor.text])
        if account.friendlyName != account.login {
            name.append(NSAttributedString(string: "  " + account.login, attributes: [.font: UDTextStyle.note.nsFont, .foregroundColor: UDNSColor.text3]))
        }
        let title = UDLabel(account.friendlyName, lines: 1, yieldsWidth: true)
        title.attributedStringValue = name
        var lines = [title, UDLabel("\(account.platform.displayName) · \(account.endpoint.webURL.absoluteString) · \(account.tokenKind.displayName)",
                                    style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)]
        if key.needsReauthentication {
            lines.append(UDLabel(String(localized: "钥匙串里找不到令牌，请重新登录"), style: .note, color: UDNSColor.caution, yieldsWidth: true))
        }
        let text = UDDialogStack.group(lines, spacing: 2)
        text.setContentHuggingPriority(.init(1), for: .horizontal)
        let primary = key.needsReauthentication
            ? UDButtonView(String(localized: "重新登录…"), style: .secondary, height: 28) { sheet = reauthenticationSheet(for: account) }
            : UDButtonView(String(localized: "刷新"), style: .ghost, height: 28, isLoading: key.isRefreshing) { refresh(account) }
        let remove = UDButtonView(String(localized: "移除"), style: .ghost, height: 28) { removal = account }
        return UDSettingsBlockView(UDDialogStack.row([
            AccountAvatarView(url: account.avatarURL, fallback: account.login, size: 28), text, UDDialogStack.row([primary, remove], spacing: UD.Space.xs),
        ], spacing: 12))
    }

    private func refresh(_ account: HostingAccount) {
        let (hosting, activity) = (hosting, activity)
        guard activity.value.refreshing.insert(account.identifier).inserted else { return }
        activity.value.error = nil
        Task {
            do {
                try await hosting.signIn.refreshProfile(account)
            } catch {
                activity.value.error = HostingErrorPresentation.message(for: error)
            }
            activity.value.refreshing.remove(account.identifier)
        }
    }

    /// 重新登录：按平台与原来的登录方式选弹层。
    private func reauthenticationSheet(for account: HostingAccount) -> SignInSheet {
        let address = account.endpoint.webURL.absoluteString
        switch account.platform {
        case .github:
            return hosting.signIn.isGitHubOAuthConfigured ? .gitHubDevice : .token(.gitHubDotCom, address: "")
        case .githubEnterprise:
            return .token(.gitHubEnterprise, address: address)
        case .gitea:
            return account.tokenKind == .oauth ? .giteaBrowser(address: address) : .token(.gitea, address: address)
        }
    }

    private func addRows() -> [NSView] {
        func row(_ icon: String, _ tint: Color, _ title: String, _ subtitle: String, button: String, opens: SignInSheet) -> NSView {
            UDSettingsListRowView(icon: .symbol(icon), tint: NSColor(tint), title: title, subtitle: subtitle,
                                  trailing: [UDButtonView(button, style: .secondary, height: 28) { sheet = opens }])
        }
        let configured = hosting.signIn.isGitHubOAuthConfigured
        return [
            row("chevron.left.forwardslash.chevron.right", Self.gitHubTint, "GitHub.com",
                configured ? String(localized: "在浏览器中输入验证码授权登录，也可以使用个人访问令牌")
                    : String(localized: "未配置 GitHub OAuth App（构建时缺少 Config/OAuth.local.xcconfig 的 client id），可改用个人访问令牌登录"),
                button: configured ? String(localized: "登录…") : String(localized: "使用令牌…"), opens: configured ? .gitHubDevice : .token(.gitHubDotCom, address: "")),
            row("building.2", Self.enterpriseTint, "GitHub Enterprise", String(localized: "填写实例地址与个人访问令牌（需要 repo、read:org、user 权限）"),
                button: String(localized: "添加…"), opens: .token(.gitHubEnterprise, address: "")),
            row("cup.and.saucer", Self.giteaTint, "Gitea", String(localized: "填写站点地址（可带端口）后用浏览器授权登录，也可以使用访问令牌"),
                button: String(localized: "添加…"), opens: .giteaBrowser(address: "")),
        ]
    }

    // MARK: - 弹层

    @ViewBuilder
    private var modals: some View {
        if let sheet {
            switch sheet {
            case .gitHubDevice:
                GitHubDeviceSignInSheet(
                    onClose: { self.sheet = nil },
                    onUseToken: { self.sheet = .token(.gitHubDotCom, address: "") }
                )
            case .giteaBrowser(let address):
                GiteaSignInSheet(
                    initialAddress: address,
                    onClose: { self.sheet = nil },
                    onUseToken: { self.sheet = .token(.gitea, address: $0) }
                )
            case .token(let kind, let address):
                SignInForm(kind: kind, initialAddress: address, onClose: { self.sheet = nil })
            }
        } else if let account = removal {
            AppKitConfirmModal(
                title: String(localized: "移除账号「\(account.login)」？"),
                message: String(localized: "将从 uGit 移除该账号，并删除钥匙串里保存的令牌。平台上的令牌不会被吊销。"),
                confirmTitle: String(localized: "移除"),
                onCancel: { removal = nil },
                onConfirm: {
                    hosting.accounts.remove(account)
                    removal = nil
                }
            )
        }
    }

    static let gitHubTint = UD.dyn(.hex(0xE6E6E6), .hex(0x24292F))
    static let enterpriseTint = UD.dyn(.hex(0x8CB4FF), .hex(0x2F5BB7))
    static let giteaTint = UD.dyn(.hex(0x8FD16A), .hex(0x5A9A35))
}

/// 账号行的一次性状态：正在刷新哪些、最近一次刷新的错误。
private struct AccountActivity {
    var refreshing: Set<String> = []
    var error: String?
}

private struct AccountRowKey: Equatable {
    let account: HostingAccount
    let needsReauthentication: Bool
    let isRefreshing: Bool
}

extension HostingAccount.TokenKind {
    var displayName: String {
        switch self {
        case .personalAccessToken: String(localized: "访问令牌")
        case .oauth: String(localized: "浏览器授权")
        }
    }
}

extension HostingPlatform {
    var displayName: String {
        switch self {
        case .github: "GitHub.com"
        case .githubEnterprise: "GitHub Enterprise"
        case .gitea: "Gitea"
        }
    }
}

/// 账号头像（网络图）；没有地址或加载失败时显示首字母。
///
/// 图从 `AvatarURLCache` 取：缓存里有就在 body 里同步拿到，懒列表的行重建、换选中的 PR 时不再先闪首字母。
struct AccountAvatar: View {
    let url: URL?
    let fallback: String
    let size: CGFloat

    @State private var loaded: NSImage?

    var body: some View {
        let image = url.flatMap { AvatarURLCache.shared.image(for: $0) } ?? loaded
        ZStack {
            if let image {
                Image(nsImage: image).resizable().interpolation(.high).aspectRatio(contentMode: .fill)
            } else {
                MonogramAvatar(text: fallback, size: size)
            }
        }
        .frame(width: size, height: size)
        .clipShape(Circle())
        .task(id: url) { await load() }
    }

    private func load() async {
        guard let url else {
            loaded = nil
            return
        }
        guard AvatarURLCache.shared.image(for: url) == nil else { return }
        loaded = nil   // 换了地址：别在新图到之前一直显示上一个人的头像
        let image = await AvatarURLCache.shared.load(url)
        guard !Task.isCancelled else { return }
        loaded = image
    }
}

/// 首字母占位头像。
struct MonogramAvatar: View {
    let text: String
    let size: CGFloat

    var body: some View {
        Circle()
            .fill(UD.uw06)
            .overlay {
                Text(String(text.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased())
                    .font(UD.font(size * 0.45, weight: .medium))
                    .foregroundStyle(UD.text2)
            }
            .frame(width: size, height: size)
    }
}

/// `AccountAvatar` 的 AppKit 版：按地址取图，取到之前是首字母。
final class AccountAvatarView: NSView {
    init(url: URL?, fallback: String, size: CGFloat) {
        super.init(frame: .zero)
        let picture = AvatarPictureView(size: size)
        pin(picture)
        let cached = url.flatMap { AvatarURLCache.shared.image(for: $0) }
        picture.show(cached, fallback: fallback)
        guard let url, cached == nil else { return }
        Task { [weak picture] in picture?.show(await AvatarURLCache.shared.load(url), fallback: fallback) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 圆形头像：有图画图，没有画首字母，外面一圈细边。
final class AvatarPictureView: NSView {
    private let size: CGFloat
    private var image: NSImage?
    private var fallback = ""

    init(size: CGFloat) {
        self.size = size
        super.init(frame: .zero)
        wantsLayer = true
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: size), heightAnchor.constraint(equalToConstant: size)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ image: NSImage?, fallback: String) {
        self.image = image
        self.fallback = fallback
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: bounds).addClip()
        if let image {
            // 短边铺满，长边居中裁掉。
            let scale = max(bounds.width / max(image.size.width, 1), bounds.height / max(image.size.height, 1))
            let fitted = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            NSGraphicsContext.current?.imageInterpolation = .high
            image.draw(in: NSRect(x: (bounds.width - fitted.width) / 2, y: (bounds.height - fitted.height) / 2, width: fitted.width, height: fitted.height))
        } else {
            NSColor(UD.uw06).setFill()
            bounds.fill()
            let text = NSAttributedString(string: String(fallback.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased(),
                                          attributes: [.font: DrawFont.system(size * 0.45, .medium), .foregroundColor: UDNSColor.text2])
            let measured = text.size()
            text.draw(at: NSPoint(x: (bounds.width - measured.width) / 2, y: (bounds.height - measured.height) / 2))
        }
        NSGraphicsContext.restoreGraphicsState()
        NSColor(UD.border).setStroke()
        NSBezierPath(ovalIn: bounds.insetBy(dx: 0.5, dy: 0.5)).stroke()
    }
}
