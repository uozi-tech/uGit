#if canImport(CryptoKit) // 登录和头像只有 App 用，见 Package.swift
import CryptoKit
import Foundation

/// 需要显示头像的人（通常是提交作者）。
public struct AvatarIdentity: Sendable, Hashable {
    /// 作者名（git 的 author name）。Gitea 上常与 login 相同，用于第二步查询。
    public var name: String
    public var email: String
    /// 仓库所属托管端点；本地仓库或未知时为 nil，按 github.com 处理。
    public var endpoint: HostingEndpoint?

    public init(name: String, email: String, endpoint: HostingEndpoint?) {
        self.name = name
        self.email = email
        self.endpoint = endpoint
    }
}

/// 头像候选地址解析。返回**有序**候选列表，UI 依次尝试加载，前一个失败再用下一个（同 Electron 版）。
///
/// 顺序：
/// 1. 账号头像：同一端点上、该邮箱可归属（已验证邮箱或 GitHub 隐私邮箱）的账号的 `avatarURL`；
/// 2. Gitea：按作者名查 `users/{name}`，取其头像（结果带缓存，失败也短暂缓存，避免滚动列表时反复请求）；
/// 3. 邮箱头像兜底：
///    - Gitea：Gravatar（`d=404`，查不到就失败、继续下一个），再 GitHub 邮箱头像（必定返回，最差是 identicon）；
///    - github.com：`avatars.githubusercontent.com/u/e?email=`；
///    - GitHub Enterprise Server：`<api>/enterprise/avatars/u/e?email=`。API 返回的头像地址在 private mode 后面，
///      不能直接加载，所以 Enterprise 跳过第 1 步的账号头像。
public actor AvatarResolver {
    /// 按 login 查 Gitea 用户。注入以便测试；默认实现走 `GiteaClient.user(login:)`。
    public typealias UserLookup = @Sendable (_ account: HostingAccount, _ login: String) async throws -> HostingUser?

    private var accounts: [HostingAccount]
    private let lookupUser: UserLookup
    private let successLifetime: TimeInterval
    private let failureLifetime: TimeInterval
    private let now: @Sendable () -> Date

    private struct CacheEntry {
        var avatarURL: URL?
        var expiresAt: Date
    }

    private var cache: [String: CacheEntry] = [:]
    private var inFlight: [String: Task<URL?, Never>] = [:]

    public init(
        accounts: [HostingAccount],
        successLifetime: TimeInterval = 60 * 60,
        failureLifetime: TimeInterval = 5 * 60,
        now: @escaping @Sendable () -> Date = { Date() },
        lookupUser: @escaping UserLookup
    ) {
        self.accounts = accounts
        self.lookupUser = lookupUser
        self.successLifetime = successLifetime
        self.failureLifetime = failureLifetime
        self.now = now
    }

    /// 默认查询实现：用账号建 `GiteaClient` 调 `user(login:)`。
    public init(accounts: [HostingAccount], configuration: HostingClientConfiguration) {
        self.init(accounts: accounts) { account, login in
            try await HostingClients.client(for: account, configuration: configuration).user(login: login)
        }
    }

    /// 账号增删、刷新资料后调用。缓存保留（查询结果与账号列表无关）。
    public func updateAccounts(_ accounts: [HostingAccount]) {
        self.accounts = accounts
    }

    /// 清空 Gitea 用户查询缓存。
    public func clearCache() {
        cache.removeAll()
    }

    /// 有序候选头像地址，`size` 是需要的像素边长。
    public func candidates(for identity: AvatarIdentity, size: Int = 64) async -> [URL] {
        let endpoint = identity.endpoint ?? .gitHubDotCom
        var result: [URL] = []

        if endpoint.platform != .githubEnterprise,
           let account = accounts.first(where: { $0.endpoint == endpoint && $0.isAttributable(email: identity.email) }),
           let avatar = account.avatarURL {
            result.append(Self.sized(avatar, size))
        }

        if endpoint.platform == .gitea, result.isEmpty, let avatar = await giteaAvatar(for: identity, endpoint: endpoint) {
            result.append(Self.sized(avatar, size))
        }

        // GitHub 隐私邮箱 `<id>+<login>@users.noreply.github.com`（含 renovate[bot] 这类 App 账号）：按 id 直接取头像。
        // 按邮箱查（u/e?email=）对 bot 账号查不到，只会给一张默认的格子图。
        if let byID = Self.noreplyAvatarURL(email: identity.email, size: size) { result.append(byID) }

        switch endpoint.platform {
        case .gitea:
            if let gravatar = Self.gravatarURL(email: identity.email, size: size) { result.append(gravatar) }
            if let github = Self.emailAvatarURL(email: identity.email, size: size, endpoint: .gitHubDotCom) { result.append(github) }
        case .github, .githubEnterprise:
            if let email = Self.emailAvatarURL(email: identity.email, size: size, endpoint: endpoint) { result.append(email) }
        }
        return result.reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    // MARK: Gitea 查询

    /// Gitea login 不能含空白或 `@`，这类作者名不发请求。
    static func giteaLogin(from name: String) -> String? {
        let login = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !login.isEmpty, !login.contains(where: { $0.isWhitespace || $0 == "@" }) else { return nil }
        return login
    }

    private func giteaAvatar(for identity: AvatarIdentity, endpoint: HostingEndpoint) async -> URL? {
        guard let login = Self.giteaLogin(from: identity.name),
              let account = accounts.first(where: { $0.endpoint == endpoint }) else { return nil }
        let key = "\(endpoint.endpointString)|\(login.lowercased())"

        if let entry = cache[key], entry.expiresAt > now() {
            return entry.avatarURL
        }
        if let task = inFlight[key] {
            return await task.value
        }

        let lookup = lookupUser
        let task = Task<URL?, Never> {
            (try? await lookup(account, login))?.avatarURL
        }
        inFlight[key] = task
        let avatar = await task.value
        inFlight[key] = nil
        if !Task.isCancelled {
            cache[key] = CacheEntry(
                avatarURL: avatar,
                expiresAt: now().addingTimeInterval(avatar == nil ? failureLifetime : successLifetime)
            )
        }
        return avatar
    }

    // MARK: URL 拼装

    /// 给 API 返回的头像地址加 `s=<size>`（GitHub / Gravatar 识别；Gitea 忽略也无害）。
    static func sized(_ url: URL, _ size: Int) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = (components.queryItems ?? []).filter { $0.name != "s" }
        items.append(URLQueryItem(name: "s", value: String(size)))
        components.setQueryItemsEncodingPlus(items)
        return components.url ?? url
    }

    /// GitHub 按邮箱取头像。github.com：`https://avatars.githubusercontent.com/u/e?email=&s=`；
    /// Enterprise Server：`<api>/enterprise/avatars/u/e?email=&s=`。
    public static func emailAvatarURL(email: String, size: Int, endpoint: HostingEndpoint) -> URL? {
        let base: URL
        switch endpoint.platform {
        case .githubEnterprise where !endpoint.webHost.hasSuffix(".ghe.com"):
            base = endpoint.apiURL.appending(path: "enterprise/avatars/u/e")
        default:
            base = URL(string: "https://avatars.githubusercontent.com/u/e")!
        }
        var components = URLComponents(url: base, resolvingAgainstBaseURL: false)
        components?.setQueryItemsEncodingPlus([URLQueryItem(name: "email", value: email), URLQueryItem(name: "s", value: String(size))])
        return components?.url
    }

    /// github.com 隐私邮箱里的用户 id → `https://avatars.githubusercontent.com/u/<id>?s=`。不是这种邮箱时为 nil。
    public static func noreplyAvatarURL(email: String, size: Int) -> URL? {
        let lowered = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let suffix = "@users.noreply.github.com"
        guard lowered.hasSuffix(suffix) else { return nil }
        let local = lowered.dropLast(suffix.count)
        guard let plus = local.firstIndex(of: "+") else { return nil }
        let id = local[..<plus]
        guard !id.isEmpty, id.allSatisfy(\.isASCII), id.allSatisfy(\.isNumber) else { return nil }
        return URL(string: "https://avatars.githubusercontent.com/u/\(id)?s=\(size)")
    }

    /// Gravatar（SHA-256 哈希，`d=404` 让查不到时失败而不是返回默认图）。
    public static func gravatarURL(email: String, size: Int) -> URL? {
        let normalized = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !normalized.isEmpty else { return nil }
        let hash = SHA256.hash(data: Data(normalized.utf8)).map { String(format: "%02x", $0) }.joined()
        return URL(string: "https://www.gravatar.com/avatar/\(hash)?s=\(size)&d=404")
    }
}
#endif
