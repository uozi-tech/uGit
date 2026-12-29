import Foundation

/// 一个 git remote 的托管位置（HostingKit 自带的极简版，不依赖 GitKit 的 remote 解析器）。
public struct HostingRemote: Sendable, Hashable {
    public enum Transport: String, Sendable, Hashable {
        case https
        case http
        case ssh
        /// 只有 `owner/name`，没有主机（例如克隆页里输入的仓库别名）。
        case none
    }

    public var transport: Transport
    /// 小写 host；`.none` 时为 nil。
    public var host: String?
    /// URL 里显式写出的端口。对 ssh remote 来说这是 SSH 端口，与网页端口无关。
    public var port: Int?
    public var owner: String
    public var name: String

    public init(transport: Transport, host: String?, port: Int? = nil, owner: String, name: String) {
        self.transport = transport
        self.host = host?.lowercased()
        self.port = port
        self.owner = owner
        self.name = name
    }

    /// 解析常见 remote 形态：
    /// `https://host[:port]/owner/name(.git)`、`ssh://git@host[:port]/owner/name(.git)`、
    /// scp 风格 `git@host:owner/name(.git)`、以及 `owner/name`。
    /// 只取路径最后两段作为 owner / name（GitLab 子组之类的深路径不在 GitHub / Gitea 的范围内）。
    public init?(remoteURL: String) {
        let text = remoteURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if text.contains("://") {
            guard let components = URLComponents(string: text),
                  let scheme = components.scheme?.lowercased(),
                  let host = components.host, !host.isEmpty else { return nil }
            let transport: Transport
            switch scheme {
            case "https": transport = .https
            case "http": transport = .http
            case "ssh", "git+ssh", "ssh+git": transport = .ssh
            default: return nil
            }
            guard let (owner, name) = Self.ownerAndName(components.path) else { return nil }
            self.init(transport: transport, host: host, port: components.port, owner: owner, name: name)
            return
        }

        // scp 风格：[user@]host:path，冒号前不能有斜杠。
        if let colon = text.firstIndex(of: ":"), !text[..<colon].contains("/") {
            let userHost = text[..<colon]
            let host = userHost.split(separator: "@").last.map(String.init) ?? String(userHost)
            guard !host.isEmpty, let (owner, name) = Self.ownerAndName(String(text[text.index(after: colon)...])) else { return nil }
            self.init(transport: .ssh, host: host, owner: owner, name: name)
            return
        }

        guard let (owner, name) = Self.ownerAndName(text), text.split(separator: "/").count == 2 else { return nil }
        self.init(transport: .none, host: nil, owner: owner, name: name)
    }

    private static func ownerAndName(_ path: String) -> (String, String)? {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        var name = parts[parts.count - 1]
        if name.hasSuffix(".git") { name.removeLast(4) }
        let owner = parts[parts.count - 2]
        guard !owner.isEmpty, !name.isEmpty else { return nil }
        return (owner, name)
    }

    /// 实际生效的网页端口（http/https remote）；默认端口为 nil。ssh remote 没有网页端口，返回 nil。
    var webPort: Int? {
        switch transport {
        case .https: port == 443 ? nil : port
        case .http: port == 80 ? nil : port
        case .ssh, .none: nil
        }
    }

    /// GitHub 的别名主机归一：`ssh.github.com`（443 端口 SSH）、`www.github.com` 都是 github.com。
    var canonicalHost: String? {
        switch host {
        case "ssh.github.com", "www.github.com": "github.com"
        case let host?: host.hasPrefix("ssh.") && host.hasSuffix(".ghe.com") ? String(host.dropFirst(4)) : host
        case nil: nil
        }
    }
}

/// 账号匹配结果。
public enum AccountMatch: Sendable, Hashable {
    /// 唯一确定的账号。
    case matched(HostingAccount)
    /// 无法静态确定，按顺序逐个探测（例如用 `repository(owner:name:)` 看谁能访问）。
    case probe([HostingAccount])
    /// 没有可用账号（公开仓库按匿名处理）。
    case none
}

/// remote → 账号匹配。
///
/// 规则：
/// 1. http(s) remote：host 与端口都要和账号网页地址一致（端口按 scheme 默认端口归一）。
///    这修掉了 Electron 版的缺口——它比较时丢了端口，非标准端口的 Gitea 匹配不上（§4.3 第 2 条）。
/// 2. ssh remote：URL 里的端口是 SSH 端口，与网页端口无关，只比 host。同 host 只有一个账号时直接命中；
///    多个（同机不同端口的两个实例）时返回 `.probe`。
/// 3. 只有 `owner/name` 没有 host：返回 `.probe`，顺序为 github.com、Enterprise、Gitea。
/// 4. 有 host 但没有任何账号对得上：`.none`。
public enum AccountMatcher {
    public static func match(_ remote: HostingRemote, in accounts: [HostingAccount]) -> AccountMatch {
        guard let host = remote.canonicalHost else {
            let ordered = probeOrder(accounts)
            return ordered.isEmpty ? .none : .probe(ordered)
        }

        let sameHost = accounts.filter { $0.endpoint.webHost == host }
        switch remote.transport {
        case .https, .http:
            if let exact = sameHost.first(where: { $0.endpoint.webPort == remote.webPort }) {
                return .matched(exact)
            }
            return .none
        case .ssh:
            switch sameHost.count {
            case 0: return .none
            case 1: return .matched(sameHost[0])
            default: return .probe(probeOrder(sameHost))
            }
        case .none:
            return .none
        }
    }

    /// 便捷方法：直接解析 remote URL 再匹配。
    public static func match(remoteURL: String, in accounts: [HostingAccount]) -> AccountMatch {
        guard let remote = HostingRemote(remoteURL: remoteURL) else { return .none }
        return match(remote, in: accounts)
    }

    /// 静态匹配不唯一时，按顺序调用 `canAccess` 探测，返回第一个能访问的账号。
    public static func resolve(
        _ remote: HostingRemote,
        in accounts: [HostingAccount],
        canAccess: (HostingAccount) async -> Bool
    ) async -> HostingAccount? {
        switch match(remote, in: accounts) {
        case let .matched(account):
            return account
        case let .probe(candidates):
            for candidate in candidates where await canAccess(candidate) {
                return candidate
            }
            return nil
        case .none:
            return nil
        }
    }

    /// 探测顺序：有 token 的 github.com 账号优先，其次 Enterprise，再次 Gitea，同类保持原顺序。
    /// 没有 token 的账号放最后（只能访问公开仓库）。
    public static func probeOrder(_ accounts: [HostingAccount]) -> [HostingAccount] {
        func rank(_ account: HostingAccount) -> Int {
            let platformRank = switch account.platform {
            case .github: 0
            case .githubEnterprise: 1
            case .gitea: 2
            }
            return (account.token.isEmpty ? 10 : 0) + platformRank
        }
        return accounts.enumerated()
            .sorted { (rank($0.element), $0.offset) < (rank($1.element), $1.offset) }
            .map(\.element)
    }
}
