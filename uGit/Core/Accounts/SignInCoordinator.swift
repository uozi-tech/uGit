import AppKit
import Foundation
import HostingKit
import Observation
import os

/// 登录方式。
enum SignInKind: String, CaseIterable, Identifiable {
    /// GitHub.com：OAuth 设备码（配置了 OAuth App 时）或 PAT。
    case gitHubDotCom
    /// GitHub Enterprise：地址 + PAT。
    case gitHubEnterprise
    /// Gitea：地址 + 浏览器授权（OAuth2 + PKCE + 本机回环回调）或 PAT，端点归一化为 `<origin>/api/v1`（端口保留）。
    case gitea

    var id: String { rawValue }

    var title: String {
        switch self {
        case .gitHubDotCom: "GitHub.com"
        case .gitHubEnterprise: "GitHub Enterprise"
        case .gitea: "Gitea"
        }
    }

    /// 由用户输入的地址得到端点；地址不合法时为 nil。GitHub.com 忽略地址。
    func endpoint(address: String) -> HostingEndpoint? {
        switch self {
        case .gitHubDotCom: .gitHubDotCom
        case .gitHubEnterprise: HostingEndpoint.gitHubEnterprise(address)
        case .gitea: HostingEndpoint.gitea(address)
        }
    }
}

/// 登录流程：
///
/// - **GitHub.com 设备码**（`startGitHubDeviceFlow()`）：向 GitHub 要一个验证码 → 界面显示验证码，用户点「复制并打开」
///   时先把码放进剪贴板再打开 `verification_uri` → 按 `interval` 轮询换 token（`slow_down` 放慢、过期可重新获取、可取消）
///   → 拉资料 → 存账号（OAuth token，不过期、无 refresh token）。
/// - **Gitea 浏览器授权**（`startGiteaBrowserSignIn(address:)`）：本机 127.0.0.1 随机端口起一次性监听 → 默认浏览器打开
///   实例的授权页（内置公共客户端 `git-credential-oauth` + PKCE）→ 回调校验 state → 换 token → 拉资料 → 存账号与
///   refresh token（之后由 `AccountStore` 的续期器自动续期）。实例禁用了内置客户端时授权页报错、不会回调，
///   界面提示改用访问令牌。
/// - **地址 + 个人访问令牌**（`signIn(kind:address:token:)`）：三种平台都可用，作为备选。
@Observable
final class SignInCoordinator {
    enum DeviceFlowState: Equatable {
        case idle
        case requestingCode
        /// 等用户在浏览器里输入验证码并授权。
        case waitingForUser(GitHubDeviceCode)
        /// 已拿到 token，正在拉账号资料。
        case finishing
        /// 验证码过期，可以重新获取。
        case expired
        case failed(String)
        case succeeded(String)

        var isInProgress: Bool {
            switch self {
            case .requestingCode, .waitingForUser, .finishing: true
            default: false
            }
        }
    }

    enum BrowserFlowState: Equatable {
        case idle
        /// 正在起本机监听、打开浏览器。
        case starting
        /// 授权页已在浏览器打开，等回调。带实例网页地址（显示用）。
        case waitingForBrowser(String)
        /// 已收到回调，正在换 token、拉资料。
        case finishing
        case failed(String)
        case succeeded(String)

        var isInProgress: Bool {
            switch self {
            case .starting, .waitingForBrowser, .finishing: true
            default: false
            }
        }
    }

    private static let logger = Logger(subsystem: "com.uozi.uGit", category: "hosting")

    private(set) var deviceFlow: DeviceFlowState = .idle
    private(set) var browserFlow: BrowserFlowState = .idle

    @ObservationIgnored let gitHubOAuth: GitHubOAuthConfiguration?
    @ObservationIgnored private let store: AccountStore
    @ObservationIgnored private let clientConfiguration: HostingClientConfiguration
    @ObservationIgnored private var deviceTask: Task<Void, Never>?
    @ObservationIgnored private var browserTask: Task<Void, Never>?

    // 以下可注入（测试里不开浏览器、不碰剪贴板、不真的等、不真的起监听）。
    /// 用默认浏览器打开地址；打不开返回 false。
    @ObservationIgnored var openURL: (URL) -> Bool = { NSWorkspace.shared.open($0) }
    /// 把文字放进剪贴板。
    @ObservationIgnored var copyToPasteboard: (String) -> Void = { text in
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }
    /// 设备码轮询的等待。
    @ObservationIgnored var sleep: GitHubDeviceFlow.Sleep = { try await Task.sleep(for: $0) }
    /// 起收浏览器回调的本机监听。
    @ObservationIgnored var startRedirectReceiver: GiteaBrowserSignIn.StartReceiver = { state in
        try await LoopbackRedirectServer.start(expectedState: state, pages: await GiteaCallbackPages.pages())
    }

    init(store: AccountStore, clientConfiguration: HostingClientConfiguration, gitHubOAuth: GitHubOAuthConfiguration?) {
        self.store = store
        self.clientConfiguration = clientConfiguration
        self.gitHubOAuth = gitHubOAuth
    }

    var isGitHubOAuthConfigured: Bool { gitHubOAuth != nil }

    // MARK: - GitHub.com 设备码

    /// 取验证码并开始轮询。已在进行的会先取消。
    func startGitHubDeviceFlow() {
        guard let configuration = gitHubOAuth else { return }
        deviceTask?.cancel()
        deviceFlow = .requestingCode
        let flow = GitHubDeviceFlow(configuration: configuration, clientConfiguration: clientConfiguration, sleep: sleep)
        let clientConfiguration = clientConfiguration
        deviceTask = Task { [weak self] in
            do {
                let code = try await flow.requestCode()
                guard let self, !Task.isCancelled else { return }
                self.deviceFlow = .waitingForUser(code)
                let token = try await flow.pollForToken(code)
                guard !Task.isCancelled else { return }
                self.deviceFlow = .finishing
                var account = try await GitHubClient(endpoint: .gitHubDotCom, token: token, configuration: clientConfiguration)
                    .authenticatedAccount()
                account.tokenKind = .oauth
                guard !Task.isCancelled else { return }
                try self.store.upsert(account)
                Self.logger.notice("github device flow signed in \(account.identifier, privacy: .public)")
                self.deviceFlow = .succeeded(account.login)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                if case HostingError.oauth(.expired) = error {
                    self.deviceFlow = .expired
                } else {
                    Self.logger.error("github device flow failed: \(String(describing: error), privacy: .public)")
                    self.deviceFlow = .failed(HostingErrorPresentation.message(for: error))
                }
            }
        }
    }

    /// 复制验证码。
    func copyGitHubUserCode() {
        guard case let .waitingForUser(code) = deviceFlow else { return }
        copyToPasteboard(code.userCode)
    }

    /// 先把验证码放进剪贴板，再打开输入验证码的页面（用户直接粘贴）。
    func openGitHubVerificationPage() {
        guard case let .waitingForUser(code) = deviceFlow else { return }
        copyToPasteboard(code.userCode)
        _ = openURL(code.verificationURI)
    }

    func cancelGitHubDeviceFlow() {
        deviceTask?.cancel()
        deviceTask = nil
        deviceFlow = .idle
    }

    // MARK: - Gitea 浏览器授权

    /// 用浏览器登录 Gitea。地址不合法时直接进入失败态。已在进行的会先取消。
    func startGiteaBrowserSignIn(address: String) {
        browserTask?.cancel()
        guard let endpoint = SignInKind.gitea.endpoint(address: address) else {
            browserFlow = .failed(SignInInputError.invalidAddress.message)
            return
        }
        browserFlow = .starting
        let clientConfiguration = clientConfiguration
        let signIn = GiteaBrowserSignIn(
            flow: GiteaOAuthFlow(clientConfiguration: clientConfiguration),
            startReceiver: startRedirectReceiver,
            openBrowser: { [weak self] url in await self?.openInBrowser(url) ?? false }
        )
        let web = endpoint.webURL.absoluteString
        let markWaiting: @Sendable (GiteaAuthorization) async -> Void = { [weak self] _ in
            await self?.markWaitingForBrowser(web)
        }
        browserTask = Task { [weak self] in
            do {
                let tokens = try await signIn.run(endpoint: endpoint, onAuthorizationOpened: markWaiting)
                guard let self, !Task.isCancelled else { return }
                self.browserFlow = .finishing
                var account = try await GiteaClient(endpoint: endpoint, token: tokens.accessToken, configuration: clientConfiguration)
                    .authenticatedAccount()
                account.tokenKind = .oauth
                account.tokenExpiresAt = tokens.expiresAt
                guard !Task.isCancelled else { return }
                try self.store.upsert(account, refreshToken: tokens.refreshToken)
                Self.logger.notice("gitea browser sign-in \(account.identifier, privacy: .public)")
                self.browserFlow = .succeeded(account.login)
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled else { return }
                Self.logger.error("gitea browser sign-in failed: \(String(describing: error), privacy: .public)")
                self.browserFlow = .failed(Self.giteaBrowserMessage(for: error))
            }
        }
    }

    func cancelGiteaBrowserSignIn() {
        browserTask?.cancel()
        browserTask = nil
        browserFlow = .idle
    }

    private func openInBrowser(_ url: URL) -> Bool { openURL(url) }

    private func markWaitingForBrowser(_ web: String) {
        guard browserFlow == .starting else { return }
        browserFlow = .waitingForBrowser(web)
    }

    /// Gitea 浏览器登录的失败文案：超时 / 授权页报错时多半是实例禁用了内置客户端，引导改用访问令牌。
    static func giteaBrowserMessage(for error: any Error) -> String {
        switch error {
        case is GiteaBrowserSignIn.BrowserUnavailable:
            return String(localized: "无法打开默认浏览器，请改用访问令牌登录。")
        case HostingError.oauth(.timedOut):
            return String(localized: "等待浏览器授权超时。如果授权页提示「Client ID not registered」，说明该 Gitea 实例停用了内置的 git-credential-oauth 客户端，请改用访问令牌登录。")
        case HostingError.oauth(.denied(let code, let description)) where code != "access_denied":
            let detail = description.map { "（\($0)）" } ?? ""
            return String(localized: "Gitea 拒绝了授权请求：\(code)\(detail)。可能该实例停用了内置的 git-credential-oauth 客户端，请改用访问令牌登录。")
        default:
            return HostingErrorPresentation.message(for: error)
        }
    }

    // MARK: - 令牌登录

    /// 用「地址 + 令牌」登录：校验令牌（`/user`、`/user/emails`）后存账号。返回登录到的账号。
    func signIn(kind: SignInKind, address: String, token: String) async throws -> HostingAccount {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let endpoint = kind.endpoint(address: address) else { throw SignInInputError.invalidAddress }
        guard !token.isEmpty else { throw SignInInputError.emptyToken }
        let client = HostingClients.client(endpoint: endpoint, token: token, configuration: clientConfiguration)
        let account = try await client.authenticatedAccount()
        try store.upsert(account)
        return account
    }

    /// 重新拉账号资料（头像、显示名、邮箱）。
    func refreshProfile(_ account: HostingAccount) async throws {
        let client = HostingClients.client(for: account, configuration: clientConfiguration)
        store.updateProfile(try await client.authenticatedAccount())
    }
}

/// 登录表单自身的输入错误。
enum SignInInputError: Error, Equatable {
    case invalidAddress
    case emptyToken

    var message: String {
        switch self {
        case .invalidAddress: String(localized: "地址不正确，请填写 http(s):// 开头的网址或主机名（可带端口）。")
        case .emptyToken: String(localized: "请填写个人访问令牌。")
        }
    }
}

/// Gitea 授权完成后，浏览器里本机回调页显示的内容：居中一块，App 图标 + 状态徽标、标题、说明与下一步；
/// 跟随系统深浅色，不加载任何外部资源（图标内嵌成 data URI）。
enum GiteaCallbackPages {
    static func pages() -> LoopbackRedirectServer.Pages {
        let icon = appIconDataURI()
        return LoopbackRedirectServer.Pages(
            success: page(
                kind: .success,
                title: String(localized: "授权完成"),
                message: String(localized: "uGit 已收到 Gitea 的授权，账号会自动添加。"),
                hint: String(localized: "现在可以关闭此标签页，返回 uGit。"),
                icon: icon
            ),
            failure: page(
                kind: .failure,
                title: String(localized: "授权未完成"),
                message: String(localized: "这次授权被取消或已失效。"),
                hint: String(localized: "返回 uGit 查看原因，必要时重新登录。"),
                icon: icon
            )
        )
    }

    enum Kind { case success, failure }

    /// App 图标（128pt @2x）转成 PNG data URI；取不到时为 nil，页面只显示状态徽标。
    private static func appIconDataURI() -> String? {
        let image = NSApplication.shared.applicationIconImage ?? NSImage(named: NSImage.applicationIconName)
        guard let image else { return nil }
        let side = 256
        guard let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: side, pixelsHigh: side, bitsPerSample: 8,
                                         samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                                         bytesPerRow: 0, bitsPerPixel: 0),
              let context = NSGraphicsContext(bitmapImageRep: rep) else { return nil }
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        image.draw(in: NSRect(x: 0, y: 0, width: side, height: side))
        NSGraphicsContext.restoreGraphicsState()
        guard let png = rep.representation(using: .png, properties: [:]) else { return nil }
        return "data:image/png;base64," + png.base64EncodedString()
    }

    static func page(kind: Kind, title: String, message: String, hint: String, icon: String?) -> String {
        func escape(_ text: String) -> String {
            text.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;")
                .replacingOccurrences(of: ">", with: "&gt;")
                .replacingOccurrences(of: "\"", with: "&quot;")
        }
        let badge = kind == .success
            ? ##"<path d="M7 12.5l3.2 3.2L17 9" fill="none" stroke="#fff" stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"/>"##
            : ##"<path d="M8.5 8.5l7 7M15.5 8.5l-7 7" fill="none" stroke="#fff" stroke-width="2.4" stroke-linecap="round"/>"##
        let iconHTML = icon.map { #"<img class="app" alt="" src="\#($0)">"# } ?? #"<div class="app placeholder"></div>"#
        return """
        <!doctype html>
        <html lang="zh-Hans"><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
        <meta name="color-scheme" content="light dark"><title>uGit · \(escape(title))</title>
        <style>
        :root{--bg:#f5f6f8;--glow:rgba(22,104,220,.10);--card:#fff;--border:rgba(0,0,0,.08);--text:#1f2328;--text2:#59636e;
          --text3:#818b98;--state:\(kind == .success ? "#1f9d55" : "#d1453b");--ring:var(--card)}
        @media (prefers-color-scheme: dark){:root{--bg:#121214;--glow:rgba(76,155,245,.12);--card:#1c1c1f;
          --border:rgba(255,255,255,.08);--text:#e6e6e8;--text2:#a4a4ab;--text3:#7c7c84;--state:\(kind == .success ? "#3fb950" : "#f07070")}}
        *{box-sizing:border-box}
        html,body{height:100%}
        body{margin:0;display:flex;align-items:center;justify-content:center;padding:24px;
          font:15px/1.55 -apple-system,BlinkMacSystemFont,"SF Pro Text","PingFang SC",sans-serif;color:var(--text);
          background:radial-gradient(1200px 600px at 50% -10%,var(--glow),transparent 70%),var(--bg);-webkit-font-smoothing:antialiased}
        main{width:100%;max-width:420px;text-align:center;padding:40px 36px 32px;background:var(--card);
          border:1px solid var(--border);border-radius:18px;box-shadow:0 1px 2px rgba(0,0,0,.04),0 12px 32px rgba(0,0,0,.08)}
        .mark{position:relative;width:88px;height:88px;margin:0 auto 22px}
        .app{width:88px;height:88px;border-radius:20px;display:block}
        .placeholder{background:var(--border)}
        .badge{position:absolute;right:-8px;bottom:-8px;width:34px;height:34px;border-radius:50%;
          background:var(--state);box-shadow:0 0 0 4px var(--ring);display:flex;align-items:center;justify-content:center}
        h1{font-size:20px;font-weight:600;letter-spacing:-.01em;margin:0 0 8px}
        p{margin:0;color:var(--text2)}
        .hint{margin-top:18px;padding-top:16px;border-top:1px solid var(--border);font-size:13px;color:var(--text3)}
        footer{margin-top:18px;font-size:12px;color:var(--text3)}
        </style></head>
        <body><main>
        <div class="mark">\(iconHTML)<div class="badge"><svg width="22" height="22" viewBox="0 0 24 24" aria-hidden="true">\(badge)</svg></div></div>
        <h1>\(escape(title))</h1>
        <p>\(escape(message))</p>
        <p class="hint">\(escape(hint))</p>
        </main></body></html>
        """
    }
}
