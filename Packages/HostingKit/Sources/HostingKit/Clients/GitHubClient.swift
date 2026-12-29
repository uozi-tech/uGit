import Foundation

/// GitHub.com / GitHub Enterprise 的 REST v3 客户端。
///
/// - 认证：`Authorization: Bearer <token>`（OAuth token 与 PAT 都适用）。
/// - 翻页：跟随 `Link: <…>; rel="next"`，只跟随与 API 同源的链接；列表默认 `per_page=100`。
public struct GitHubClient: HostingClient {
    public let endpoint: HostingEndpoint
    let api: APIRequester

    /// `tokenSource`：会过期的 OAuth token 的续期器；给了就每次请求前向它取 token，`token` 只作初值。
    public init(endpoint: HostingEndpoint, token: String, configuration: HostingClientConfiguration, tokenSource: (any HostingTokenSource)? = nil) {
        self.endpoint = endpoint
        self.api = APIRequester(
            baseURL: endpoint.apiURL,
            token: token,
            scheme: .bearer,
            accept: "application/vnd.github+json",
            configuration: configuration,
            tokenSource: tokenSource
        )
    }

    // MARK: 账号

    public func authenticatedAccount() async throws -> HostingAccount {
        let user = try await api.get(GitHubDTO.User.self, api.url(["user"]))
        let emails = await (try? api.get([GitHubDTO.Email].self, api.url(["user", "emails"]))) ?? []
        return HostingAccount(
            endpoint: endpoint,
            login: user.login,
            id: user.id,
            name: user.name,
            avatarURL: JSONCoding.url(user.avatarUrl),
            emails: emails.map(\.model),
            token: api.token
        )
    }

    public func user(login: String) async throws -> HostingUser? {
        do {
            return try await api.get(GitHubDTO.User.self, api.url(["users", login])).model
        } catch HostingError.notFound {
            return nil
        }
    }

    public func organizations() async throws -> [HostingUser] {
        try await fetchAll(GitHubDTO.User.self, api.url(["user", "orgs"], query: [perPage(100)]))
            .map { var org = $0.model; org.kind = .organization; return org }
    }

    // MARK: 仓库

    public func userRepositories() -> AsyncThrowingStream<[HostingRepository], any Error> {
        let url = api.url(["user", "repos"], query: [perPage(100)])
        return pagedStream { yield in
            try await fetchPages(GitHubDTO.Repository.self, from: url) { page in
                yield(page.compactMap(\.model))
                return true
            }
        }
    }

    public func repository(owner: String, name: String) async throws -> HostingRepository {
        try await repositoryModel(api.get(GitHubDTO.Repository.self, api.url(["repos", owner, name])))
    }

    public func fork(owner: String, name: String) async throws -> HostingRepository {
        let response = try await api.send("POST", api.url(["repos", owner, name, "forks"]))
        return try repositoryModel(JSONCoding.decode(GitHubDTO.Repository.self, from: response.body))
    }

    public func createRepository(_ request: CreateRepositoryRequest) async throws -> HostingRepository {
        let path = request.organization.map { ["orgs", $0, "repos"] } ?? ["user", "repos"]
        let body = GitHubDTO.CreateRepositoryBody(name: request.name, description: request.description, private: request.isPrivate)
        let response = try await api.send("POST", api.url(path), body: body)
        return try repositoryModel(JSONCoding.decode(GitHubDTO.Repository.self, from: response.body))
    }

    private func repositoryModel(_ dto: GitHubDTO.Repository) throws -> HostingRepository {
        guard let model = dto.model else { throw HostingError.decoding("repository owner is null") }
        return model
    }

    // MARK: PR

    public func openPullRequests(owner: String, name: String) async throws -> [HostingPullRequest] {
        let url = api.url(["repos", owner, name, "pulls"], query: [URLQueryItem(name: "state", value: "open"), perPage(100)])
        return try await fetchAll(GitHubDTO.PullRequest.self, url).map(\.model)
    }

    public func closedPullRequests(owner: String, name: String, page: Int, limit: Int) async throws -> [HostingPullRequest] {
        let url = api.url(["repos", owner, name, "pulls"], query: [
            URLQueryItem(name: "state", value: "closed"),
            URLQueryItem(name: "sort", value: "updated"),
            URLQueryItem(name: "direction", value: "desc"),
            perPage(min(max(limit, 1), 100)),
            URLQueryItem(name: "page", value: String(max(page, 1))),
        ])
        return try await api.get([GitHubDTO.PullRequest].self, url).map(\.model)
    }

    /// GitHub 的 pulls 接口不支持 `since`，所以按更新时间倒序拉，直到某页最后一条早于 `since`。
    /// 页大小从 10 起步、按 `nextPageURLWithIncreasingSize` 翻倍到 100（同 GitHub Desktop），
    /// 更新少时省流量，更新多时请求数也不多。
    public func pullRequests(owner: String, name: String, updatedSince since: Date, maxResults: Int) async throws -> [HostingPullRequest] {
        let url = api.url(["repos", owner, name, "pulls"], query: [
            URLQueryItem(name: "state", value: "all"),
            URLQueryItem(name: "sort", value: "updated"),
            URLQueryItem(name: "direction", value: "desc"),
            perPage(10),
        ])
        var collected: [HostingPullRequest] = []
        try await fetchPages(GitHubDTO.PullRequest.self, from: url, nextPage: Self.nextPageURLWithIncreasingSize) { page in
            collected.append(contentsOf: page.map(\.model))
            if collected.count >= maxResults {
                throw HostingError.tooManyResults(limit: maxResults)
            }
            guard let last = collected.last?.updatedAt else { return false }
            return last > since
        }
        return collected.filter { ($0.updatedAt ?? .distantPast) >= since }
    }

    public func pullRequest(owner: String, name: String, number: Int) async throws -> HostingPullRequest {
        try await api.get(GitHubDTO.PullRequest.self, api.url(["repos", owner, name, "pulls", String(number)])).model
    }

    public func createPullRequest(owner: String, name: String, _ request: CreatePullRequestRequest) async throws -> HostingPullRequest {
        let body = GitHubDTO.CreatePullRequestBody(
            title: request.title,
            head: request.head,
            base: request.base,
            body: request.body,
            draft: request.isDraft
        )
        let response = try await api.send("POST", api.url(["repos", owner, name, "pulls"]), body: body)
        return try JSONCoding.decode(GitHubDTO.PullRequest.self, from: response.body).model
    }

    // MARK: PR 对话与合并

    /// 三个接口并发：普通评论（`issues/{n}/comments`）、审查（`pulls/{n}/reviews`）、行内审查评论（`pulls/{n}/comments`）。
    /// 普通评论失败就抛；后两个失败时不出现在对话里（401 / 限流照抛，那是整个账号的问题）。
    public func pullRequestComments(owner: String, name: String, number: Int) async throws -> [HostingComment] {
        let pull = ["repos", owner, name, "pulls", String(number)]
        let reviewsURL = api.url(pull + ["reviews"], query: [perPage(100)])
        let reviewCommentsURL = api.url(pull + ["comments"], query: [perPage(100)])
        async let commentsResult = capture { try await issueComments(owner: owner, name: name, number: number) }
        async let reviewsResult = capture { try await fetchAll(GitHubDTO.Review.self, reviewsURL) }
        async let reviewCommentsResult = capture { try await fetchAll(GitHubDTO.ReviewComment.self, reviewCommentsURL) }
        let (comments, reviews, reviewComments) = await (commentsResult, reviewsResult, reviewCommentsResult)

        var all = try comments.get()
        all += try optionalPart(reviews).compactMap(\.model)
        all += try optionalPart(reviewComments).map(\.model)
        return HostingComment.chronological(all)
    }


    public func mergePullRequest(owner: String, name: String, number: Int, _ request: MergePullRequestRequest) async throws {
        let body = GitHubDTO.MergeBody(mergeMethod: request.method.rawValue, sha: request.expectedHeadSHA)
        try await api.send("PUT", api.url(["repos", owner, name, "pulls", String(number), "merge"]), body: body)
    }

    public func setPullRequestOpen(owner: String, name: String, number: Int, isOpen: Bool) async throws -> HostingPullRequest {
        let body = GitHubDTO.PullRequestStateBody(state: isOpen ? "open" : "closed")
        let response = try await api.send("PATCH", api.url(["repos", owner, name, "pulls", String(number)]), body: body)
        return try JSONCoding.decode(GitHubDTO.PullRequest.self, from: response.body).model
    }

    public func updatePullRequest(owner: String, name: String, number: Int, _ request: UpdatePullRequestRequest) async throws -> HostingPullRequest {
        let body = GitHubDTO.UpdatePullRequestBody(title: request.title, body: request.body)
        let response = try await api.send("PATCH", api.url(["repos", owner, name, "pulls", String(number)]), body: body)
        return try JSONCoding.decode(GitHubDTO.PullRequest.self, from: response.body).model
    }

    // MARK: 评审人

    /// `collaborators` 要对仓库有 push 权限才能列；403 / 404 时退回 `assignees`（同样是有写权限的人，只读即可列）。
    public func reviewerCandidates(owner: String, name: String) async throws -> [HostingUser] {
        let collaborators = api.url(["repos", owner, name, "collaborators"], query: [perPage(100)])
        do {
            return try await fetchAll(GitHubDTO.User.self, collaborators).map(\.model)
        } catch let error as HostingError where error.reason == .permission || error.reason == .notFound {
            let assignees = api.url(["repos", owner, name, "assignees"], query: [perPage(100)])
            return try await fetchAll(GitHubDTO.User.self, assignees).map(\.model)
        }
    }

    public func updateRequestedReviewers(owner: String, name: String, number: Int, adding: [String], removing: [String]) async throws -> HostingPullRequest {
        let url = api.url(["repos", owner, name, "pulls", String(number), "requested_reviewers"])
        var latest: HostingPullRequest?
        if !removing.isEmpty {
            let response = try await api.send("DELETE", url, body: GitHubDTO.RequestedReviewersBody(reviewers: removing))
            latest = try? JSONCoding.decode(GitHubDTO.PullRequest.self, from: response.body).model
        }
        if !adding.isEmpty {
            let response = try await api.send("POST", url, body: GitHubDTO.RequestedReviewersBody(reviewers: adding))
            latest = try? JSONCoding.decode(GitHubDTO.PullRequest.self, from: response.body).model
        }
        if let latest { return latest }
        return try await pullRequest(owner: owner, name: name, number: number)
    }

    // MARK: CI 状态

    /// 合并旧式 commit status（`/status`，GitHub 已按 context 去重）与 check runs（`/check-runs`）。
    ///
    /// 两个接口并发请求，各取第一页 100 条（同 Electron 版）。只有一边失败时用另一边的结果
    /// （例如 token 没有 checks 权限）；两边都失败、或任一边是 401 / 限流时抛错。
    public func commitStatus(owner: String, name: String, ref: String) async throws -> CommitStatusSummary? {
        let statusURL = api.url(["repos", owner, name, "commits", ref, "status"], query: [perPage(100)])
        let checkRunsURL = api.url(["repos", owner, name, "commits", ref, "check-runs"], query: [perPage(100)])
        async let statusResult = capture { try await api.get(GitHubDTO.CombinedStatus.self, statusURL) }
        async let checkRunsResult = capture { try await api.get(GitHubDTO.CheckRuns.self, checkRunsURL) }
        let (statuses, checkRuns) = await (statusResult, checkRunsResult)

        for case let .failure(error) in [statuses.map { _ in () }, checkRuns.map { _ in () }] {
            if error is CancellationError { throw error }
            if let hosting = error as? HostingError, hosting.reason == .authentication || hosting.reason == .rateLimited {
                throw hosting
            }
        }
        if case let .failure(error) = statuses, case .failure = checkRuns { throw error }

        var checks: [CommitCheck] = []
        if case let .success(combined) = statuses {
            checks += combined.statuses.map(\.model)
        }
        if case let .success(runs) = checkRuns {
            checks += Self.latestCheckRuns(runs.checkRuns).map(\.model)
        }
        return CommitStatusSummary.combining(checks)
    }

    /// 一次 GraphQL 查一批提交的总结论（`statusCheckRollup.state`），不取每项检查：列表图标只要结论，
    /// 带上明细时一屏 25 个提交 × 几十项检查，响应又大又慢。明细在打开 CI 面板时用 `commitStatus` 单独查。
    ///
    /// 只有完整 sha 走 GraphQL（`object(oid:)` 要求完整对象 id），其余 ref 逐个走 REST（带明细）。
    /// GraphQL 整体不可用（旧版 Enterprise、token 不支持 GraphQL 等）时退回逐个 REST；
    /// 401 / 限流 / 取消照常交给调用方（每个 sha 同一个错误）。
    public func commitStatuses(owner: String, name: String, refs: [String]) async -> [String: CommitStatusResult] {
        var seen: Set<String> = []
        let unique = refs.filter { seen.insert($0).inserted }
        let oids = unique.filter(Self.isObjectID)
        let others = unique.filter { !Self.isObjectID($0) }
        let rest: @Sendable (String) async throws -> CommitStatusSummary? = { [self] ref in
            try await commitStatus(owner: owner, name: name, ref: ref)
        }

        var results = await CommitStatusBatch.fanOut(others, fetch: rest)
        for chunk in stride(from: 0, to: oids.count, by: Self.graphQLBatchSize).map({ Array(oids[$0..<min($0 + Self.graphQLBatchSize, oids.count)]) }) {
            do {
                let states = try await rollupStates(owner: owner, name: name, oids: chunk)
                for oid in chunk { results[oid] = .success(states[oid].map(CommitStatusSummary.stateOnly)) }
            } catch {
                // 组织的策略挡住了：逐个 REST 也一样被挡，不再发一批注定失败的请求。
                if error is CancellationError || (error as? HostingError).map(Self.stopsRESTFallback) == true {
                    for oid in chunk { results[oid] = .failure(error) }
                } else {
                    results.merge(await CommitStatusBatch.fanOut(chunk, fetch: rest)) { _, new in new }
                }
            }
        }
        return results
    }

    /// GraphQL 失败后不退回逐个 REST 的错误：要重新登录、限流、组织的策略不放行。
    static func stopsRESTFallback(_ error: HostingError) -> Bool {
        if case .organizationRestricted = error { return true }
        return error.reason == .authentication || error.reason == .rateLimited
    }

    /// 一个 GraphQL 请求里放多少个提交。
    static let graphQLBatchSize = 50

    static func isObjectID(_ ref: String) -> Bool {
        (ref.count == 40 || ref.count == 64) && ref.allSatisfy(\.isHexDigit)
    }

    /// 每个 oid 的总结论；没有任何检查、或查不到的提交不在结果里（当作没有检查）。
    func rollupStates(owner: String, name: String, oids: [String]) async throws -> [String: CommitCheckState] {
        guard !oids.isEmpty else { return [:] }
        let fields = oids.enumerated().map { index, oid in
            "c\(index): object(oid: \"\(oid)\") { ... on Commit { statusCheckRollup { state } } }"
        }.joined(separator: "\n")
        let query = """
        query($owner: String!, $name: String!) {
          repository(owner: $owner, name: $name) {
        \(fields)
          }
        }
        """
        let body = GitHubDTO.GraphQLRequest(query: query, variables: ["owner": owner, "name": name])
        let response = try await api.send("POST", endpoint.gitHubGraphQLURL, body: body)
        let decoded = try JSONCoding.decode(GitHubDTO.GraphQLResponse<GitHubDTO.RollupRepository>.self, from: response.body)
        guard let repository = decoded.data?.repository else {
            throw Self.graphQLError(decoded.errors ?? [])
        }
        var result: [String: CommitCheckState] = [:]
        for (index, oid) in oids.enumerated() {
            guard let commit = repository.commits["c\(index)"], let state = commit?.statusCheckRollup?.state else { continue }
            result[oid] = CommitStatusMapping.rollupState(state)
        }
        return result
    }

    static func graphQLError(_ errors: [GitHubDTO.GraphQLError]) -> HostingError {
        let message = errors.first?.message
        switch errors.first?.type?.uppercased() {
        case "RATE_LIMITED": return .rateLimited(resetAt: nil)
        case "NOT_FOUND": return .notFound
        case "FORBIDDEN":
            let samlFailure = errors.first?.extensions?.samlFailure == true
            if let restriction = OrganizationAccessRestriction.detect(message: message, samlFailure: samlFailure) {
                return .organizationRestricted(restriction)
            }
            return .forbidden(message: message)
        default: return .decoding(message ?? "GraphQL 响应缺少 data")
        }
    }

    /// 同名 check run 只保留最新一次（check suite id 最大，其次 run id 最大）。
    /// push 触发与 pull_request 触发的同名 run 来源不同，分开保留（同 GitHub Desktop 的意图）。
    static func latestCheckRuns(_ runs: [GitHubDTO.CheckRun]) -> [GitHubDTO.CheckRun] {
        var latest: [String: GitHubDTO.CheckRun] = [:]
        var order: [String] = []
        for run in runs {
            let key = run.name + ((run.pullRequests?.isEmpty ?? true) ? "#push" : "#pr")
            guard let current = latest[key] else {
                latest[key] = run
                order.append(key)
                continue
            }
            let currentRank = (current.checkSuite?.id ?? 0, current.id)
            let candidateRank = (run.checkSuite?.id ?? 0, run.id)
            if candidateRank > currentRank { latest[key] = run }
        }
        return order.compactMap { latest[$0] }
    }

    // MARK: 翻页

    func perPage(_ size: Int) -> URLQueryItem {
        URLQueryItem(name: "per_page", value: String(size))
    }

    func fetchAll<T: Decodable>(_ type: T.Type, _ url: URL) async throws -> [T] {
        var all: [T] = []
        try await fetchPages(type, from: url) { page in
            all.append(contentsOf: page)
            return true
        }
        return all
    }

    /// 逐页拉取。`onPage` 返回 false 时停止。
    func fetchPages<T: Decodable>(
        _ type: T.Type,
        from firstURL: URL,
        nextPage: (URL) -> URL = { $0 },
        onPage: ([T]) throws -> Bool
    ) async throws {
        var next: URL? = firstURL
        while let url = next {
            let response = try await api.send("GET", url)
            let page = try JSONCoding.decode([T].self, from: response.body)
            guard try onPage(page) else { return }
            next = LinkHeader.next(in: response.header("link"))
                .flatMap { api.isSameOrigin($0) ? nextPage($0) : nil }
        }
    }

    /// GitHub Desktop 的页大小爬升：下一页链接里的 `per_page` 能翻倍（≤100）且已取条数恰好是新页大小的整数倍时，
    /// 改写成更大的页。例如 10 条/页取完第 1 页后，下一页变成 `per_page=20&page=1`……
    /// 实际是把「已取条数」对齐到新的页边界，所以不会漏也不会重。
    static func nextPageURLWithIncreasingSize(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              var items = components.queryItems,
              let sizeIndex = items.firstIndex(where: { $0.name == "per_page" }),
              let pageIndex = items.firstIndex(where: { $0.name == "page" }),
              let pageSize = items[sizeIndex].value.flatMap(Int.init), pageSize > 0,
              let pageNumber = items[pageIndex].value.flatMap(Int.init), pageNumber > 0 else {
            return url
        }
        let received = (pageNumber - 1) * pageSize
        let nextSize = min(100, pageSize * 2)
        guard nextSize != pageSize, received % nextSize == 0 else { return url }
        items[sizeIndex].value = String(nextSize)
        items[pageIndex].value = String(received / nextSize + 1)
        components.queryItems = items
        return components.url ?? url
    }
}

/// 对话里可有可无的那部分：读不到就当没有；取消、401、限流照抛。
func optionalPart<T>(_ result: Result<[T], any Error>) throws -> [T] {
    switch result {
    case let .success(values):
        return values
    case let .failure(error):
        if error is CancellationError { throw error }
        if let hosting = error as? HostingError, hosting.reason == .authentication || hosting.reason == .rateLimited {
            throw hosting
        }
        return []
    }
}

func capture<T: Sendable>(_ operation: @Sendable () async throws -> T) async -> Result<T, any Error> {
    do {
        return .success(try await operation())
    } catch {
        return .failure(error)
    }
}
