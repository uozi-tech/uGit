import Foundation

// MARK: - 合并条件与自动合并（GraphQL）

extension GitHubClient {
    /// 一次 GraphQL 读审查结论、最新表态、head 提交上每项检查是否必需、自动合并。
    ///
    /// `isRequired` 按 PR 号判断（分支保护和规则集都算进去）；`reviewDecision` 只在分支要求审查时有值。
    public func pullRequestMergeRequirements(owner: String, name: String, pullRequest: HostingPullRequest) async throws -> PullRequestMergeRequirements {
        let number = pullRequest.number
        let query = """
        query($owner: String!, $name: String!) {
          repository(owner: $owner, name: $name) {
            pullRequest(number: \(number)) {
              reviewDecision
              viewerCanEnableAutoMerge
              autoMergeRequest { enabledAt mergeMethod enabledBy { login avatarUrl } }
              latestOpinionatedReviews(first: 100, writersOnly: true) {
                nodes { state author { login avatarUrl } }
              }
              commits(last: 1) {
                nodes { commit { statusCheckRollup { contexts(first: 100) { nodes {
                  __typename
                  ... on CheckRun { name status conclusion isRequired(pullRequestNumber: \(number)) }
                  ... on StatusContext { context state isRequired(pullRequestNumber: \(number)) }
                } } } } }
              }
            }
          }
        }
        """
        let pull = try await graphQLPullRequest(GitHubDTO.MergeInfoPullRequest.self, owner: owner, name: name, query: query)
        return pull.requirements
    }

    /// `enablePullRequestAutoMerge`：仓库要开「允许自动合并」，PR 还有没满足的条件（已经能合并时平台会拒绝）。
    /// 带上看到的 head：之后又推了提交时平台拒绝，不会自动合进没看过的改动。
    public func enableAutoMerge(owner: String, name: String, number: Int, _ request: MergePullRequestRequest) async throws -> AutoMergeOutcome {
        let id = try await pullRequestNodeID(owner: owner, name: name, number: number)
        var variables = ["id": id, "method": request.method.rawValue.uppercased()]
        if let sha = request.expectedHeadSHA { variables["oid"] = sha }
        let mutation = """
        mutation($id: ID!, $method: PullRequestMergeMethod!, $oid: GitObjectID) {
          enablePullRequestAutoMerge(input: { pullRequestId: $id, mergeMethod: $method, expectedHeadOid: $oid }) { clientMutationId }
        }
        """
        try await graphQLMutation(mutation, variables: variables)
        return .scheduled
    }

    public func disableAutoMerge(owner: String, name: String, number: Int) async throws {
        let id = try await pullRequestNodeID(owner: owner, name: name, number: number)
        let mutation = """
        mutation($id: ID!) {
          disablePullRequestAutoMerge(input: { pullRequestId: $id }) { clientMutationId }
        }
        """
        try await graphQLMutation(mutation, variables: ["id": id])
    }

    private func pullRequestNodeID(owner: String, name: String, number: Int) async throws -> String {
        let query = """
        query($owner: String!, $name: String!) {
          repository(owner: $owner, name: $name) { pullRequest(number: \(number)) { id } }
        }
        """
        return try await graphQLPullRequest(GitHubDTO.NodeID.self, owner: owner, name: name, query: query).id
    }

    private func graphQLPullRequest<T: Decodable & Sendable>(_ type: T.Type, owner: String, name: String, query: String) async throws -> T {
        let body = GitHubDTO.GraphQLRequest(query: query, variables: ["owner": owner, "name": name])
        let response = try await api.send("POST", endpoint.gitHubGraphQLURL, body: body)
        let decoded = try JSONCoding.decode(GitHubDTO.GraphQLResponse<GitHubDTO.PullRequestRepository<T>>.self, from: response.body)
        guard let pull = decoded.data?.repository?.pullRequest else {
            throw Self.graphQLError(decoded.errors ?? [])
        }
        return pull
    }

    /// 变更出错时 GraphQL 照样回 200：错误在 `errors` 里。权限 / 找不到 / 限流按原样分类，其余（「仓库没开自动合并」
    /// 「PR 已经能合并」之类）当作平台拒绝（422），原话带给用户。
    private func graphQLMutation(_ mutation: String, variables: [String: String]) async throws {
        let body = GitHubDTO.GraphQLRequest(query: mutation, variables: variables)
        let response = try await api.send("POST", endpoint.gitHubGraphQLURL, body: body)
        let decoded = try JSONCoding.decode(GitHubDTO.GraphQLResponse<GitHubDTO.Ignored>.self, from: response.body)
        guard let errors = decoded.errors, !errors.isEmpty else { return }
        switch errors.first?.type?.uppercased() {
        case "RATE_LIMITED", "NOT_FOUND", "FORBIDDEN": throw Self.graphQLError(errors)
        default: throw HostingError.http(status: 422, message: errors.first?.message)
        }
    }
}

extension GitHubDTO {
    struct PullRequestRepository<T: Decodable & Sendable>: Decodable, Sendable {
        struct Repository: Decodable, Sendable { var pullRequest: T? }
        var repository: Repository?
    }

    struct NodeID: Decodable, Sendable { var id: String }

    /// 什么都不读（变更只看有没有 `errors`）。
    struct Ignored: Decodable, Sendable {}

    struct GraphQLActor: Decodable, Sendable {
        var login: String?
        var avatarUrl: String?

        var model: HostingUser? {
            guard let login, !login.isEmpty else { return nil }
            return HostingUser(id: 0, login: login, avatarURL: JSONCoding.url(avatarUrl))
        }
    }

    struct MergeInfoPullRequest: Decodable, Sendable {
        struct AutoMergeRequest: Decodable, Sendable {
            var enabledAt: String?
            var mergeMethod: String?
            var enabledBy: GraphQLActor?
        }

        struct Review: Decodable, Sendable {
            var state: String?
            var author: GraphQLActor?
        }

        struct Nodes<Node: Decodable & Sendable>: Decodable, Sendable { var nodes: [Node?]? }

        /// `CheckRun`（`name` / `status` / `conclusion`）或 `StatusContext`（`context` / `state`）。
        struct Context: Decodable, Sendable {
            var __typename: String?
            var name: String?
            var status: String?
            var conclusion: String?
            var context: String?
            var state: String?
            var isRequired: Bool?

            var check: PullRequestMergeRequirements.RequiredCheck? {
                if __typename == "CheckRun", let name {
                    return .init(name: name, state: CommitStatusMapping.checkRunState(status: status ?? "", conclusion: conclusion))
                }
                if let context {
                    return .init(name: context, state: state.map(CommitStatusMapping.rollupState))
                }
                return nil
            }
        }

        struct Commit: Decodable, Sendable {
            struct Rollup: Decodable, Sendable { var contexts: Nodes<Context>? }
            struct Inner: Decodable, Sendable { var statusCheckRollup: Rollup? }
            var commit: Inner?
        }

        var reviewDecision: String?
        var viewerCanEnableAutoMerge: Bool?
        var autoMergeRequest: AutoMergeRequest?
        var latestOpinionatedReviews: Nodes<Review>?
        var commits: Nodes<Commit>?

        var requirements: PullRequestMergeRequirements {
            let reviews = (latestOpinionatedReviews?.nodes ?? []).compactMap { $0 }
            let contexts = (commits?.nodes ?? []).compactMap { $0?.commit?.statusCheckRollup?.contexts?.nodes }.flatMap { $0 }.compactMap { $0 }
            return PullRequestMergeRequirements(
                reviewDecision: reviewDecision.flatMap(Self.decision),
                approvals: reviews.filter { $0.state?.uppercased() == "APPROVED" }.compactMap { $0.author?.model },
                changesRequestedBy: reviews.filter { $0.state?.uppercased() == "CHANGES_REQUESTED" }.compactMap { $0.author?.model },
                requiredChecks: contexts.filter { $0.isRequired == true }.compactMap(\.check),
                autoMerge: autoMergeRequest.map {
                    .init(
                        method: $0.mergeMethod.flatMap { PullRequestMergeMethod(rawValue: $0.lowercased()) },
                        enabledBy: $0.enabledBy?.model,
                        enabledAt: JSONCoding.date($0.enabledAt)
                    )
                },
                viewerCanEnableAutoMerge: viewerCanEnableAutoMerge
            )
        }

        static func decision(_ raw: String) -> PullRequestMergeRequirements.ReviewDecision? {
            switch raw.uppercased() {
            case "APPROVED": .approved
            case "REVIEW_REQUIRED": .reviewRequired
            case "CHANGES_REQUESTED": .changesRequested
            default: nil
            }
        }
    }
}
