import Foundation

extension GiteaDTO {
    struct Label: Decodable, Sendable {
        var id: Int64?
        var name: String
        /// 新版是 `e11d21`，旧版带 `#`。
        var color: String?
        var description: String?

        var model: HostingLabel { HostingLabel(id: id, name: name, color: color, description: description) }
    }

    struct Milestone: Decodable, Sendable {
        var id: Int64
        var title: String
        var state: String?
        var dueOn: String?

        var model: HostingMilestone {
            HostingMilestone(id: id, title: title, isOpen: state != "closed", dueOn: JSONCoding.date(dueOn))
        }
    }

    /// `issues` 接口的一条。带 `type=issues` 查询时不会有 PR，单个读取时仍可能是 PR（`pull_request` 不为 null）。
    struct Issue: Decodable, Sendable {
        struct PullRequestMarker: Decodable, Sendable {}

        var number: Int
        var title: String
        var body: String?
        var state: String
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
                author: user?.model(),
                labels: (labels ?? []).map(\.model),
                assignees: (assignees ?? []).map { $0.model() },
                milestone: milestone?.model,
                commentCount: comments ?? 0,
                htmlURL: JSONCoding.url(htmlUrl),
                createdAt: JSONCoding.date(createdAt),
                updatedAt: JSONCoding.date(updatedAt),
                closedAt: JSONCoding.date(closedAt)
            )
        }
    }

    /// 标签按 id 发（旧版只认 id）。
    struct CreateIssueBody: Encodable, Sendable {
        var title: String
        var body: String
        var labels: [Int64]?
        var assignees: [String]?
        var milestone: Int64?
    }

    /// `PATCH issues/{index}`；nil 的字段不编码。`milestone: 0` 清掉里程碑；`assignees: []` 清掉负责人。
    struct UpdateIssueBody: Encodable, Sendable {
        var title: String?
        var body: String?
        var state: String?
        var assignees: [String]?
        var milestone: Int64?
    }

    /// `PUT issues/{index}/labels`：全部换成这些。都有 id 时按 id 发（旧版只认 id），否则按名字（1.19+ 认）。
    struct LabelsBody: Encodable, Sendable {
        var labels: [LabelReference]

        enum LabelReference: Encodable, Sendable {
            case id(Int64)
            case name(String)

            func encode(to encoder: any Encoder) throws {
                var container = encoder.singleValueContainer()
                switch self {
                case .id(let id): try container.encode(id)
                case .name(let name): try container.encode(name)
                }
            }
        }

        init(_ labels: [HostingLabel]) {
            let ids = labels.compactMap(\.id)
            self.labels = ids.count == labels.count ? ids.map(LabelReference.id) : labels.map { .name($0.name) }
        }
    }
}

extension GiteaClient {
    /// `type=issues` 只要 Issue；`labels`（名字，逗号分隔）/ `assigned_by` / `created_by` / `q` 过滤。
    /// 有 `X-Total-Count` 时按总数判断有没有下一页，否则看这页满没满。仓库关了 Issue 时 404，原样抛出。
    public func issues(owner: String, name: String, query: IssueListQuery, page: Int, limit: Int) async throws -> HostingIssuePage {
        let size = min(max(limit, 1), Self.pageSize)
        let page = max(page, 1)
        var items = [
            URLQueryItem(name: "state", value: query.state.rawValue),
            URLQueryItem(name: "type", value: "issues"),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "limit", value: String(size)),
        ]
        if !query.labels.isEmpty { items.append(URLQueryItem(name: "labels", value: query.labels.joined(separator: ","))) }
        if let assignee = query.assignee { items.append(URLQueryItem(name: "assigned_by", value: assignee)) }
        if let author = query.author { items.append(URLQueryItem(name: "created_by", value: author)) }
        if !query.trimmedText.isEmpty { items.append(URLQueryItem(name: "q", value: query.trimmedText)) }
        let response = try await api.send("GET", api.url(["repos", owner, name, "issues"], query: items))
        let raw = try JSONCoding.decode([GiteaDTO.Issue].self, from: response.body)
        let hasMore: Bool = if let total = response.header("x-total-count").flatMap(Int.init) {
            (page - 1) * size + raw.count < total
        } else {
            raw.count >= size
        }
        return HostingIssuePage(issues: raw.compactMap(\.model), hasMore: hasMore && !raw.isEmpty)
    }

    public func issue(owner: String, name: String, number: Int) async throws -> HostingIssue {
        let dto = try await api.get(GiteaDTO.Issue.self, api.url(["repos", owner, name, "issues", String(number)]))
        guard let model = dto.model else { throw HostingError.notFound }
        return model
    }

    public func issueComments(owner: String, name: String, number: Int) async throws -> [HostingComment] {
        let comments = try await api.get([GiteaDTO.Comment].self, api.url(["repos", owner, name, "issues", String(number), "comments"]))
        return HostingComment.chronological(comments.map(\.model))
    }

    public func createIssueComment(owner: String, name: String, number: Int, body: String) async throws -> HostingComment {
        let url = api.url(["repos", owner, name, "issues", String(number), "comments"])
        let response = try await api.send("POST", url, body: GiteaDTO.CommentBody(body: body))
        return try JSONCoding.decode(GiteaDTO.Comment.self, from: response.body).model
    }

    public func issueLabels(owner: String, name: String) async throws -> [HostingLabel] {
        try await fetchAll(GiteaDTO.Label.self, segments: ["repos", owner, name, "labels"]).map(\.model)
    }

    public func assigneeCandidates(owner: String, name: String) async throws -> [HostingUser] {
        try await api.get([GiteaDTO.User].self, api.url(["repos", owner, name, "assignees"])).map { $0.model() }
    }

    public func milestones(owner: String, name: String) async throws -> [HostingMilestone] {
        try await fetchAll(GiteaDTO.Milestone.self, segments: ["repos", owner, name, "milestones"],
                           query: [URLQueryItem(name: "state", value: "open")]).map(\.model)
    }

    public func createIssue(owner: String, name: String, _ request: CreateIssueRequest) async throws -> HostingIssue {
        let labelIDs = request.labels.compactMap(\.id)
        let body = GiteaDTO.CreateIssueBody(
            title: request.title,
            body: request.body,
            labels: labelIDs.isEmpty ? nil : labelIDs,
            assignees: request.assignees.isEmpty ? nil : request.assignees,
            milestone: request.milestone
        )
        let response = try await api.send("POST", api.url(["repos", owner, name, "issues"]), body: body)
        return try Self.issueModel(response.body)
    }

    /// 标签走 `PUT issues/{index}/labels`（`PATCH` 不收标签），其余字段一次 `PATCH`；只改标签时再读一次 Issue。
    /// 关闭原因 Gitea 没有，忽略。
    public func updateIssue(owner: String, name: String, number: Int, _ request: UpdateIssueRequest) async throws -> HostingIssue {
        let path = ["repos", owner, name, "issues", String(number)]
        if let labels = request.labels {
            try await api.send("PUT", api.url(path + ["labels"]), body: GiteaDTO.LabelsBody(labels))
        }
        guard request.patchesIssue else { return try await issue(owner: owner, name: name, number: number) }
        let body = GiteaDTO.UpdateIssueBody(
            title: request.title,
            body: request.body,
            state: request.isOpen.map { $0 ? "open" : "closed" },
            assignees: request.assignees,
            milestone: request.milestone.map { change in
                switch change {
                case .set(let id): id
                case .clear: 0
                }
            }
        )
        let response = try await api.send("PATCH", api.url(path), body: body)
        return try Self.issueModel(response.body)
    }

    private static func issueModel(_ data: Data) throws -> HostingIssue {
        guard let model = try JSONCoding.decode(GiteaDTO.Issue.self, from: data).model else {
            throw HostingError.decoding("issue response is a pull request")
        }
        return model
    }
}
