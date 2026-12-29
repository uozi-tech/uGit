import Foundation
import GitKit

/// 一份 HTTPS 凭据：用户名 + 密码（或 token）。
nonisolated struct GitCredential: Sendable, Equatable {
    var username: String
    /// 密码或访问令牌（Gitea PAT、GitHub token 等）。
    var password: String
    /// 给出它的 provider（`CredentialProvider.identifier`），失败时据此回调 `credentialRejected`。
    var providerID: String

    init(username: String, password: String, providerID: String) {
        self.username = username
        self.password = password
        self.providerID = providerID
    }
}

/// 一次凭据查询。
nonisolated struct CredentialRequest: Sendable, Equatable {
    /// 要认证的远端：协议 + 主机 + **端口**（+ URL 里带的用户名）。
    ///
    /// 匹配账号时用 `host.matches(_:)`（端口参与比较，「没写端口」与「写了默认端口」等价），
    /// 或比较 `host.withoutUsername`。端口不同就是不同的服务（如同一台机器上 3000 端口的 Gitea）。
    var host: GitCredentialHost
    /// 已知的用户名：remote URL 里写了（`https://alice@host/…`），或 git 问密码时带上的。
    /// 有值时 provider 应只返回这个用户名的凭据。
    var username: String?
    /// 发起这次 git 操作的仓库（clone 时为 `nil`）。provider 可以据此看 remote 配置，但不要依赖它。
    var repository: URL?
}

/// 按远端主机提供 git HTTPS 凭据。由 `CredentialBroker` 在 git 通过 askpass 要凭据时依次询问。
///
/// **调用时机**：git 先问自己的 credential helper（如 osxkeychain），helper 没有时才通过
/// `GIT_ASKPASS`（`ugit-askpass` → `CredentialBroker`）问我们。例外：remote 主机被某个 provider
/// 负责（`providesCredentials(for:)`，即有对应的 uGit 账号）时，这次命令跳过 helper，直接问我们。broker 按注册顺序问每个 provider，
/// 第一个返回非 `nil` 的胜出；都没有、且这次操作允许交互时，才弹窗问用户。
/// git 会先问用户名、再问密码（两次 askpass 调用），broker 把同一次操作里拿到的凭据缓存起来，
/// provider 只会被问一次。
///
/// **约定**：
/// - `credential(for:)` **不能弹任何界面**：后台定时 fetch 也会调用它（`allowsInteraction == false`
///   的会话里只问 provider）。拿不准就返回 `nil`。
/// - 只按 `request.host` 匹配（`host.matches(_:)`，端口参与比较）；`request.username` 非空时只返回该用户的凭据。
/// - 所有方法都在主线程调用；耗时操作（读钥匙串、刷新 token）在里面 `await` 即可。
///
/// 实现：`AccountCredentialProvider`（托管账号的 Gitea PAT / GitHub token，注册在最前）、
/// `StoredCredentialProvider`（用户在登录弹窗里勾选「保存」的凭据，钥匙串），最后是弹窗交互
/// （broker 内部的兜底，不是 provider）。
@MainActor
protocol CredentialProvider: AnyObject {
    /// 唯一标识，如 `"keychain"`、`"account.gitea"`。
    var identifier: String { get }

    /// 给出 `request.host` 的凭据；不认识这个主机返回 `nil`。不能弹界面。
    func credential(for request: CredentialRequest) async -> GitCredential?

    /// 这份凭据认证成功（git 命令成功结束）。默认什么也不做。
    func credentialAccepted(_ credential: GitCredential, for request: CredentialRequest)

    /// 这份凭据认证失败（git 报认证错误）。可以借机清掉失效的 token。默认什么也不做。
    func credentialRejected(_ credential: GitCredential, for request: CredentialRequest)

    /// 这个主机的凭据由本 provider 负责（例如有对应的 uGit 托管账号）。
    ///
    /// 一次网络命令涉及的 http(s) remote 主机都被某个 provider 负责时，broker 让这次命令跳过用户配置的
    /// credential helper（`GitNetworkOptions.skipsCredentialHelpers`），凭据只走 askpass → provider，
    /// 免得 helper 里过期的密码先失败一次。要与 `credential(for:)` 的判断一致；同步、不能弹界面。默认 `false`。
    func providesCredentials(for host: GitCredentialHost) -> Bool
}

extension CredentialProvider {
    func credentialAccepted(_ credential: GitCredential, for request: CredentialRequest) {}
    func credentialRejected(_ credential: GitCredential, for request: CredentialRequest) {}
    func providesCredentials(for host: GitCredentialHost) -> Bool { false }
}

/// 凭据的持久化存储（钥匙串，测试里换成内存实现）。
@MainActor
protocol CredentialStore: AnyObject {
    func load(for host: GitCredentialHost) -> (username: String, password: String)?
    func save(username: String, password: String, for host: GitCredentialHost)
    func delete(for host: GitCredentialHost)
}

/// 把 `CredentialStore` 包成 provider：用户在登录弹窗里勾了「保存」的凭据从这里取回。
@MainActor
final class StoredCredentialProvider: CredentialProvider {
    let identifier = "keychain"
    let store: any CredentialStore

    init(store: any CredentialStore) {
        self.store = store
    }

    func credential(for request: CredentialRequest) async -> GitCredential? {
        guard let saved = store.load(for: request.host.withoutUsername) else { return nil }
        if let wanted = request.username, wanted != saved.username { return nil }
        return GitCredential(username: saved.username, password: saved.password, providerID: identifier)
    }

    func credentialRejected(_ credential: GitCredential, for request: CredentialRequest) {
        store.delete(for: request.host.withoutUsername)
    }
}
