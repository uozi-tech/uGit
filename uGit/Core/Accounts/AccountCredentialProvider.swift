import Foundation
import GitKit
import HostingKit
import os

/// 托管账号给 git 的 HTTPS 凭据（M3 账号接进 M2 的 askpass）：remote 主机（含端口）匹配到 uGit 账号时，
/// 回答「login + token」。注册在 `CredentialBroker` 的 provider 链最前（钥匙串之前）。
///
/// - 匹配交给 `AccountCredentialResolver`（协议、主机、端口都要相同）；URL 里写了用户名时只给 login 相同的账号
///   （按 `CredentialProvider` 的约定，不把 A 的 token 交给写明了 B 的地址）。
/// - `providesCredentials(for:)` 与 `credential(for:)` 判断一致：匹配得上的主机，网络命令跳过用户的
///   credential helper（「账号优先」，见 `CredentialBroker.skipsCredentialHelpers(forRemoteURLs:)`）。
/// - 认证失败**不删账号 token**（可能只是这个仓库没权限、或平台临时出错）：只把这个账号的**这份 token**
///   在本次运行内标记为失效并记日志，之后不再拿它回答，也不再因它跳过用户的 helper；
///   重新登录换了 token、或重启 App 后恢复。
/// - 会过期的 OAuth token（Gitea 浏览器登录）：交出前经账号的续期器确保未过期（临近过期先续期）；
///   续期失败（离线、refresh token 失效）时照旧交出现有 token，让 git 的认证失败把用户引到设置 ▸ 账号。
final class AccountCredentialProvider: CredentialProvider {
    static let providerID = "account"
    let identifier = providerID

    private static let log = Logger(subsystem: "com.uozi.uGit", category: "credentials")

    private let accounts: () -> [HostingAccount]
    /// 账号的续期器（没有时用账号里的 token）。
    private let tokenSource: (HostingAccount) -> (any HostingTokenSource)?
    /// 本次运行内认证失败过的账号 → 失败时那份 token 的摘要（只在内存里，换了 token 自动失效）。
    private var rejected: [String: Int] = [:]

    init(accounts: @escaping () -> [HostingAccount], tokenSource: @escaping (HostingAccount) -> (any HostingTokenSource)? = { _ in nil }) {
        self.accounts = accounts
        self.tokenSource = tokenSource
    }

    convenience init(store: AccountStore) {
        let sources = store.tokenSources
        self.init(accounts: { [weak store] in store?.usableAccounts ?? [] }, tokenSource: { sources.source(for: $0) })
    }

    func credential(for request: CredentialRequest) async -> GitCredential? {
        guard let account = account(for: request.host) else { return nil }
        var token = account.token
        if let source = tokenSource(account) {
            do {
                token = try await source.currentToken()
            } catch {
                Self.log.notice("token refresh for \(account.identifier, privacy: .public) failed before git auth: \(String(describing: error), privacy: .public)")
            }
        }
        Self.log.info("git credential from account \(account.identifier, privacy: .public) for \(request.host.hostWithPort, privacy: .public)")
        return GitCredential(username: account.login, password: token, providerID: identifier)
    }

    func providesCredentials(for host: GitCredentialHost) -> Bool {
        account(for: host) != nil
    }

    func credentialRejected(_ credential: GitCredential, for request: CredentialRequest) {
        // 交出后若已续期，列表里是新 token、匹配不上，不标记（被拒的旧 token 已不再使用）。
        guard let account = accounts().first(where: { $0.login == credential.username && $0.token == credential.password }) else { return }
        rejected[account.identifier] = Self.fingerprint(credential.password)
        Self.log.notice("git rejected account \(account.identifier, privacy: .public) at \(request.host.hostWithPort, privacy: .public); not used for git again until re-login or relaunch (token kept)")
    }

    func credentialAccepted(_ credential: GitCredential, for request: CredentialRequest) {}

    /// 本次运行内是否被标记为失效（测试与界面提示用）。
    func isMarkedRejected(_ account: HostingAccount) -> Bool {
        rejected[account.identifier] == Self.fingerprint(account.token)
    }

    private func account(for host: GitCredentialHost) -> HostingAccount? {
        guard host.scheme == "https" || host.scheme == "http" else { return nil }
        let candidates = accounts().filter { !isMarkedRejected($0) }
        let target = CredentialTarget(host)
        guard let account = AccountCredentialResolver.account(for: target, in: candidates) else { return nil }
        if let wanted = target.username, wanted.lowercased() != account.login.lowercased() { return nil }
        return account
    }

    private static func fingerprint(_ token: String) -> Int {
        var hasher = Hasher()
        hasher.combine(token)
        return hasher.finalize()
    }
}
