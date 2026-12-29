import Foundation

extension GitHubDTO {
    struct Label: Decodable, Sendable {
        var id: Int64?
        var name: String
        var color: String?
        var description: String?

        var model: HostingLabel { HostingLabel(id: id, name: name, color: color, description: description) }
    }

    /// 改 Issue 时用里程碑的 `number`（不是 `id`）。
    struct Milestone: Decodable, Sendable {
        var number: Int64
        var title: String
        var state: String?
        var dueOn: String?

        var model: HostingMilestone {
            HostingMilestone(id: number, title: title, isOpen: state != "closed", dueOn: JSONCoding.date(dueOn))
        }
    }

    /// `issues` 接口的一条。PR 也在里面（带 `pull_request` 字段），`model` 对它返回 nil。
    struct Issue: Decodable, Sendable {
        struct PullRequestMarker: Decodable, Sendable {}

        var number: Int
        var title: String
        var body: String?
        var state: String
        var stateReason: String?
        var user: User?
        var labels: [Label]?
        var assignees: [User]?
        var milestone: Milestone?
        var comments: Int?
        var htmlUrl: String?
        var createdAt: String?
        var updatedAt: String?
        var closedAt: String?
        var pullRequest: PullRequestMarker?

        var model: HostingIssue? {
            guard pullRequest == nil else { return nil }
            return HostingIssue(
                number: number,
                title: title,
                body: body ?? "",
                state: state == "closed" ? .closed : .open,
                closeReason: stateReason.flatMap(HostingIssue.CloseReason.init(rawValue:)),
                author: user?.model,
                labels: (labels ?? []).map(\.model),
                assignees: (assignees ?? []).map(\.model),
                milestone: milestone?.model,
                commentCount: comments ?? 0,
                htmlURL: JSONCoding.url(htmlUrl),
                createdAt: JSONCoding.date(createdAt),
                updatedAt: JSONCoding.date(updatedAt),
                closedAt: JSONCoding.date(closedAt)
            )
        }
    }

    /// `search/issues` 的结果。
    struct IssueSearch: Decodable, Sendable {
        var totalCount: Int
        var items: [Issue]
    }

    struct CreateIssueBody: Encodable, Sendable {
        var title: String
        var body: String
        var labels: [String]?
        var assignees: [String]?
        var milestone: Int64?
    }

    /// `PATCH issues/{n}`：nil 的字段不发；清掉里程碑要明确发 `"milestone": null`，所以手写编码。
    struct UpdateIssueBody: Encodable, Sendable {
        var request: UpdateIssueRequest

        enum CodingKeys: String, CodingKey {
            case title, body, state, stateReason, labels, assignees, milestone
        }

        func encode(to encoder: any Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encodeIfPresent(request.title, forKey: .title)
            try container.encodeIfPresent(request.body, forKey: .body)
            if let isOpen = request.isOpen {
                try container.encode(isOpen ? "open" : "closed", forKey: .state)
                if !isOpen, let reason = request.closeReason {
                    try container.encode(reason.rawValue, forKey: .stateReason)
                }
            }
            try container.encodeIfPresent(request.labels?.map(\.name), forKey: .labels)
            try container.encodeIfPresent(request.assignees, forKey: .assignees)
            switch request.milestone {
            case .set(let number)?: try container.encode(number, forKey: .milestone)
            case .clear?: try container.encodeNil(forKey: .milestone)
            case nil: break
            }
        }
    }
}

extension GitHubClient {
    /// 默认走 `search/issues`：`is:issue` 在服务端就排除了 PR，一页 30 条都是 Issue（`repos/{o}/{r}/issues` 会混进 PR、
    /// 客户端滤掉后一页常常只剩几条，要连着翻好几页；PR 多的仓库尤其明显）。`hasMore` 看 `total_count`。
    /// 搜索接口有单独的每分钟限额：被限流且没有关键字时退回 `repos/{o}/{r}/issues`（`labels` / `assignee` / `creator`
    /// 过滤，按更新时间倒序，`hasMore` 按原始条数判断）。搜索索引有几秒延迟，刚改过的 Issue 可能还是旧状态。
    public func issues(owner: String, name: String, query: IssueListQuery, page: Int, limit: Int) async throws -> HostingIssuePage {
        let size = min(max(limit, 1), 100)
        let page = max(page, 1)
        do {
            let url = api.url(["search", "issues"], query: [
                URLQueryItem(name: "q", value: Self.searchQualifier(owner: owner, name: name, query: query)),
                URLQueryItem(name: "sort", value: "updated"),
                URLQueryItem(name: "order", value: "desc"),
                perPage(size),
                URLQueryItem(name: "page", value: String(page)),
            ])
            let result = try await api.get(GitHubDTO.IssueSearch.self, url)
            return HostingIssuePage(issues: result.items.compactMap(\.model),
                                    hasMore: !result.items.isEmpty && (page - 1) * size + result.items.count < result.totalCount)
        } catch HostingError.rateLimited(let resetAt) {
            guard query.trimmedText.isEmpty else { throw HostingError.rateLimited(resetAt: resetAt) }
        }
        var items = [
            URLQueryItem(name: "state", value: query.state.rawValue),
            URLQueryItem(name: "sort", value: "updated"),
            URLQueryItem(name: "direction", value: "desc"),
            perPage(size),
            URLQueryItem(name: "page", value: String(page)),
        ]
        if !query.labels.isEmpty { items.append(URLQueryItem(name: "labels", value: query.labels.joined(separator: ","))) }
        if let assignee = query.assignee { items.append(URLQueryItem(name: "assignee", value: assignee)) }
        if let author = query.author { items.append(URLQueryItem(name: "creator", value: author)) }
        let raw = try await api.get([GitHubDTO.Issue].self, api.url(["repos", owner, name, "issues"], query: items))
        return HostingIssuePage(issues: raw.compactMap(\.model), hasMore: raw.count >= size)
    }

    /// 搜索语法：`repo:o/r is:issue is:open label:"a b" assignee:x author:y 关键字`。
    static func searchQualifier(owner: String, name: String, query: IssueListQuery) -> String {
        var parts = ["repo:\(owner)/\(name)", "is:issue", "is:\(query.state.rawValue)"]
        parts += query.labels.map { "label:\"\($0.replacingOccurrences(of: "\"", with: ""))\"" }
        if let assignee = query.assignee { parts.append("assignee:\(assignee)") }
        if let author = query.author { parts.append("author:\(author)") }
        if !query.trimmedText.isEmpty { parts.append(query.trimmedText) }
        return parts.joined(separator: " ")
    }

    public func issue(owner: String, name: String, number: Int) async throws -> HostingIssue {
        let dto = try await api.get(GitHubDTO.Issue.self, api.url(["repos", owner, name, "issues", String(number)]))
        // 号码其实是个 PR：对 Issue 页来说就是没有这个 Issue。
        guard let model = dto.model else { throw HostingError.notFound }
        return model
    }

    public func issueComments(owner: String, name: String, number: Int) async throws -> [HostingComment] {
        let url = api.url(["repos", owner, name, "issues", String(number), "comments"], query: [perPage(100)])
        return HostingComment.chronological(try await fetchAll(GitHubDTO.IssueComment.self, url).map(\.model))
    }

    public func createIssueComment(owner: String, name: String, number: Int, body: String) async throws -> HostingComment {
        let url = api.url(["repos", owner, name, "issues", String(number), "comments"])
        let response = try await api.send("POST", url, body: GitHubDTO.CommentBody(body: body))
        return try JSONCoding.decode(GitHubDTO.IssueComment.self, from: response.body).model
    }

    public func issueLabels(owner: String, name: String) async throws -> [HostingLabel] {
        try await fetchAll(GitHubDTO.Label.self, api.url(["repos", owner, name, "labels"], query: [perPage(100)])).map(\.model)
    }

    public func assigneeCandidates(owner: String, name: String) async throws -> [HostingUser] {
        try await fetchAll(GitHubDTO.User.self, api.url(["repos", owner, name, "assignees"], query: [perPage(100)])).map(\.model)
    }

    public func milestones(owner: String, name: String) async throws -> [HostingMilestone] {
        let url = api.url(["repos", owner, name, "milestones"], query: [URLQueryItem(name: "state", value: "open"), perPage(100)])
        return try await fetchAll(GitHubDTO.Milestone.self, url).map(\.model)
    }

    public func createIssue(owner: String, name: String, _ request: CreateIssueRequest) async throws -> HostingIssue {
        let body = GitHubDTO.CreateIssueBody(
            title: request.title,
            body: request.body,
            labels: request.labels.isEmpty ? nil : request.labels.map(\.name),
            assignees: request.assignees.isEmpty ? nil : request.assignees,
            milestone: request.milestone
        )
        let response = try await api.send("POST", api.url(["repos", owner, name, "issues"]), body: body)
        return try Self.issueModel(response.body)
    }

    /// 一次 `PATCH issues/{n}` 改完全部给了的字段（标签按名字、里程碑按 number）。
    public func updateIssue(owner: String, name: String, number: Int, _ request: UpdateIssueRequest) async throws -> HostingIssue {
        let response = try await api.send("PATCH", api.url(["repos", owner, name, "issues", String(number)]),
                                          body: GitHubDTO.UpdateIssueBody(request: request))
        return try Self.issueModel(response.body)
    }

    private static func issueModel(_ data: Data) throws -> HostingIssue {
        guard let model = try JSONCoding.decode(GitHubDTO.Issue.self, from: data).model else {
            throw HostingError.decoding("issue response is a pull request")
        }
        return model
    }
}
