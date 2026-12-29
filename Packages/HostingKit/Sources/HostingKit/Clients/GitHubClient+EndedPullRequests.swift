import Foundation

// MARK: - 已合并 / 已关闭的 PR（GraphQL）

extension GitHubClient {
    static let endedPageSize = 30
    /// REST 那条路的游标前缀，后面是页码；没有前缀的是 GraphQL 的游标。
    private static let restCursorPrefix = "rest-page:"

    /// REST 的 `state=closed` 把已合并和已关闭混在一起，合并占多数的仓库要翻很多页才凑得出一屏已关闭的；
    /// GraphQL 能按 `MERGED` / `CLOSED` 直接查。
    ///
    /// 第一页的 GraphQL 用不了（旧版 Enterprise 缺字段、token 不支持）时改走 REST，之后的页沿用 REST 的游标。
    public func endedPullRequests(owner: String, name: String, state: EndedPullRequestState, after cursor: String?) async throws -> HostingPullRequestPage {
        if let cursor, cursor.hasPrefix(Self.restCursorPrefix) {
            return try await endedPullRequestsByREST(owner: owner, name: name, state: state, page: Int(cursor.dropFirst(Self.restCursorPrefix.count)) ?? 1)
        }
        do {
            return try await endedPullRequestsByGraphQL(owner: owner, name: name, state: state, after: cursor)
        } catch let error as HostingError where cursor == nil && Self.isGraphQLUnusable(error) {
            return try await endedPullRequestsByREST(owner: owner, name: name, state: state, page: 1)
        }
    }

    /// 是 GraphQL 本身用不了，而不是网络、登录、限流或组织策略的问题（那些换 REST 也一样）。
    private static func isGraphQLUnusable(_ error: HostingError) -> Bool {
        switch error {
        case .decoding, .forbidden: true
        default: false
        }
    }

    private func endedPullRequestsByGraphQL(owner: String, name: String, state: EndedPullRequestState, after cursor: String?) async throws -> HostingPullRequestPage {
        let states = switch state {
        case .merged: "MERGED"
        case .closed: "CLOSED"
        }
        let query = """
        query($owner: String!, $name: String!, $after: String) {
          repository(owner: $owner, name: $name) {
            pullRequests(states: \(states), first: \(Self.endedPageSize), after: $after, orderBy: { field: UPDATED_AT, direction: DESC }) {
              pageInfo { hasNextPage endCursor }
              nodes {
                number title body state isDraft url createdAt updatedAt mergedAt
                headRefName headRefOid baseRefName baseRefOid
                author { __typename login avatarUrl ... on User { databaseId } }
                headRepository {
                  name nameWithOwner url sshUrl isPrivate isFork isArchived
                  defaultBranchRef { name }
                  owner { __typename login avatarUrl }
                }
                reviewRequests(first: 20) { nodes { requestedReviewer { __typename ... on User { databaseId login avatarUrl } } } }
              }
            }
          }
        }
        """
        var variables = ["owner": owner, "name": name]
        if let cursor { variables["after"] = cursor }
        let response = try await api.send("POST", endpoint.gitHubGraphQLURL, body: GitHubDTO.GraphQLRequest(query: query, variables: variables))
        let decoded = try JSONCoding.decode(GitHubDTO.GraphQLResponse<GitHubDTO.EndedPullRequestsRepository>.self, from: response.body)
        guard let connection = decoded.data?.repository?.pullRequests else {
            throw Self.graphQLError(decoded.errors ?? [])
        }
        return HostingPullRequestPage(
            pullRequests: (connection.nodes ?? []).compactMap { $0?.model },
            nextCursor: connection.pageInfo.hasNextPage ? connection.pageInfo.endCursor : nil
        )
    }

    private func endedPullRequestsByREST(owner: String, name: String, state: EndedPullRequestState, page: Int) async throws -> HostingPullRequestPage {
        let limit = 100
        let list = try await closedPullRequests(owner: owner, name: name, page: page, limit: limit)
        return HostingPullRequestPage(
            pullRequests: list.filter { $0.state == state.pullRequestState },
            nextCursor: list.count >= limit ? "\(Self.restCursorPrefix)\(page + 1)" : nil
        )
    }
}

extension GitHubDTO {
    struct EndedPullRequestsRepository: Decodable, Sendable {
        struct Repository: Decodable, Sendable { var pullRequests: Connection? }
        struct Connection: Decodable, Sendable {
            var pageInfo: PageInfo
            var nodes: [GraphQLPullRequest?]?
        }
        struct PageInfo: Decodable, Sendable {
            var hasNextPage: Bool
            var endCursor: String?
        }
        var repository: Repository?
    }

    /// GraphQL 的 PR。`model` 与 REST 的 `PullRequest.model` 对齐。
    struct GraphQLPullRequest: Decodable, Sendable {
        struct Account: Decodable, Sendable {
            var __typename: String?
            var databaseId: Int64?
            var login: String?
            var avatarUrl: String?

            var model: HostingUser? {
                guard let login, !login.isEmpty else { return nil }
                let kind: HostingUser.Kind = switch __typename {
                case "Bot": .bot
                case "Organization": .organization
                default: .user
                }
                // REST 里机器人的 login 带 `[bot]` 后缀，GraphQL 不带。
                let suffix = kind == .bot && !login.hasSuffix("[bot]") ? "[bot]" : ""
                return HostingUser(id: databaseId ?? 0, login: login + suffix, avatarURL: JSONCoding.url(avatarUrl), kind: kind)
            }
        }

        struct HeadRepository: Decodable, Sendable {
            struct Branch: Decodable, Sendable { var name: String }
            var name: String
            var nameWithOwner: String
            var url: String?
            var sshUrl: String?
            var isPrivate: Bool?
            var isFork: Bool?
            var isArchived: Bool?
            var defaultBranchRef: Branch?
            var owner: Account?

            var model: HostingRepository? {
                guard let owner = owner?.model else { return nil }
                return HostingRepository(
                    owner: owner,
                    name: name,
                    fullName: nameWithOwner,
                    cloneURL: JSONCoding.url(url.map { $0 + ".git" }),
                    sshURL: sshUrl,
                    htmlURL: JSONCoding.url(url),
                    defaultBranch: defaultBranchRef?.name ?? "main",
                    isPrivate: isPrivate ?? false,
                    isFork: isFork ?? false,
                    isArchived: isArchived ?? false
                )
            }
        }

        struct ReviewRequests: Decodable, Sendable {
            struct Request: Decodable, Sendable { var requestedReviewer: Account? }
            var nodes: [Request?]?
        }

        var number: Int
        var title: String
        var body: String?
        var state: String
        var isDraft: Bool?
        var url: String?
        var createdAt: String?
        var updatedAt: String?
        var mergedAt: String?
        var headRefName: String
        var headRefOid: String
        var baseRefName: String
        var baseRefOid: String
        var author: Account?
        var headRepository: HeadRepository?
        var reviewRequests: ReviewRequests?

        var model: HostingPullRequest {
            let state: HostingPullRequest.State = switch self.state {
            case "MERGED": .merged
            case "CLOSED": .closed
            default: .open
            }
            return HostingPullRequest(
                number: number,
                title: title,
                body: body ?? "",
                state: state,
                isDraft: isDraft ?? false,
                author: author?.model,
                head: HostingPullRequestRef(ref: headRefName, sha: headRefOid, repository: headRepository?.model),
                base: HostingPullRequestRef(ref: baseRefName, sha: baseRefOid),
                htmlURL: JSONCoding.url(url),
                createdAt: JSONCoding.date(createdAt),
                updatedAt: JSONCoding.date(updatedAt),
                mergedAt: JSONCoding.date(mergedAt),
                // 团队评审人没有 login，`model` 为 nil（同 REST：团队不在 `requested_reviewers` 里）。
                requestedReviewers: (reviewRequests?.nodes ?? []).compactMap { $0?.requestedReviewer?.model }
            )
        }
    }
}
