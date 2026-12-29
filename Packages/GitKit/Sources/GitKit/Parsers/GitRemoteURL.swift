import Foundation

/// 解析 remote URL，取出托管主机、端口、owner 与仓库名。仓库分组、以后的托管账号匹配都靠它。
///
/// 支持的写法：
/// - scp 风格：`git@host:owner/repo.git`、`host:owner/repo`（`user@` 可省略）；
/// - `ssh://[user@]host[:port]/owner/repo(.git)`、`git+ssh://`、`git://`；
/// - `http(s)://[user[:password]@]host[:port]/owner/repo(.git)`（末尾 `/` 可有可无）。
///
/// **端口原样保留**：Electron 版的 `getHTMLURL` 会丢掉端口，Gitea 跑在非标准端口时账号匹配失败
/// （计划 §4.3-2）。scp 风格没有端口位，`host:22/owner/repo` 这种写法里的 `22` 按 git 的规则
/// 是路径的一部分，不当端口。
///
/// 多级路径（GitLab 子组 `group/sub/repo`）：`owner` 取除最后一段外的全部（`group/sub`）。
/// 本地路径、`file://`、只有一段路径的 URL 返回 `nil`。
public struct GitRemoteURL: Sendable, Equatable, Hashable {
    /// 主机名，统一小写。
    public var host: String
    /// 显式写出的端口；没写为 `nil`。
    public var port: Int?
    /// owner（个人 / 组织 / 子组路径）。
    public var owner: String
    /// 仓库名，已去掉 `.git`。
    public var name: String

    public init(host: String, port: Int? = nil, owner: String, name: String) {
        self.host = host
        self.port = port
        self.owner = owner
        self.name = name
    }

    /// `host` 或 `host:port`，用于分组标签与账号匹配。
    public var hostWithPort: String {
        port.map { "\(host):\($0)" } ?? host
    }

    /// 是否为 github.com（含 `www.`、`ssh.github.com` 这类别名）。
    public var isGitHubDotCom: Bool {
        host == "github.com" || host == "www.github.com" || host == "ssh.github.com"
    }

    public init?(parsing raw: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if let schemeEnd = text.range(of: "://") {
            let scheme = text[..<schemeEnd.lowerBound].lowercased()
            guard ["ssh", "git+ssh", "ssh+git", "git", "http", "https"].contains(scheme) else { return nil }
            let rest = text[schemeEnd.upperBound...]
            let authorityEnd = rest.firstIndex(of: "/") ?? rest.endIndex
            var authority = rest[..<authorityEnd]
            if let at = authority.lastIndex(of: "@") {
                authority = authority[authority.index(after: at)...]
            }
            guard let (host, port) = Self.splitHostPort(authority) else { return nil }
            self.init(host: host, port: port, path: rest[authorityEnd...])
            return
        }

        // scp 风格：`[user@]host:path`。冒号前不能有 `/`（否则是本地路径 `./a:b`），
        // 也排除 Windows 盘符（`C:\…`）。
        guard let colon = text.firstIndex(of: ":") else { return nil }
        var hostPart = text[..<colon]
        guard !hostPart.contains("/"), hostPart.count > 1 else { return nil }
        if let at = hostPart.lastIndex(of: "@") {
            hostPart = hostPart[hostPart.index(after: at)...]
        }
        guard !hostPart.isEmpty else { return nil }
        self.init(host: hostPart.lowercased(), port: nil, path: text[text.index(after: colon)...])
    }

    private init?(host: String, port: Int?, path: Substring) {
        var segments = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard segments.count >= 2, !host.isEmpty else { return nil }
        var name = segments.removeLast()
        if name.lowercased().hasSuffix(".git") {
            name = String(name.dropLast(4))
        }
        guard !name.isEmpty else { return nil }
        // `~user/repo`（ssh 的家目录简写）没有 owner 的含义，但仍按路径给出，分组只是更细。
        self.init(host: host, port: port, owner: segments.joined(separator: "/"), name: name)
    }

    /// `host`、`host:port`、`[v6]:port`。端口非数字时整体不认。
    private static func splitHostPort(_ authority: Substring) -> (String, Int?)? {
        if authority.hasPrefix("["), let close = authority.firstIndex(of: "]") {
            let host = String(authority[authority.index(after: authority.startIndex)..<close]).lowercased()
            let after = authority[authority.index(after: close)...]
            if after.isEmpty { return (host, nil) }
            guard after.hasPrefix(":"), let port = Int(after.dropFirst()) else { return nil }
            return (host, port)
        }
        let parts = authority.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
        let host = String(parts[0]).lowercased()
        guard !host.isEmpty else { return nil }
        if parts.count == 1 { return (host, nil) }
        if parts[1].isEmpty { return (host, nil) }
        guard let port = Int(parts[1]), port > 0, port < 65536 else { return nil }
        return (host, port)
    }
}
