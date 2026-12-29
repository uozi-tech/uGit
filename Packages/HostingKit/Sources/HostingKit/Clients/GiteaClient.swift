import Foundation

/// Gitea API v1 客户端（端点 `<origin>/api/v1`，端口保留）。
///
/// - 认证：`Authorization: token <PAT>`。
/// - 翻页：`page` + `limit=50`。有 `X-Total-Count` 时取满总数为止，否则取到不满一页为止
///   （服务端 `MAX_RESPONSE_ITEMS` 小于 50 时只靠「短页」会提前停，所以优先看总数）。
///   评论与审查的行内评论接口不分页（没有 `page` / `limit`，每次都返回全部），只请求一次，不走翻页。
public struct GiteaClient: HostingClient {
    public let endpoint: HostingEndpoint
    let api: APIRequester

    static let pageSize = 50

    /// `tokenSource`：会过期的 OAuth token 的续期器；给了就每次请求前向它取 token，`token` 只作初值。
    public init(endpoint: HostingEndpoint, token: String, configuration: HostingClientConfiguration, tokenSource: (any HostingTokenSource)? = nil) {
        self.endpoint = endpoint
        self.api = APIRequester(
            baseURL: endpoint.apiURL,
            token: token,
            scheme: .token,
            accept: "application/json",
            configuration: configuration,
            tokenSource: tokenSource
        )
    }

    // MARK: 账号

    public func authenticatedAccount() async throws -> HostingAccount {
        let user = try await api.get(GiteaDTO.User.self, api.url(["user"]))
        let emails = await (try? api.get([GiteaDTO.Email].self, api.url(["user", "emails"]))) ?? []
        let name = user.fullName?.trimmingCharacters(in: .whitespaces)
        return HostingAccount(
            endpoint: endpoint,
            login: user.loginName,
            id: user.id,
            name: (name?.isEmpty ?? true) ? nil : name,
            avatarURL: JSONCoding.url(user.avatarUrl),
            emails: emails.map(\.model),
            token: api.token
        )
    }

    /// 按 login 查用户，头像回落链的第二步（提交作者名 → Gitea 用户 → 头像）。
    public func user(login: String) async throws -> HostingUser? {
        do {
            return try await api.get(GiteaDTO.User.self, api.url(["users", login])).model()
        } catch HostingError.notFound {
            return nil
        }
    }

    public func organizations() async throws -> [HostingUser] {
        try await fetchAll(GiteaDTO.Organization.self, segments: ["user", "orgs"]).map(\.model)
    }

    // MARK: 仓库

    /// 同 Electron 版：先取当前用户 id，再 `repos/search?uid=<id>&private=true` 分页。
    /// 搜索接口返回 `{ "ok": true, "data": [...] }`，包含用户自己的、协作的与所在组织的仓库。
    public func userRepositories() -> AsyncThrowingStream<[HostingRepository], any Error> {
        pagedStream { yield in
            let user = try await api.get(GiteaDTO.User.self, api.url(["user"]))
            try await fetchPages(segments: ["repos", "search"], query: [
                URLQueryItem(name: "uid", value: String(user.id)),
                URLQueryItem(name: "private", value: "true"),
            ]) { body in
                let page = try JSONCoding.decode(GiteaDTO.SearchResults.self, from: body).data
                yield(page.map(\.model))
                return (page.count, true)
            }
        }
    }

    public func repository(owner: String, name: String) async throws -> HostingRepository {
        try await api.get(GiteaDTO.Repository.self, api.url(["repos", owner, name])).model
    }

    public func fork(owner: String, name: String) async throws -> HostingRepository {
        let response = try await api.send("POST", api.url(["repos", owner, name, "forks"]), body: GiteaDTO.EmptyBody())
        return try JSONCoding.decode(GiteaDTO.Repository.self, from: response.body).model
    }

    public func createRepository(_ request: CreateRepositoryRequest) async throws -> HostingRepository {
        let path = request.organization.map { ["orgs", $0, "repos"] } ?? ["user", "repos"]
        let body = GiteaDTO.CreateRepositoryBody(name: request.name, description: request.description, private: request.isPrivate)
        let response = try await api.send("POST", api.url(path), body: body)
        return try JSONCoding.decode(GiteaDTO.Repository.self, from: response.body).model
    }

    // MARK: PR

    /// 仓库关闭了 PR 功能时 Gitea 返回 404，这里按「没有 PR」处理（同 Electron 版 `fetchAll`）。
    public func openPullRequests(owner: String, name: String) async throws -> [HostingPullRequest] {
        try await fetchAll(
            GiteaDTO.PullRequest.self,
            segments: ["repos", owner, name, "pulls"],
            query: [URLQueryItem(name: "state", value: "open")],
            notFoundMeansEmpty: true
        ).map(\.model)
    }

    /// 仓库关闭了 PR 功能（404）时为空。
    public func closedPullRequests(owner: String, name: String, page: Int, limit: Int) async throws -> [HostingPullRequest] {
        let url = api.url(["repos", owner, name, "pulls"], query: [
            URLQueryItem(name: "state", value: "closed"),
            URLQueryItem(name: "sort", value: "recentupdate"),
            URLQueryItem(name: "page", value: String(max(page, 1))),
            URLQueryItem(name: "limit", value: String(min(max(limit, 1), 50))),
        ])
        do {
            let list = try await api.get([GiteaDTO.PullRequest].self, url).map(\.model)
            return try await resolvingEndedHeads(list, owner: owner, name: name)
        } catch HostingError.notFound {
            return []
        }
    }

    /// Gitea 的列表接口不能按「合并了没有」筛，只能读 `state=closed` 再自己分：每页要满 50 条，少翻几页。
    ///
    /// 游标是「页码:前面各页共几条」。有 `X-Total-Count` 时按总数判断到没到底（服务端的每页上限可能小于 50），
    /// 没有时看是不是短页。
    public func endedPullRequests(owner: String, name: String, state: EndedPullRequestState, after cursor: String?) async throws -> HostingPullRequestPage {
        let position = (cursor ?? "").split(separator: ":").compactMap { Int($0) }
        let (page, seen) = position.count == 2 ? (position[0], position[1]) : (1, 0)
        let url = api.url(["repos", owner, name, "pulls"], query: [
            URLQueryItem(name: "state", value: "closed"),
            URLQueryItem(name: "sort", value: "recentupdate"),
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "limit", value: String(Self.pageSize)),
        ])
        let response: HTTPResponse
        do {
            response = try await api.send("GET", url)
        } catch HostingError.notFound {
            return HostingPullRequestPage(pullRequests: [])
        }
        let list = try JSONCoding.decode([GiteaDTO.PullRequest].self, from: response.body).map(\.model)
        let fetched = seen + list.count
        let hasMore = if let total = response.header("x-total-count").flatMap(Int.init) {
            !list.isEmpty && fetched < total
        } else {
            list.count >= Self.pageSize
        }
        // 先筛再补查头提交：这一页没有要的那一类时不多发请求。
        let wanted = list.filter { $0.state == state.pullRequestState }
        return HostingPullRequestPage(
            pullRequests: try await resolvingEndedHeads(wanted, owner: owner, name: name),
            nextCursor: hasMore ? "\(page + 1):\(fetched)" : nil
        )
    }

    /// 用 `sort=recentupdate` 倒序翻页，某页最后一条早于 `since` 即停（Electron 版拉全量再过滤）。
    public func pullRequests(owner: String, name: String, updatedSince since: Date, maxResults: Int) async throws -> [HostingPullRequest] {
        var collected: [HostingPullRequest] = []
        do {
            try await fetchPages(segments: ["repos", owner, name, "pulls"], query: [
                URLQueryItem(name: "state", value: "all"),
                URLQueryItem(name: "sort", value: "recentupdate"),
            ]) { body in
                let page = try JSONCoding.decode([GiteaDTO.PullRequest].self, from: body)
                collected.append(contentsOf: page.map(\.model))
                if collected.count >= maxResults {
                    throw HostingError.tooManyResults(limit: maxResults)
                }
                let keepGoing = (collected.last?.updatedAt).map { $0 > since } ?? false
                return (page.count, keepGoing)
            }
        } catch HostingError.notFound where collected.isEmpty {
            return []
        }
        return try await resolvingEndedHeads(collected.filter { ($0.updatedAt ?? .distantPast) >= since }, owner: owner, name: name)
    }

    public func pullRequest(owner: String, name: String, number: Int) async throws -> HostingPullRequest {
        let model = try await api.get(GiteaDTO.PullRequest.self, api.url(["repos", owner, name, "pulls", String(number)])).model
        return try await resolvingDetails(model, owner: owner, name: name)
    }

    /// 单个 PR 要补查的两处一起补：已结束的头提交、还在等谁审查。
    private func resolvingDetails(_ pullRequest: HostingPullRequest, owner: String, name: String) async throws -> HostingPullRequest {
        async let ended = resolvingEndedHead(pullRequest, owner: owner, name: name)
        async let reviewed = resolvingRequestedReviewers(pullRequest, owner: owner, name: name)
        var result = try await ended
        let reviewers = try await reviewed
        result.requestedReviewers = reviewers.requestedReviewers
        result.requestedReviewersMayIncludeReviewed = reviewers.requestedReviewersMayIncludeReviewed
        return result
    }

    /// 从 `requested_reviewers` 里去掉审查过的人（见 `HostingPullRequest.requestedReviewers`），只留最新一条是
    /// `REQUEST_REVIEW` 的；审查过又被重新请求的人因此还在。没有评审人时不查；审查记录读不到就原样留着。
    private func resolvingRequestedReviewers(_ pullRequest: HostingPullRequest, owner: String, name: String) async throws -> HostingPullRequest {
        guard pullRequest.requestedReviewersMayIncludeReviewed else { return pullRequest }
        do {
            let reviews = try await fetchAll(GiteaDTO.Review.self, segments: ["repos", owner, name, "pulls", String(pullRequest.number), "reviews"])
            var pullRequest = pullRequest
            pullRequest.requestedReviewers = Self.pendingReviewers(pullRequest.requestedReviewers, reviews: reviews)
            pullRequest.requestedReviewersMayIncludeReviewed = false
            return pullRequest
        } catch {
            try Task.checkCancellation()
            return pullRequest
        }
    }

    /// 纯函数，便于单测。每人最新的一条按 Gitea 自己的规则取：没被驳回的批准 / 要求修改 / 评论 / 请求审查里 `updated_at`
    /// 最晚的，相同时取 id 大的。一条都没有的人留着。
    static func pendingReviewers(_ requested: [HostingUser], reviews: [GiteaDTO.Review]) -> [HostingUser] {
        let counted: Set<String> = ["APPROVED", "REQUEST_CHANGES", "COMMENT", "REQUEST_REVIEW"]
        var latest: [String: (date: Date, id: Int64, state: String)] = [:]
        for review in reviews where review.dismissed != true {
            guard let state = review.state?.uppercased(), counted.contains(state),
                  let login = review.user?.loginName.lowercased(), !login.isEmpty else { continue }
            let date = JSONCoding.date(review.updatedAt) ?? JSONCoding.date(review.submittedAt) ?? .distantPast
            if let current = latest[login], (current.date, current.id) > (date, review.id) { continue }
            latest[login] = (date, review.id, state)
        }
        return requested.filter { user in
            latest[user.login.lowercased()].map { $0.state == "REQUEST_REVIEW" } ?? true
        }
    }

    /// 把已结束的 PR 的 `head.sha` 换成它真正的头提交（`refs/pull/<N>/head`）。
    ///
    /// 源分支还在时，Gitea 给的 `head.sha` 是分支**现在**的 tip：`dev` → `main` 合并后 `dev` 继续推，已合并的 PR 就指向
    /// 一个不属于它的提交。源分支删了的（`head.ref` 是 `refs/pull/<N>/head`）本来就对，不查。
    /// 只有一条要换时单查，多条时一次取全部 PR 的 ref。查不到（没有代码权限、迁移来的 PR 没有这个 ref、请求失败）就置空：
    /// 不留错的，也不让这次补查拖垮已经读到的列表或已经成功的写操作。
    private func resolvingEndedHeads(_ list: [HostingPullRequest], owner: String, name: String) async throws -> [HostingPullRequest] {
        let stale = list.filter { $0.state != .open && !$0.head.ref.hasPrefix("refs/pull/") }
        guard !stale.isEmpty else { return list }
        let path = stale.count == 1 ? [String(stale[0].number), "head"] : []
        var heads: [String: String] = [:]
        do {
            // 按前缀匹配，总是返回数组（只有一条也是）。
            let refs = try await api.get([GiteaDTO.GitRef].self, api.url(["repos", owner, name, "git", "refs", "pull"] + path))
            heads = Dictionary(refs.map { ($0.ref, $0.object.sha) }) { first, _ in first }
        } catch {
            try Task.checkCancellation()
        }
        let numbers = Set(stale.map(\.number))
        return list.map { pullRequest in
            guard numbers.contains(pullRequest.number) else { return pullRequest }
            var pullRequest = pullRequest
            pullRequest.head.sha = heads["refs/pull/\(pullRequest.number)/head"] ?? ""
            return pullRequest
        }
    }

    private func resolvingEndedHead(_ pullRequest: HostingPullRequest, owner: String, name: String) async throws -> HostingPullRequest {
        try await resolvingEndedHeads([pullRequest], owner: owner, name: name)[0]
    }

    /// Gitea 不支持草稿 PR 参数，`isDraft` 被忽略（Gitea 用标题前缀 `WIP:` 表示草稿）。
    public func createPullRequest(owner: String, name: String, _ request: CreatePullRequestRequest) async throws -> HostingPullRequest {
        let body = GiteaDTO.CreatePullRequestBody(base: request.base, head: request.head, title: request.title, body: request.body)
        let response = try await api.send("POST", api.url(["repos", owner, name, "pulls"]), body: body)
        return try JSONCoding.decode(GiteaDTO.PullRequest.self, from: response.body).model
    }

    // MARK: PR 对话与合并

    /// 普通评论（`issues/{index}/comments`，失败就抛）+ 审查（`pulls/{index}/reviews`）+ 每次审查的行内评论
    /// （`reviews/{id}/comments`，只为 `comments_count > 0` 的审查请求）。审查相关的读不到时不出现在对话里。
    public func pullRequestComments(owner: String, name: String, number: Int) async throws -> [HostingComment] {
        let pull = ["repos", owner, name, "pulls", String(number)]
        var all = try await issueComments(owner: owner, name: name, number: number)
        let reviews = try optionalPart(await capture { try await fetchAll(GiteaDTO.Review.self, segments: pull + ["reviews"]) })
        all += reviews.compactMap(\.model)
        for review in reviews where (review.commentsCount ?? 0) > 0 {
            let comments = try optionalPart(await capture {
                try await api.get([GiteaDTO.ReviewComment].self, api.url(pull + ["reviews", String(review.id), "comments"]))
            })
            all += comments.map(\.model)
        }
        return HostingComment.chronological(all)
    }


    /// `Do` 取 `merge` / `squash` / `rebase`（变基后快进）。成功时响应体为空。
    public func mergePullRequest(owner: String, name: String, number: Int, _ request: MergePullRequestRequest) async throws {
        let body = GiteaDTO.MergeBody(style: request.method.rawValue, headCommitID: request.expectedHeadSHA)
        try await api.send("POST", api.url(["repos", owner, name, "pulls", String(number), "merge"]), body: body)
    }

    public func setPullRequestOpen(owner: String, name: String, number: Int, isOpen: Bool) async throws -> HostingPullRequest {
        let body = GiteaDTO.PullRequestStateBody(state: isOpen ? "open" : "closed")
        let response = try await api.send("PATCH", api.url(["repos", owner, name, "pulls", String(number)]), body: body)
        return try await resolvingDetails(JSONCoding.decode(GiteaDTO.PullRequest.self, from: response.body).model, owner: owner, name: name)
    }

    public func updatePullRequest(owner: String, name: String, number: Int, _ request: UpdatePullRequestRequest) async throws -> HostingPullRequest {
        let body = GiteaDTO.UpdatePullRequestBody(title: request.title, body: request.body)
        let response = try await api.send("PATCH", api.url(["repos", owner, name, "pulls", String(number)]), body: body)
        return try await resolvingDetails(JSONCoding.decode(GiteaDTO.PullRequest.self, from: response.body).model, owner: owner, name: name)
    }

    // MARK: 评审人

    /// `repos/{owner}/{repo}/reviewers`（Gitea 1.15+）：能被请求审查的人，一次全给、不翻页。
    public func reviewerCandidates(owner: String, name: String) async throws -> [HostingUser] {
        try await api.get([GiteaDTO.User].self, api.url(["repos", owner, name, "reviewers"]))
            .map { $0.model() }
            .filter { !$0.login.isEmpty }
    }

    /// `POST` 返回新建的审查请求、`DELETE` 返回 204，都不带 PR，所以最后重读一次 PR。
    public func updateRequestedReviewers(owner: String, name: String, number: Int, adding: [String], removing: [String]) async throws -> HostingPullRequest {
        let url = api.url(["repos", owner, name, "pulls", String(number), "requested_reviewers"])
        if !removing.isEmpty {
            try await api.send("DELETE", url, body: GiteaDTO.RequestedReviewersBody(reviewers: removing))
        }
        if !adding.isEmpty {
            try await api.send("POST", url, body: GiteaDTO.RequestedReviewersBody(reviewers: adding))
        }
        return try await pullRequest(owner: owner, name: name, number: number)
    }

    // MARK: CI 状态

    /// `commits/{ref}/statuses?sort=recentupdate&limit=100`，再按 Electron 版规则汇总：
    /// 同一 context 只保留最新一条（`updated_at`，没有则 `created_at`；时间无法比较时比 id），
    /// `warning` 视为 failure，整体 failure > pending > success。
    ///
    /// 一条 status 都没有、而 `ref` 是提交 sha 时，再查 Gitea Actions 的运行（`actions/runs?head_sha=`）：
    /// Actions 只给 push 的头提交和 PR 写 commit status，`workflow_dispatch` / `schedule` 等触发的运行没有 status。
    /// 旧版 Gitea 没有这个接口（404）或令牌没有权限（403）时当作没有运行。
    public func commitStatus(owner: String, name: String, ref: String) async throws -> CommitStatusSummary? {
        let url = api.url(["repos", owner, name, "commits", ref, "statuses"], query: [
            URLQueryItem(name: "sort", value: "recentupdate"),
            URLQueryItem(name: "limit", value: "100"),
        ])
        let statuses = try await api.get([GiteaDTO.CommitStatus].self, url)
        if !statuses.isEmpty {
            let webURL = endpoint.webURL
            return CommitStatusSummary.combining(Self.latestStatusesByContext(statuses).map { $0.model(webURL: webURL) })
        }
        guard Self.looksLikeSHA(ref) else { return nil }
        let webURL = endpoint.webURL
        return CommitStatusSummary.combining(try await actionRuns(owner: owner, name: name, sha: ref).map { $0.model(webURL: webURL) })
    }

    /// 某个提交的 Actions 运行：同一个工作流文件只留最新一次（重跑会新开一条运行）。
    func actionRuns(owner: String, name: String, sha: String) async throws -> [GiteaDTO.ActionRun] {
        let url = api.url(["repos", owner, name, "actions", "runs"], query: [
            URLQueryItem(name: "head_sha", value: sha),
            URLQueryItem(name: "limit", value: "50"),
        ])
        let runs: [GiteaDTO.ActionRun]
        do {
            runs = try await api.get(GiteaDTO.ActionRuns.self, url).workflowRuns ?? []
        } catch let error as HostingError where error.reason == .notFound || error.reason == .permission {
            return []
        }
        let lowered = sha.lowercased()
        var latest: [String: GiteaDTO.ActionRun] = [:]
        var order: [String] = []
        // 服务端不认 head_sha 时会返回别的提交的运行，这里再按 sha 过滤一次。
        for run in runs where run.headSha.map({ $0.lowercased().hasPrefix(lowered) || lowered.hasPrefix($0.lowercased()) }) ?? false {
            let key = run.path ?? run.name ?? "#\(run.id ?? 0)"
            if let current = latest[key], (current.id ?? 0) >= (run.id ?? 0) { continue }
            if latest[key] == nil { order.append(key) }
            latest[key] = run
        }
        return order.compactMap { latest[$0] }
    }

    static func looksLikeSHA(_ ref: String) -> Bool {
        (7...64).contains(ref.count) && ref.allSatisfy(\.isHexDigit)
    }

    static func latestStatusesByContext(_ statuses: [GiteaDTO.CommitStatus]) -> [GiteaDTO.CommitStatus] {
        var latest: [String: GiteaDTO.CommitStatus] = [:]
        var order: [String] = []
        for status in statuses {
            let context = status.context ?? ""
            let key = context.isEmpty ? "#\(status.id ?? 0)" : context
            guard let current = latest[key] else {
                latest[key] = status
                order.append(key)
                continue
            }
            if isNewer(status, than: current) { latest[key] = status }
        }
        return order.compactMap { latest[$0] }
    }

    private static func isNewer(_ candidate: GiteaDTO.CommitStatus, than current: GiteaDTO.CommitStatus) -> Bool {
        if let candidateDate = JSONCoding.date(candidate.updatedAt ?? candidate.createdAt),
           let currentDate = JSONCoding.date(current.updatedAt ?? current.createdAt) {
            return candidateDate > currentDate
        }
        return (candidate.id ?? 0) > (current.id ?? 0)
    }

    // MARK: 翻页

    func fetchAll<T: Decodable>(
        _ type: T.Type,
        segments: [String],
        query: [URLQueryItem] = [],
        notFoundMeansEmpty: Bool = false
    ) async throws -> [T] {
        var all: [T] = []
        do {
            try await fetchPages(segments: segments, query: query) { body in
                let page = try JSONCoding.decode([T].self, from: body)
                all.append(contentsOf: page)
                return (page.count, true)
            }
        } catch HostingError.notFound where notFoundMeansEmpty {
            return all
        }
        return all
    }

    /// 逐页请求。`onPage` 返回（本页条数，是否继续）。
    ///
    /// 某页和上一页一字不差时停下、不交给 `onPage`：说明服务端没理会 `page`，再翻只会一直拿到同一份，
    /// 内存无限增长。
    func fetchPages(
        segments: [String],
        query: [URLQueryItem],
        onPage: (Data) throws -> (count: Int, keepGoing: Bool)
    ) async throws {
        var page = 1
        var fetched = 0
        var previousBody: Data?
        while true {
            let url = api.url(segments, query: query + [
                URLQueryItem(name: "page", value: String(page)),
                URLQueryItem(name: "limit", value: String(Self.pageSize)),
            ])
            let response = try await api.send("GET", url)
            guard response.body != previousBody else { return }
            previousBody = response.body
            let (count, keepGoing) = try onPage(response.body)
            fetched += count
            guard keepGoing, count > 0 else { return }
            if let total = response.header("x-total-count").flatMap(Int.init) {
                guard fetched < total else { return }
            } else {
                guard count >= Self.pageSize else { return }
            }
            page += 1
        }
    }
}
