import Foundation

/// 一个 remote 及其抓取 URL。
public struct GitRemote: Sendable, Equatable, Identifiable {
    public var name: String
    public var url: String

    public init(name: String, url: String) {
        self.name = name
        self.url = url
    }

    public var id: String { name }

    /// 能识别出托管主机 / owner 时的解析结果。
    public var parsedURL: GitRemoteURL? { GitRemoteURL(parsing: url) }
}

/// `git config -z --get-regexp` 读 `remote.<name>.url` 的参数与解析器。
///
/// 用 `config` 而不是 `git remote -v`：后者的输出格式是给人看的（名字和 URL 之间是 TAB、
/// 每个 remote 两行），且 URL 里的空格无法与分隔区分。`-z` 下每条是 `key\nvalue\0`。
/// 同一个 remote 配了多个 url 时只取第一个（git fetch 也只用第一个）。
public enum GitRemoteParser {
    public static let arguments = ["config", "-z", "--get-regexp", #"^remote\..*\.url$"#]

    public static func parse(_ data: Data) -> [GitRemote] {
        var remotes: [GitRemote] = []
        var seen: Set<String> = []
        for record in data.split(separator: 0, omittingEmptySubsequences: true) {
            let text = String(decoding: record, as: UTF8.self)
            let parts = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            let key = parts[0]
            guard key.hasPrefix("remote."), key.hasSuffix(".url") else { continue }
            let name = String(key.dropFirst("remote.".count).dropLast(".url".count))
            guard !name.isEmpty, seen.insert(name).inserted else { continue }
            remotes.append(GitRemote(name: name, url: String(parts[1])))
        }
        return remotes
    }
}

/// `GitClient.layout(of:)` 的结果。
public struct GitRepositoryLayout: Sendable, Equatable {
    /// 工作区根目录。
    public var root: URL
    /// 本工作区的 git 目录（linked worktree 为 `.git/worktrees/<名字>`）。
    public var gitDirectory: URL
    /// 公共 git 目录（对象库、refs 所在处）。
    public var commonDirectory: URL

    public init(root: URL, gitDirectory: URL, commonDirectory: URL) {
        self.root = root
        self.gitDirectory = gitDirectory
        self.commonDirectory = commonDirectory
    }

    /// 是否为 linked worktree（而非主工作区）。
    public var isLinkedWorktree: Bool {
        gitDirectory.standardizedFileURL.path != commonDirectory.standardizedFileURL.path
    }
}
