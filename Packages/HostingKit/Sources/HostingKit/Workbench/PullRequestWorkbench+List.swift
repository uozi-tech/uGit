import Foundation

public struct PullRequestRow: Sendable, Encodable {
    public struct Label: Sendable, Encodable {
        public var name: String
        public var color: String
    }

    public var mine = false
    public var requested = false
    public var number: Int
    public var title: String
    public var url: String
    public var head: String
    public var headSha: String
    public var sourceRepo = ""
    public var base: String
    public var author: String
    public var updatedAt: String
    public var state: String
    public var draft: Bool
    public var labels: [Label]
    public var checks = "unknown"
    public var reviewDecision = "unknown"
    public var comments: Int?
    public var additions: Int?
    public var deletions: Int?
    public var assignees: [String]
    public var requestedReviewers: [String]

    var authorID = 0
    var reviewerIDs: [Int] = []
    var sourceID = 0
    var targetID = 0

    enum CodingKeys: String, CodingKey {
        case mine, requested, number, title, url, head, headSha, sourceRepo, base, author, updatedAt, state, draft, labels, checks,
             reviewDecision, comments, additions, deletions, assignees, requestedReviewers
    }
}

public struct PullRequestRows: Sendable, Encodable {
    public var items: [PullRequestRow]
    /// 平台这一页是满的，可能还有下一页；按状态过滤后 `items` 可能更少。
    public var more: Bool
}

extension PullRequestWorkbench {
    static let pageSize = 30

    /// 一页 PR，按更新时间倒序。`state` 是 open / merged / closed / all。
    /// GitHub 和 Gitea 不能只查已合并的，merged 与 closed 都读已关闭的再过滤。
    public func list(page: Int, state: String) async throws -> PullRequestRows {
        guard page > 0 else { throw PullRequestFailure("Invalid page") }
        guard ["open", "merged", "closed", "all"].contains(state) else { throw PullRequestFailure("Invalid pull request state") }
        let hostState = state == "merged" ? "closed" : state
        let path = switch host {
        case .github: "/pulls?state=\(hostState)&sort=updated&direction=desc&per_page=\(Self.pageSize)&page=\(page)"
        case .gitea: "/pulls?state=\(hostState)&sort=recentupdate&limit=\(Self.pageSize)&page=\(page)"
        case .gitlab: "/merge_requests?state=\(state == "open" ? "opened" : state)&with_labels_details=true&order_by=updated_at&sort=desc&per_page=\(Self.pageSize)&page=\(page)"
        }
        let raw = try await get(repository + path).array
        var rows = raw.map(host == .gitlab ? mergeRequestRow : pullRequestRow).filter { state == "all" || $0.state == state }

        let viewer = isAuthenticated ? ((try? await get("/user"))?["id"].int ?? 0) : 0
        var projects: [Int: String] = [:]
        for index in rows.indices {
            rows[index].mine = viewer > 0 && viewer == rows[index].authorID
            rows[index].requested = viewer > 0 && rows[index].reviewerIDs.contains(viewer)
            let source = rows[index].sourceID
            guard source > 0 else { continue }
            if source == rows[index].targetID {
                rows[index].sourceRepo = "\(owner)/\(name)"
                continue
            }
            if projects[source] == nil {
                projects[source] = (try? await get("/projects/\(source)"))?["path_with_namespace"].string ?? ""
            }
            rows[index].sourceRepo = projects[source] ?? ""
        }
        return PullRequestRows(items: await enriched(rows), more: raw.count == Self.pageSize)
    }

    private func labels(_ raw: JSON) -> [PullRequestRow.Label] {
        // GitLab 可能只给名字。
        raw.array.map { PullRequestRow.Label(name: $0.string.isEmpty ? $0["name"].string : $0.string, color: $0["color"].string) }
            .filter { !$0.name.isEmpty }
    }

    private func handles(_ raw: [JSON]) -> [String] { raw.map(\.handle).filter { !$0.isEmpty } }

    private func pullRequestRow(_ raw: JSON) -> PullRequestRow {
        let reviewers = raw["requested_reviewers"].array
        let title = raw["title"].string
        return PullRequestRow(
            number: raw["number"].int, title: title, url: raw["html_url"].string,
            head: raw["head"]["ref"].string, headSha: raw["head"]["sha"].string, sourceRepo: raw["head"]["repo"]["full_name"].string,
            base: raw["base"]["ref"].string, author: raw["user"].handle, updatedAt: raw["updated_at"].string,
            state: Self.state(raw), draft: raw["draft"].bool || (host == .gitea && title.isGiteaDraftTitle), labels: labels(raw["labels"]),
            comments: raw["comments"].optionalInt, additions: raw["additions"].optionalInt, deletions: raw["deletions"].optionalInt,
            assignees: handles(raw["assignees"].array), requestedReviewers: handles(reviewers) + handles(raw["requested_teams"].array),
            authorID: raw["user"]["id"].int, reviewerIDs: reviewers.map { $0["id"].int }
        )
    }

    private func mergeRequestRow(_ raw: JSON) -> PullRequestRow {
        let waiting = raw["reviewers"].array.filter { !["approved", "reviewed"].contains($0["state"].string) }
        return PullRequestRow(
            number: raw["iid"].int, title: raw["title"].string, url: raw["web_url"].string,
            head: raw["source_branch"].string, headSha: raw["sha"].string, base: raw["target_branch"].string,
            author: raw["author"].handle, updatedAt: raw["updated_at"].string,
            state: Self.mergeRequestState(raw), draft: raw["draft"].bool || raw["work_in_progress"].bool, labels: labels(raw["labels"]),
            comments: raw["user_notes_count"].optionalInt,
            assignees: handles(raw["assignees"].array), requestedReviewers: handles(waiting),
            authorID: raw["author"]["id"].int, reviewerIDs: waiting.map { $0["id"].int },
            sourceID: raw["source_project_id"].int, targetID: raw["target_project_id"].int
        )
    }

    static func state(_ raw: JSON) -> String {
        guard raw["state"].string == "closed" else { return "open" }
        return raw["merged"].bool || !raw["merged_at"].string.isEmpty ? "merged" : "closed"
    }

    static func mergeRequestState(_ raw: JSON) -> String {
        let state = raw["state"].string
        return state == "merged" || state == "closed" ? state : "open"
    }

    // MARK: 检查、评审结论、增删行

    /// 补充信息拿不到时保持 unknown，不影响列表。
    private func enriched(_ rows: [PullRequestRow]) async -> [PullRequestRow] {
        guard !rows.isEmpty, host != .github || isAuthenticated else { return rows }
        let store = Rows(rows)
        await limited {
            switch host {
            case .github: await enrichGitHub(store)
            case .gitlab: await enrichGitLab(store)
            case .gitea: await enrichGitea(store)
            }
        }
        return await store.rows
    }

    private actor Rows {
        var rows: [PullRequestRow]
        init(_ rows: [PullRequestRow]) { self.rows = rows }
        func update(_ index: Int, _ change: @Sendable (inout PullRequestRow) -> Void) { change(&rows[index]) }
    }

    private func enrichGitHub(_ store: Rows) async {
        let rows = await store.rows
        let fields = rows.map {
            "p\($0.number):pullRequest(number:\($0.number)){number reviewDecision additions deletions comments{totalCount} commits(last:1){nodes{commit{statusCheckRollup{state}}}}}"
        }.joined()
        guard let data = try? await graphQL("query($owner:String!,$name:String!){repository(owner:$owner,name:$name){\(fields)}}",
                                            ["owner": owner, "name": name]) else { return }
        for (index, row) in rows.enumerated() {
            let node = data["repository"]["p\(row.number)"]
            guard node["number"].int == row.number else { continue }
            let rollup = node["commits"]["nodes"].array.first?["commit"]["statusCheckRollup"] ?? JSON(nil)
            let checks = rollup.isNull ? "none" : CheckRules.rollup(rollup["state"].string)
            let review = CheckRules.gitHubReview(node["reviewDecision"])
            let (additions, deletions, comments) = (node["additions"].int, node["deletions"].int, node["comments"]["totalCount"].int)
            await store.update(index) {
                ($0.checks, $0.reviewDecision, $0.additions, $0.deletions, $0.comments) = (checks, review, additions, deletions, comments)
            }
        }
    }

    private func enrichGitLab(_ store: Rows) async {
        let rows = await store.rows
        // 批准相关的字段不是每个版本都有；整个查询被拒时去掉它们再试一次。
        var project = JSON(nil)
        for approval in [" approved approvalsLeft", ""] where project.isNull {
            project = (try? await graphQL(
                "query($path:ID!,$iids:[String!]){project(fullPath:$path){mergeRequests(iids:$iids,first:100){nodes{iid diffStatsSummary{additions deletions} headPipeline{status}\(approval)}}}}",
                ["path": "\(owner)/\(name)", "iids": rows.map { String($0.number) }]
            ))?["project"] ?? JSON(nil)
        }
        for node in project["mergeRequests"]["nodes"].array {
            guard let index = rows.firstIndex(where: { String($0.number) == node["iid"].string }) else { continue }
            let stats = node["diffStatsSummary"], pipeline = node["headPipeline"]
            let additions = stats.isNull ? nil : stats["additions"].int, deletions = stats.isNull ? nil : stats["deletions"].int
            let checks = pipeline.isNull ? "none" : CheckRules.gitLabPipeline(pipeline["status"].string)
            let approved = node["approved"].optionalBool, left = node["approvalsLeft"].optionalInt
            let review: String? = if approved == true, (left ?? 0) == 0 { "approved" }
                else if let left, left > 0 { "review_required" }
                else if approved != nil { "none" }
                else { nil }
            await store.update(index) {
                if let additions, let deletions { ($0.additions, $0.deletions) = (additions, deletions) }
                $0.checks = checks
                if let review { $0.reviewDecision = review }
            }
        }
    }

    /// Gitea 没有批量接口，每个 PR 两个请求。
    private func enrichGitea(_ store: Rows) async {
        await Self.concurrently(Array(await store.rows.enumerated()).map { ($0.offset, $0.element) }) { index, row in
            if !row.headSha.isEmpty, let checks = try? await giteaChecks(row.headSha, cache: .brief(tag: "")) {
                await store.update(index) { $0.checks = checks.summary }
            }
            if var review = try? await giteaReviewDecision(row.number, cache: .brief(tag: row.updatedAt)) {
                if review == "none", !row.requestedReviewers.isEmpty, row.state == "open" { review = "review_required" }
                await store.update(index) { [review] in $0.reviewDecision = review }
            }
        }
    }

    func giteaChecks(_ sha: String, cache: PullRequestCall.Cache? = nil) async throws -> (summary: String, runs: [PullRequestDetail.Check]) {
        let combined = try await get("\(repository)/commits/\(sha.pathEscaped)/status", cache: cache)
        var runs: [PullRequestDetail.Check] = []
        for status in combined["statuses"].array {
            let state = status["status"].string.lowercased()
            runs.append(name: status["context"].string,
                        status: CheckRules.run(status: "", conclusion: "", state: state == "warning" ? "failure" : state),
                        url: status["target_url"].string)
        }
        return (CheckRules.summary(runs), runs)
    }

    /// 每个评审人只算最后一次表态。
    func giteaReviewDecision(_ number: Int, cache: PullRequestCall.Cache? = nil) async throws -> String {
        var latest: [String: String] = [:]
        for review in try await get("\(pullPath(number))/reviews", cache: cache).array where !review["dismissed"].bool {
            let state = review["state"].string.uppercased()
            guard state == "APPROVED" || state == "REQUEST_CHANGES" else { continue }
            let user = review["user"]
            latest[user.handle.isEmpty ? "id:\(user["id"].int)" : user.handle] = state
        }
        if latest.values.contains("REQUEST_CHANGES") { return "changes_requested" }
        return latest.isEmpty ? "none" : "approved"
    }
}
