import Foundation

// MARK: - 模型

/// 一个本地或远端分支（来自 `git for-each-ref`）。
public struct GitBranch: Sendable, Equatable, Identifiable {
    public enum Kind: Sendable, Equatable, Hashable {
        case local
        case remote(String)
    }

    /// 相对上游的同步状态。
    public enum Tracking: Sendable, Equatable {
        /// 没配置上游。
        case none
        /// 配置了上游，但上游分支已经不存在（`[gone]`）。
        case gone
        case aheadBehind(ahead: Int, behind: Int)
    }

    /// 完整引用名，如 `refs/heads/main`、`refs/remotes/origin/main`。
    public var refName: String
    /// 短名：本地为 `main`、`feature/x`；远端为去掉 remote 前缀的分支名。
    public var name: String
    public var kind: Kind
    public var sha: String
    /// 当前检出的分支。
    public var isHead: Bool
    /// 上游短名（`origin/main`）。只有本地分支可能有。
    public var upstream: String?
    public var tracking: Tracking
    /// 最后一个提交的提交时间。
    public var committerDate: Date?
    public var authorName: String
    public var subject: String

    public init(
        refName: String,
        name: String,
        kind: Kind,
        sha: String,
        isHead: Bool = false,
        upstream: String? = nil,
        tracking: Tracking = .none,
        committerDate: Date? = nil,
        authorName: String = "",
        subject: String = ""
    ) {
        self.refName = refName
        self.name = name
        self.kind = kind
        self.sha = sha
        self.isHead = isHead
        self.upstream = upstream
        self.tracking = tracking
        self.committerDate = committerDate
        self.authorName = authorName
        self.subject = subject
    }

    public var id: String { refName }

    /// 展示名：本地分支即短名，远端分支带 remote 前缀（`origin/main`）。
    public var displayName: String {
        switch kind {
        case .local: name
        case .remote(let remote): "\(remote)/\(name)"
        }
    }

    public var isRemote: Bool {
        if case .remote = kind { return true }
        return false
    }
}

// MARK: - 格式与解析器

/// `git for-each-ref` 的格式与解析器（本地分支 + 远端分支）。
///
/// 记录结构与 `GitLogParser` 一致：每条以 `\x1e` 开头，字段间 `\x00` 分隔，for-each-ref 会在
/// 每条之后补一个换行，解析时去掉。分支名、提交标题都不会含 NUL / RS。
///
/// 参数说明（`arguments`）：
/// - `--format=…`：字段顺序只在 `fields` 定义。`%(upstream:track)` 依赖 `LC_ALL=C`
///   （`GitRunner` 固定设置），输出 `[ahead 1, behind 2]` / `[gone]` 这类英文原文。
/// - `%(symref)`：`refs/remotes/origin/HEAD` 是指向默认分支的符号引用，解析时丢掉。
/// - `%(committerdate:iso-strict)`：与 log 的 `%cI` 同格式，复用同一个日期解析。
/// - 只列 `refs/heads` 与 `refs/remotes`；tag 不在这里。
public enum GitBranchParser {
    private static let fields = [
        "%(refname)",
        "%(objectname)",
        "%(HEAD)",
        "%(upstream)",
        "%(upstream:track)",
        "%(symref)",
        "%(committerdate:iso-strict)",
        "%(authorname)",
        "%(contents:subject)",
    ]

    public static let formatArgument = "--format=%1e" + fields.joined(separator: "%00")

    public static let arguments: [String] = [
        "for-each-ref",
        formatArgument,
        "refs/heads",
        "refs/remotes",
    ]

    /// - Parameter remoteNames: 已知 remote 名。`refs/remotes/` 之后哪段是 remote 要靠它（remote 名可以含 `/`）。
    public static func parse(_ data: Data, remoteNames: Set<String> = []) throws -> [GitBranch] {
        var branches: [GitBranch] = []
        for chunk in data.split(separator: 0x1E, omittingEmptySubsequences: true) {
            let values = chunk.split(separator: 0, omittingEmptySubsequences: false)
                .map { String(decoding: $0, as: UTF8.self) }
            let record = String(decoding: chunk, as: UTF8.self)
            if values.count == 1, values[0].allSatisfy(\.isNewline) { continue }
            guard values.count == fields.count else {
                throw GitParseError(parser: "for-each-ref", message: "expected \(fields.count) fields, got \(values.count)", record: record)
            }
            var subject = values[8]
            while subject.last?.isNewline == true { subject.removeLast() }

            let refName = values[0]
            // 符号引用（origin/HEAD）不是真正的分支。
            guard values[5].isEmpty else { continue }

            let kind: GitBranch.Kind
            let name: String
            if refName.hasPrefix("refs/heads/") {
                kind = .local
                name = String(refName.dropFirst("refs/heads/".count))
            } else if refName.hasPrefix("refs/remotes/") {
                let (remote, branch) = splitRemote(String(refName.dropFirst("refs/remotes/".count)), remoteNames: remoteNames)
                // `refs/remotes/origin`（不带分支名，极旧的布局）跳过。
                guard !branch.isEmpty else { continue }
                kind = .remote(remote)
                name = branch
            } else {
                continue
            }

            let upstreamRef = values[3]
            var upstream: String?
            if upstreamRef.hasPrefix("refs/remotes/") {
                upstream = String(upstreamRef.dropFirst("refs/remotes/".count))
            } else if upstreamRef.hasPrefix("refs/heads/") {
                upstream = String(upstreamRef.dropFirst("refs/heads/".count))  // 上游是本地分支
            } else if !upstreamRef.isEmpty {
                upstream = upstreamRef
            }

            branches.append(GitBranch(
                refName: refName,
                name: name,
                kind: kind,
                sha: values[1],
                isHead: values[2] == "*",
                upstream: upstream,
                tracking: upstream == nil ? .none : parseTrack(values[4]),
                committerDate: GitLogParser.parseStrictISO8601(values[6])?.0,
                authorName: values[7],
                subject: subject
            ))
        }
        return branches
    }

    /// `[ahead 1, behind 2]` / `[ahead 1]` / `[behind 2]` / `[gone]` / 空（与上游一致）。
    public static func parseTrack(_ text: String) -> GitBranch.Tracking {
        let trimmed = text.trimmingCharacters(in: CharacterSet(charactersIn: "[] "))
        if trimmed.isEmpty { return .aheadBehind(ahead: 0, behind: 0) }
        if trimmed == "gone" { return .gone }
        var ahead = 0
        var behind = 0
        for part in trimmed.components(separatedBy: ", ") {
            let words = part.split(separator: " ")
            guard words.count == 2, let value = Int(words[1]) else { continue }
            if words[0] == "ahead" { ahead = value }
            if words[0] == "behind" { behind = value }
        }
        return .aheadBehind(ahead: ahead, behind: behind)
    }

    /// `origin/feature/x` → (`origin`, `feature/x`)。优先最长的已知 remote 名，否则取第一段。
    static func splitRemote(_ name: String, remoteNames: Set<String>) -> (String, String) {
        if let known = remoteNames.filter({ name.hasPrefix($0 + "/") }).max(by: { $0.count < $1.count }) {
            return (known, String(name.dropFirst(known.count + 1)))
        }
        guard let slash = name.firstIndex(of: "/") else { return (name, "") }
        return (String(name[..<slash]), String(name[name.index(after: slash)...]))
    }
}
