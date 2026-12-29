import Foundation

/// 需要凭据的远端：协议 + 主机 + 端口（+ URL 里带的用户名）。凭据按它匹配。
///
/// **端口参与匹配**：同一台机器上不同端口的 Gitea / GitLab 是不同的账号体系（计划 §4.3-2）。
/// `port` 为 `nil` 表示 URL 里没写端口（即协议默认端口），`effectivePort` 给出实际端口，
/// 匹配时用 `matches(_:)`，它把「没写」和「写了默认端口」视为相同。
public struct GitCredentialHost: Sendable, Hashable, CustomStringConvertible {
    /// 小写协议：`https`、`http`、`ssh`。
    public var scheme: String
    /// 小写主机名（IPv6 不带方括号）。
    public var host: String
    public var port: Int?
    /// URL 里带的用户名（`https://alice@host/`）。
    public var username: String?

    public init(scheme: String, host: String, port: Int? = nil, username: String? = nil) {
        self.scheme = scheme.lowercased()
        self.host = host.lowercased()
        self.port = port
        self.username = username
    }

    /// 解析 `https://user@host:3000/path` 这类 URL（git 的凭据提示里给的就是这种形式）。
    public init?(url text: String) {
        guard let components = URLComponents(string: text),
              let scheme = components.scheme, let host = components.host, !host.isEmpty
        else { return nil }
        let user = components.user.flatMap { $0.removingPercentEncoding ?? $0 }
        self.init(scheme: scheme, host: host, port: components.port, username: user?.isEmpty == true ? nil : user)
    }

    public var effectivePort: Int? {
        if let port { return port }
        switch scheme {
        case "https": return 443
        case "http": return 80
        case "ssh": return 22
        default: return nil
        }
    }

    /// `host` 或 `host:port`（只在写了非默认端口时带端口），与 `GitRemoteURL.hostWithPort` 同形。
    public var hostWithPort: String {
        guard let port, port != defaultPort else { return host }
        return "\(host):\(port)"
    }

    private var defaultPort: Int? {
        GitCredentialHost(scheme: scheme, host: host).effectivePort
    }

    /// 同一协议、主机、实际端口（不比较用户名）。
    public func matches(_ other: GitCredentialHost) -> Bool {
        scheme == other.scheme && host == other.host && effectivePort == other.effectivePort
    }

    /// 去掉用户名的键，存取凭据用。
    public var withoutUsername: GitCredentialHost {
        GitCredentialHost(scheme: scheme, host: host, port: port == defaultPort ? nil : port)
    }

    public var description: String {
        "\(scheme)://\(username.map { "\($0)@" } ?? "")\(hostWithPort)"
    }
}

/// `GIT_ASKPASS` / `SSH_ASKPASS` 收到的提示（argv[1]）解析结果。
///
/// 依赖 `LC_ALL=C`：git 与 ssh 的提示是英文原文。认不出的提示归为 `.other`，界面原样展示让用户输入。
public enum GitAskpassPrompt: Sendable, Equatable {
    /// `Username for 'https://host': `
    case username(GitCredentialHost)
    /// `Password for 'https://user@host': `（HTTPS 的密码 / token）
    case password(GitCredentialHost)
    /// `Enter passphrase for key '/Users/x/.ssh/id_ed25519': `
    case sshKeyPassphrase(keyPath: String)
    /// `git@host's password: `（ssh 密码登录）
    case sshPassword(user: String, host: String)
    /// `Are you sure you want to continue connecting (yes/no/[fingerprint])? `（首次连接的主机指纹确认）
    case sshHostConfirmation(String)
    case other(String)

    public init(parsing raw: String) {
        let prompt = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = Self.quoted(prompt, after: "Username for "), let host = GitCredentialHost(url: url) {
            self = .username(host)
        } else if let url = Self.quoted(prompt, after: "Password for "), let host = GitCredentialHost(url: url) {
            self = .password(host)
        } else if let path = Self.quoted(prompt, after: "Enter passphrase for key ") {
            self = .sshKeyPassphrase(keyPath: path)
        } else if prompt.contains("(yes/no") {
            self = .sshHostConfirmation(prompt)
        } else if prompt.hasSuffix("'s password:"),
                  case let account = prompt.dropLast("'s password:".count), !account.contains(" "),
                  let at = account.firstIndex(of: "@") {
            self = .sshPassword(user: String(account[..<at]), host: String(account[account.index(after: at)...]))
        } else {
            self = .other(prompt)
        }
    }

    /// `Prefix 'value': ` → `value`。
    private static func quoted(_ prompt: String, after prefix: String) -> String? {
        guard prompt.hasPrefix(prefix + "'") else { return nil }
        let rest = prompt.dropFirst(prefix.count + 1)
        guard let close = rest.lastIndex(of: "'") else { return nil }
        return String(rest[..<close])
    }

    /// HTTPS 凭据提示对应的远端。
    public var credentialHost: GitCredentialHost? {
        switch self {
        case .username(let host), .password(let host): host
        default: nil
        }
    }

    /// 输入内容是否敏感（界面用密码框）。
    public var isSecret: Bool {
        switch self {
        case .password, .sshKeyPassphrase, .sshPassword: true
        case .username, .sshHostConfirmation, .other: false
        }
    }
}
