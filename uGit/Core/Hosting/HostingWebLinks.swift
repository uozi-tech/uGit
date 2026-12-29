import Foundation
import GitKit
import HostingKit

/// 仓库在托管平台上的网页地址：仓库首页、分支、提交（纯逻辑，可单测）。
///
/// - GitHub / GitHub Enterprise：分支 `<仓库>/tree/<分支>`，提交 `<仓库>/commit/<sha>`；
/// - Gitea（含 Forgejo）：分支 `<仓库>/src/branch/<分支>`，提交 `<仓库>/commit/<sha>`。
///
/// 分支名逐段百分号编码，`/` 原样保留（`feature/x` → `tree/feature/x`）。
struct HostingWebLinks: Equatable {
    var platform: HostingPlatform
    /// 仓库首页，例如 `https://github.com/octo/app`。
    var repositoryURL: URL
    /// 对应的 remote（`origin` 等）：只有这个 remote 上的分支能在网页上找到。
    var remoteName: String

    /// 菜单里的平台名：「在 GitHub 查看」「在 Gitea 查看」。
    var platformName: String { platform.shortName }

    func branchURL(_ branch: String) -> URL {
        let prefix = platform == .gitea ? "src/branch" : "tree"
        return appending("\(prefix)/\(Self.encodePath(branch))")
    }

    func commitURL(_ sha: String) -> URL {
        appending("commit/\(Self.encodePath(sha))")
    }

    /// 分支在网页上的名字：远端分支要属于本 remote；本地分支取它在本 remote 上的上游。都对不上时为 nil。
    func remoteBranchName(for branch: GitBranch) -> String? {
        switch branch.kind {
        case .remote(let remote):
            return remote == remoteName ? branch.name : nil
        case .local:
            guard let upstream = branch.upstream, upstream.hasPrefix(remoteName + "/") else { return nil }
            let name = String(upstream.dropFirst(remoteName.count + 1))
            return name.isEmpty ? nil : name
        }
    }

    private func appending(_ encodedPath: String) -> URL {
        var components = URLComponents(url: repositoryURL, resolvingAgainstBaseURL: false)
        let base = (components?.percentEncodedPath ?? "").trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        components?.percentEncodedPath = "/\(base)/\(encodedPath)"
        components?.query = nil
        components?.fragment = nil
        return components?.url ?? repositoryURL
    }

    /// 逐段编码，保留 `/`。
    static func encodePath(_ path: String) -> String {
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn: "/?#;"))
        return path.split(separator: "/", omittingEmptySubsequences: false)
            .map { $0.addingPercentEncoding(withAllowedCharacters: allowed) ?? String($0) }
            .joined(separator: "/")
    }

    // MARK: - 从 remote 推

    /// 按 remote 列表（`origin` 优先）与账号推网页地址：匹配到账号时用账号的平台与网页根地址；没有账号时只认
    /// github.com（其余主机分不清是 Gitea 还是别的，分支 / 提交路径不同，干脆不给）。
    static func resolve(remotes: [GitRemote], accounts: [HostingAccount]) -> HostingWebLinks? {
        for remote in HostedRepositoryResolver.orderedRemotes(remotes) {
            if let links = resolve(remoteURL: remote.url, remoteName: remote.name, accounts: accounts) {
                return links
            }
        }
        return nil
    }

    static func resolve(remoteURL: String, remoteName: String, accounts: [HostingAccount]) -> HostingWebLinks? {
        guard let parsed = HostingRemote(remoteURL: remoteURL), let host = parsed.host else { return nil }
        let endpoint: HostingEndpoint
        switch AccountMatcher.match(parsed, in: accounts) {
        case .matched(let account):
            endpoint = account.endpoint
        case .probe(let candidates):
            guard let first = candidates.first else { return nil }
            endpoint = first.endpoint
        case .none:
            guard ["github.com", "www.github.com", "ssh.github.com"].contains(host) else { return nil }
            endpoint = .gitHubDotCom
        }
        return HostingWebLinks(
            platform: endpoint.platform,
            repositoryURL: PullRequestWebLinks.repositoryURL(endpoint: endpoint, owner: parsed.owner, name: parsed.name),
            remoteName: remoteName
        )
    }
}

extension HostingPlatform {
    /// 文案里的平台名：「在 GitHub 查看」「已发布到 Gitea」（GitHub Enterprise 也叫 GitHub）。
    var shortName: String {
        switch self {
        case .github, .githubEnterprise: "GitHub"
        case .gitea: "Gitea"
        }
    }
}
