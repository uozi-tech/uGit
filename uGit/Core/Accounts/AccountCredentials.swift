import Foundation
import GitKit
import HostingKit

/// git 询问凭据时的目标：协议 + 主机 + 端口（+ URL 里写明的用户名）。
///
/// 端口按协议默认端口归一：`https` 的 443、`http` 的 80 记为 nil，其余原样保留——
/// 非标准端口的 Gitea（`https://git.example.com:3000`）就靠它与账号对上（计划 §4.3 第 2 条）。
struct CredentialTarget: Hashable, Sendable {
    /// `https` / `http`（小写）。
    var scheme: String
    /// 小写主机名。
    var host: String
    /// 非默认端口；默认端口为 nil。
    var port: Int?
    /// URL 里的用户名（`https://alice@host/…`），没有为 nil。
    var username: String?

    init(scheme: String, host: String, port: Int? = nil, username: String? = nil) {
        let scheme = scheme.lowercased()
        self.scheme = scheme
        self.host = host.lowercased()
        self.port = port == HostingEndpoint.defaultPortValue(for: scheme) ? nil : port
        self.username = username.flatMap { $0.isEmpty ? nil : $0 }
    }

    /// 从 `https://[user@]host[:port][/path]` 解析；只认 http / https（ssh 走密钥，不经这里）。
    init?(url text: String) {
        guard let components = URLComponents(string: text.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = components.host, !host.isEmpty else { return nil }
        self.init(scheme: scheme, host: host, port: components.port, username: components.user?.removingPercentEncoding)
    }

    /// 从 git 交给 askpass 的提示里取目标：`Username for 'https://host:3000': `、
    /// `Password for 'https://alice@host:3000': `。识别不了（例如 ssh 密钥口令提示）时返回 nil。
    init?(askpassPrompt prompt: String) {
        guard let open = prompt.firstIndex(of: "'"),
              let close = prompt[prompt.index(after: open)...].firstIndex(of: "'") else { return nil }
        self.init(url: String(prompt[prompt.index(after: open)..<close]))
    }

    /// 从 askpass 解析出的主机（GitKit 的 `GitCredentialHost`）构造。
    init(_ host: GitCredentialHost) {
        self.init(scheme: host.scheme, host: host.host, port: host.port, username: host.username)
    }

    /// `scheme://host[:port]`。
    var origin: String {
        "\(scheme)://\(host)\(port.map { ":\($0)" } ?? "")"
    }
}

/// 交给 git 的一组凭据：用户名 + 密码（即账号 token）。经 askpass（`AccountCredentialProvider`）交给 git，
/// token 只在 askpass 的 socket 回答里出现，不进命令行参数、环境变量或任何配置文件。
struct AccountCredential: Equatable, Sendable {
    var username: String
    var password: String
    /// 来源账号（`HostingAccount.identifier`），日志与界面提示用；不含 token。
    var accountIdentifier: String
}

/// **基于账号的凭据查找**（修计划 §4.3 第 1、2 条）：git 按 remote 主机（含端口）要凭据时，
/// 找到对应的托管账号，给出「用户名 + token」。
///
/// 这是纯逻辑，不做 askpass、不碰钥匙串（`accounts` 里的 token 由 `AccountStore` 补好）。
/// git 经 askpass 要凭据时由 `AccountCredentialProvider` 调用（接在 `CredentialBroker` 的 provider 链最前）。
///
/// 匹配规则：
/// 1. 协议必须相同（账号登记成 https 的，不把 token 交给 http remote）；
/// 2. 主机相同（`www.github.com` 视为 `github.com`），端口按默认端口归一后相同；
/// 3. 同一端点有多个账号时，优先 login 与 URL 里用户名相同（不区分大小写）的，否则取第一个；
/// 4. 没有 token 的账号（钥匙串里丢了，需要重新登录）不参与。
enum AccountCredentialResolver {
    static func credential(for target: CredentialTarget, in accounts: [HostingAccount]) -> AccountCredential? {
        guard let account = account(for: target, in: accounts) else { return nil }
        return AccountCredential(username: account.login, password: account.token, accountIdentifier: account.identifier)
    }

    static func account(for target: CredentialTarget, in accounts: [HostingAccount]) -> HostingAccount? {
        let host = canonicalHost(target.host)
        let candidates = accounts.filter { account in
            let web = account.endpoint.webURL
            return !account.token.isEmpty
                && web.scheme?.lowercased() == target.scheme
                && canonicalHost(account.endpoint.webHost) == host
                && account.endpoint.webPort == target.port
        }
        if let username = target.username?.lowercased(),
           let exact = candidates.first(where: { $0.login.lowercased() == username }) {
            return exact
        }
        return candidates.first
    }

    /// 便捷方法：直接给 remote URL（`https://host:3000/owner/repo.git`）。
    static func credential(forRemoteURL url: String, in accounts: [HostingAccount]) -> (CredentialTarget, AccountCredential)? {
        guard let target = CredentialTarget(url: url),
              let credential = credential(for: target, in: accounts) else { return nil }
        return (target, credential)
    }

    private static func canonicalHost(_ host: String) -> String {
        host == "www.github.com" ? "github.com" : host
    }
}

extension HostingEndpoint {
    /// `defaultPort(for:)` 在 HostingKit 里是 internal，这里复刻一份。
    static func defaultPortValue(for scheme: String) -> Int? {
        switch scheme.lowercased() {
        case "https": 443
        case "http": 80
        default: nil
        }
    }
}
