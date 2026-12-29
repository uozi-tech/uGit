import Foundation
import HostingKit
import Observation
import os
import Synchronization

/// 已登录的托管平台账号（GitHub.com / GitHub Enterprise / Gitea），全 App 共享。
///
/// - 账号资料（不含 token）以 JSON 存在 `UserDefaults`（`HostingAccount` 的 `Codable` 不写 token，
///   同 Electron 版把账号写进 localStorage 前先 `withToken('')`）；资料里带 token 种类（PAT / OAuth）与过期时间，
///   旧数据没有这两项，按 PAT 读；
/// - token 存钥匙串（`TokenStore`），服务名 `uGit - <endpoint>`（Debug `uGit Dev - <endpoint>`）、账号名 login；
///   OAuth 的 refresh token 存同一服务名下、账号名 `<login> (refresh token)` 的另一条；
/// - 读回时从钥匙串补 token；补不上的账号保留在列表里，`needsReauthentication` 为 true，界面提示重新登录；
/// - 会过期的 OAuth token（Gitea）每个账号配一个 `OAuthTokenRefresher`，登记在 `tokenSources`：
///   API 客户端与 git 凭据都经它取 token，续期后写回钥匙串与列表。
@Observable
final class AccountStore {
    static let defaultsKey = DefaultsKey.hostingAccounts
    /// refresh token 在钥匙串里的账号名后缀。
    static let refreshTokenAccountSuffix = " (refresh token)"
    private static let logger = Logger(subsystem: "com.uozi.uGit", category: "hosting")

    /// 用 refresh token 换新令牌（`HostingServices` 接 `GiteaOAuthFlow.refresh`）。
    typealias TokenRefresh = @Sendable (_ endpoint: HostingEndpoint, _ refreshToken: String) async throws -> OAuthTokenSet

    private(set) var accounts: [HostingAccount] = []

    /// 各账号的续期器，可跨线程查（API 客户端在后台取 token）。
    @ObservationIgnored let tokenSources = AccountTokenSources()
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let tokens: TokenStore
    @ObservationIgnored let isDevelopmentBuild: Bool
    @ObservationIgnored private var refresh: TokenRefresh?
    /// 账号列表变化（增删、刷新资料）后回调，供头像解析等缓存同步账号。
    @ObservationIgnored var onChange: (() -> Void)?

    init(defaults: UserDefaults, tokens: TokenStore, isDevelopmentBuild: Bool) {
        self.defaults = defaults
        self.tokens = tokens
        self.isDevelopmentBuild = isDevelopmentBuild
        load()
    }

    /// 有 token、能用于 API 与 git 认证的账号。
    var usableAccounts: [HostingAccount] { accounts.filter { !$0.token.isEmpty } }

    func needsReauthentication(_ account: HostingAccount) -> Bool { account.token.isEmpty }

    /// 打开自动续期：给每个带 refresh token 的 OAuth 账号建续期器（之后新增的账号也会建）。
    func enableTokenRefresh(_ refresh: @escaping TokenRefresh) {
        self.refresh = refresh
        for account in accounts {
            installRefresher(for: account, refreshToken: refreshToken(for: account))
        }
    }

    /// 新增或替换（同一端点、同一 login 视为同一账号）。先写钥匙串，失败时不改列表。
    /// OAuth 账号带 `refreshToken` 时一并保存并建续期器；否则清掉可能残留的旧 refresh token。
    func upsert(_ account: HostingAccount, refreshToken: String? = nil) throws {
        let service = account.keychainService(isDevelopmentBuild: isDevelopmentBuild)
        let refreshToken = account.tokenKind == .oauth ? refreshToken.flatMap { $0.isEmpty ? nil : $0 } : nil
        try tokens.setToken(account.token, service: service, account: account.login)
        if let refreshToken {
            try tokens.setToken(refreshToken, service: service, account: Self.refreshAccountName(account.login))
        } else {
            tokens.deleteToken(service: service, account: Self.refreshAccountName(account.login))
        }
        if let index = accounts.firstIndex(where: { $0.identifier == account.identifier }) {
            accounts[index] = account
        } else {
            accounts.append(account)
        }
        installRefresher(for: account, refreshToken: refreshToken)
        save()
    }

    /// 刷新资料（头像、显示名、邮箱），token 与其种类、过期时间不变。
    func updateProfile(_ account: HostingAccount) {
        guard let index = accounts.firstIndex(where: { $0.identifier == account.identifier }) else { return }
        let current = accounts[index]
        var updated = account.withToken(current.token)
        updated.tokenKind = current.tokenKind
        updated.tokenExpiresAt = current.tokenExpiresAt
        accounts[index] = updated
        save()
    }

    func remove(_ account: HostingAccount) {
        let service = account.keychainService(isDevelopmentBuild: isDevelopmentBuild)
        tokens.deleteToken(service: service, account: account.login)
        tokens.deleteToken(service: service, account: Self.refreshAccountName(account.login))
        tokenSources.set(nil, for: account.identifier)
        accounts.removeAll { $0.identifier == account.identifier }
        save()
    }

    /// 钥匙串里的 refresh token（OAuth 账号）。
    func refreshToken(for account: HostingAccount) -> String? {
        guard account.tokenKind == .oauth else { return nil }
        return tokens.token(service: account.keychainService(isDevelopmentBuild: isDevelopmentBuild),
                            account: Self.refreshAccountName(account.login))
    }

    static func refreshAccountName(_ login: String) -> String { login + refreshTokenAccountSuffix }

    // MARK: - 续期

    private func installRefresher(for account: HostingAccount, refreshToken: String?) {
        guard let refresh, account.tokenKind == .oauth, let refreshToken, !refreshToken.isEmpty, !account.token.isEmpty else {
            tokenSources.set(nil, for: account.identifier)
            return
        }
        let identifier = account.identifier
        let endpoint = account.endpoint
        let refresher = OAuthTokenRefresher(
            tokens: OAuthTokenSet(accessToken: account.token, refreshToken: refreshToken, expiresAt: account.tokenExpiresAt),
            refresh: { try await refresh(endpoint, $0) },
            didRefresh: { [weak self] fresh in
                await self?.applyRefreshed(fresh, identifier: identifier)
            }
        )
        tokenSources.set(refresher, for: identifier)
    }

    /// 续期成功：写回钥匙串与列表（续期器自己已经拿着新令牌，不重建）。
    private func applyRefreshed(_ fresh: OAuthTokenSet, identifier: String) {
        guard let index = accounts.firstIndex(where: { $0.identifier == identifier }) else { return }
        var account = accounts[index]
        account.token = fresh.accessToken
        account.tokenExpiresAt = fresh.expiresAt
        let service = account.keychainService(isDevelopmentBuild: isDevelopmentBuild)
        do {
            try tokens.setToken(fresh.accessToken, service: service, account: account.login)
            if let refreshToken = fresh.refreshToken {
                try tokens.setToken(refreshToken, service: service, account: Self.refreshAccountName(account.login))
            }
        } catch {
            Self.logger.error("saving refreshed token for \(identifier, privacy: .public) failed: \(error.localizedDescription, privacy: .public)")
        }
        accounts[index] = account
        Self.logger.info("oauth token refreshed for \(identifier, privacy: .public)")
        save()
    }

    // MARK: - 持久化

    private func load() {
        guard let data = defaults.data(forKey: Self.defaultsKey) else { return }
        do {
            let stored = try JSONDecoder().decode([HostingAccount].self, from: data)
            accounts = stored.map { $0.withToken(tokens.token(for: $0, isDevelopmentBuild: isDevelopmentBuild) ?? "") }
        } catch {
            Self.logger.error("account list decode failed: \(error.localizedDescription, privacy: .public)")
        }
    }

    private func save() {
        defer { onChange?() }
        do {
            // HostingAccount 编码时不含 token。
            defaults.set(try JSONEncoder().encode(accounts), forKey: Self.defaultsKey)
        } catch {
            Self.logger.error("account list encode failed: \(error.localizedDescription, privacy: .public)")
        }
    }
}

/// 账号 → 续期器的登记表。`HostingClientConfiguration.tokenSource` 与 git 凭据提供方都从这里查，
/// 可在任意线程读。
nonisolated final class AccountTokenSources: Sendable {
    private let refreshers = Mutex<[String: OAuthTokenRefresher]>([:])

    func source(for account: HostingAccount) -> OAuthTokenRefresher? {
        guard account.tokenKind == .oauth else { return nil }
        return refreshers.withLock { $0[account.identifier] }
    }

    func set(_ refresher: OAuthTokenRefresher?, for identifier: String) {
        refreshers.withLock { $0[identifier] = refresher }
    }
}
