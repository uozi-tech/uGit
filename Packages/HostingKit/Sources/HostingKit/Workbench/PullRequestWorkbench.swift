import Foundation

// 从 tolo（Apache-2.0，backend/services/projecttools/worktree/pr_*.go）移植：PR 列表、详情、差异、时间线、评审线程与评审操作，
// 覆盖 GitHub、Gitea、GitLab。字段名和取值就是 tolo 客户端用的协议，改动要两边一起改。
//
// 网络由调用方提供（`PullRequestTransport`）：令牌、代理、证书、缓存都留在调用方，这里只决定请求什么、怎么解读。

public enum PullRequestHost: String, Sendable, Codable {
    case github, gitea, gitlab
}

/// 一次请求。`url` 一定以仓库的 API 根地址（或同一站点的 GraphQL 地址）开头，调用方应再核对一遍才附上令牌。
public struct PullRequestCall: Sendable, Equatable {
    public enum Cache: Sendable, Equatable {
        /// 带 `If-None-Match` 之类的条件请求；没变时 `notModified` 为真，`body` 是上次的内容。
        case conditional
        /// 结果可以短暂复用，`tag` 变了就不能复用。
        case brief(tag: String)
        /// CI 日志：纯文本，会转到别的主机（换主机时不带令牌），只要最后 256 KB；前面有省略时 `truncated` 为真。
        case logTail
    }

    public var method: String
    public var url: String
    public var body: Data?
    public var cache: Cache?
}

public struct PullRequestReply: Sendable {
    public var status: Int
    public var body: Data
    public var notModified: Bool
    public var truncated: Bool

    public init(status: Int, body: Data, notModified: Bool = false, truncated: Bool = false) {
        self.status = status
        self.body = body
        self.notModified = notModified
        self.truncated = truncated
    }
}

public protocol PullRequestTransport: Sendable {
    /// 拿到任何 HTTP 响应都正常返回；没拿到才抛错。要响应任务取消。
    func send(_ call: PullRequestCall) async throws -> PullRequestReply
}

/// 给用户看的失败原因，英文，和 tolo 原来的文字一致。
public struct PullRequestFailure: Error, Sendable, Equatable {
    public var message: String
    public init(_ message: String) { self.message = message }
}

public struct PullRequestWorkbench: Sendable {
    public var host: PullRequestHost
    /// API 根地址，不带结尾斜杠，如 `https://git.example.com/api/v1`。
    public var base: String
    /// 仓库在 API 里的路径，已编码，如 `/repos/team/repo`、`/projects/team%2Frepo`。
    public var repository: String
    public var owner: String
    public var name: String
    public var isAuthenticated: Bool
    public var transport: any PullRequestTransport

    static let enrichTimeout = Duration.seconds(8)
    static let concurrency = 6
    static let timelinePage = 100

    public init(host: PullRequestHost, base: String, repository: String, owner: String, name: String,
                isAuthenticated: Bool, transport: any PullRequestTransport) {
        self.host = host
        self.base = base
        self.repository = repository
        self.owner = owner
        self.name = name
        self.isAuthenticated = isAuthenticated
        self.transport = transport
    }

    // MARK: 收发

    @discardableResult
    func request(_ method: String, _ path: String, _ body: [String: Any]? = nil, cache: PullRequestCall.Cache? = nil) async throws -> Data {
        try await request(method, url: base + path, body, cache: cache)
    }

    private func request(_ method: String, url: String, _ body: [String: Any]?, cache: PullRequestCall.Cache?) async throws -> Data {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        let reply = try await transport.send(PullRequestCall(method: method, url: url, body: data, cache: cache))
        guard (200..<300).contains(reply.status) else {
            throw PullRequestFailure("\(host.rawValue) API returned HTTP \(reply.status)")
        }
        return reply.body
    }

    func get(_ path: String, cache: PullRequestCall.Cache? = nil) async throws -> JSON {
        try JSON(data: try await request("GET", path, cache: cache))
    }

    func conditionalGet(_ path: String) async throws -> PullRequestReply {
        let reply = try await transport.send(PullRequestCall(method: "GET", url: base + path, body: nil, cache: .conditional))
        guard (200..<300).contains(reply.status) || reply.notModified else { throw PullRequestFailure("HTTP \(reply.status)") }
        return reply
    }

    private var graphQLURL: String? {
        switch host {
        case .github: base == "https://api.github.com" ? base + "/graphql" : dropping("/v3") + "/graphql"
        case .gitlab: dropping("/v4") + "/graphql"
        case .gitea: nil
        }
    }

    private func dropping(_ suffix: String) -> String { base.hasSuffix(suffix) ? String(base.dropLast(suffix.count)) : base }

    /// 响应里同时有 `data` 和 `errors` 时取 `data`：不同版本的平台缺个别字段，其余的照样能用。
    @discardableResult
    func graphQL(_ query: String, _ variables: [String: Any]) async throws -> JSON {
        let reply = try await graphQLReply(query, variables)
        guard !reply["data"].isNull else {
            throw PullRequestFailure(reply["errors"].array.first?["message"].string ?? "Empty GraphQL response")
        }
        return reply["data"]
    }

    /// 整个响应，`errors` 由调用方判断。
    func graphQLReply(_ query: String, _ variables: [String: Any]) async throws -> JSON {
        guard let url = graphQLURL else { throw PullRequestFailure("GraphQL unavailable") }
        return try JSON(data: try await request("POST", url: url, ["query": query, "variables": variables], cache: nil))
    }

    func pullPath(_ number: Int) -> String {
        "\(repository)/\(host == .gitlab ? "merge_requests" : "pulls")/\(number)"
    }

    /// 限时跑一段只读的补充查询；超时后已经写进去的部分保留。
    func limited(_ work: @escaping @Sendable () async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await work() }
            group.addTask { try? await Task.sleep(for: Self.enrichTimeout) }
            await group.next()
            group.cancelAll()
        }
    }

    /// 最多 `concurrency` 个同时跑。
    static func concurrently<Item: Sendable>(_ items: [Item], _ work: @escaping @Sendable (Item) async -> Void) async {
        await withTaskGroup(of: Void.self) { group in
            for (index, item) in items.enumerated() {
                if index >= concurrency { await group.next() }
                group.addTask { await work(item) }
            }
        }
    }
}

// MARK: - 共用的小规则

/// 宽松地读 JSON：缺字段、`null`、类型不对都当作零值，平台的版本差异不会让整页失败。
struct JSON {
    let value: Any?

    init(_ value: Any?) { self.value = value is NSNull ? nil : value }

    init(data: Data) throws {
        do {
            self.init(try JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]))
        } catch {
            throw PullRequestFailure("Code host returned an invalid response")
        }
    }

    subscript(_ key: String) -> JSON { JSON((value as? [String: Any])?[key]) }
    var isNull: Bool { value == nil }
    var string: String { value as? String ?? "" }
    var bool: Bool { optionalBool ?? false }
    var optionalBool: Bool? { value as? Bool }
    var optionalInt: Int? { (value as? NSNumber)?.intValue }
    var int: Int { optionalInt ?? 0 }
    /// 大于 0 的行号，否则 `nil`。
    var line: Int? { optionalInt.flatMap { $0 > 0 ? $0 : nil } }
    var array: [JSON] { (value as? [Any])?.map { JSON($0) } ?? [] }

    /// 用户的显示名：各平台字段不同。
    var handle: String {
        for key in ["login", "username", "slug", "name"] where !self[key].string.isEmpty { return self[key].string }
        return ""
    }
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }

    /// 路径里的一段，保留的字符和 Go 的 `url.PathEscape` 相同。
    var pathEscaped: String {
        addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~$&+=:@")) ?? self
    }

    /// 只留能点开的 http(s) 链接。
    var webLink: String {
        guard let url = URL(string: trimmed), let scheme = url.scheme?.lowercased(), scheme == "https" || scheme == "http",
              let host = url.host(), !host.isEmpty else { return "" }
        return url.absoluteString
    }

    /// 评论正文最多 20,000 字节，不从一个字中间截断。
    var eventBody: String {
        let limit = 20_000
        guard utf8.count > limit else { return self }
        var cut = utf8.index(utf8.startIndex, offsetBy: limit)
        while cut > startIndex, UTF8.isContinuation(utf8[cut]) { cut = utf8.index(before: cut) }
        return String(self[..<cut]) + "…"
    }

    var isGitCommit: Bool {
        (utf8.count == 40 || utf8.count == 64) && utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    func precedes(_ other: String) -> Bool { utf8.lexicographicallyPrecedes(other.utf8) }

    var isGiteaDraftTitle: Bool {
        let upper = trimmed.uppercased()
        return upper.hasPrefix("WIP:") || upper.hasPrefix("WIP ") || upper.hasPrefix("[WIP]")
    }
}

public enum PullRequestMergeChoice {
    public static func normalized(_ method: String) -> String {
        let method = method.trimmed.lowercased()
        return method == "merge" || method == "rebase" ? method : "squash"
    }

    static func pick(_ methods: [String], preferred: String) -> String {
        let preferred = normalized(preferred)
        return methods.isEmpty || methods.contains(preferred) ? preferred : methods[0]
    }
}

/// 从检查的链接里认出 CI 的编号。
enum CheckLink {
    /// `/actions/runs/<运行>[/job/<任务>]`；老式的 `/runs/<编号>` 是任务号。
    static func gitHub(_ url: String) -> (run: String, job: String) {
        if let match = url.firstMatch(of: #/\/actions\/runs\/([0-9]+)(?:\/job\/([0-9]+))?/#) { return (String(match.1), match.2.map(String.init) ?? "") }
        return ("", url.firstMatch(of: #/\/runs\/([0-9]+)/#).map { String($0.1) } ?? "")
    }

    static func gitLabJob(_ url: String) -> String {
        url.firstMatch(of: #/\/-\/jobs\/([0-9]+)/#).map { String($0.1) } ?? ""
    }
}

/// 检查结果的几种写法统一成 passing / pending / failing / skipped / none / unknown。
enum CheckRules {
    static func run(status: String, conclusion: String, state: String) -> String {
        let status = status.lowercased(), conclusion = conclusion.lowercased(), state = state.lowercased()
        if !status.isEmpty, status != "completed" { return "pending" }
        if !conclusion.isEmpty {
            switch conclusion {
            case "success", "neutral": return "passing"
            case "skipped": return "skipped"
            default: return "failing"
            }
        }
        switch state {
        case "", "pending", "expected": return "pending"
        case "success": return "passing"
        default: return "failing"
        }
    }

    static func rollup(_ state: String) -> String {
        switch state.uppercased() {
        case "SUCCESS": "passing"
        case "PENDING", "EXPECTED": "pending"
        case "FAILURE", "ERROR": "failing"
        default: "unknown"
        }
    }

    static func gitLabPipeline(_ status: String) -> String {
        switch status.lowercased() {
        case "", "skipped", "manual": "none"
        case "success": "passing"
        case "failed", "canceled", "canceling": "failing"
        default: "pending"
        }
    }

    static func gitLabJob(_ status: String) -> String {
        switch status.lowercased() {
        case "success": "passing"
        case "failed", "canceled", "canceling": "failing"
        case "skipped", "manual": "skipped"
        default: "pending"
        }
    }

    static func summary(_ runs: [PullRequestDetail.Check]) -> String {
        if runs.isEmpty { return "none" }
        if runs.contains(where: { $0.status == "failing" }) { return "failing" }
        return runs.contains { $0.status == "pending" } ? "pending" : "passing"
    }

    static func gitHubReview(_ decision: JSON) -> String {
        switch decision.string {
        case "APPROVED": "approved"
        case "CHANGES_REQUESTED": "changes_requested"
        case "REVIEW_REQUIRED": "review_required"
        default: "none"
        }
    }
}
