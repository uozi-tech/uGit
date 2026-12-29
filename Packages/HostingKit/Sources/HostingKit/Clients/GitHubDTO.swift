import Foundation

// GitHub REST v3 的响应 / 请求体，只声明用到的字段。key 由 JSONDecoder 的 snake_case 策略转换。

enum GitHubDTO {
    struct User: Decodable, Sendable {
        var id: Int64
        var login: String
        var name: String?
        var avatarUrl: String?
        var htmlUrl: String?
        var type: String?

        var model: HostingUser {
            let kind: HostingUser.Kind = switch type?.lowercased() {
            case "organization": .organization
            case "bot": .bot
            default: .user
            }
            return HostingUser(
                id: id,
                login: login,
                name: name,
                avatarURL: JSONCoding.url(avatarUrl),
                htmlURL: JSONCoding.url(htmlUrl),
                kind: kind
            )
        }
    }

    struct Email: Decodable, Sendable {
        var email: String
        var verified: Bool?
        var primary: Bool?
        var visibility: String?

        var model: HostingEmail {
            HostingEmail(
                email: email,
                isVerified: verified ?? false,
                isPrimary: primary ?? false,
                visibility: visibility.flatMap(HostingEmail.Visibility.init(rawValue:))
            )
        }
    }

    struct Permissions: Decodable, Sendable {
        var admin: Bool?
        var push: Bool?
        var pull: Bool?
    }

    struct Repository: Decodable, Sendable {
        var name: String
        var fullName: String?
        /// 极少数情况下（用户被删、仓库还在，GHES 上较常见）owner 为 null，列表里要过滤掉。
        var owner: User?
        var isPrivate: Bool?
        var fork: Bool?
        var archived: Bool?
        var hasIssues: Bool?
        var htmlUrl: String?
        var cloneUrl: String?
        var sshUrl: String?
        var defaultBranch: String?
        var pushedAt: String?
        var updatedAt: String?
        var permissions: Permissions?
        var parent: ParentRepository?
        /// 三个合并方式开关，只有详情接口、且有推送权限时才返回。
        var allowMergeCommit: Bool?
        var allowSquashMerge: Bool?
        var allowRebaseMerge: Bool?

        enum CodingKeys: String, CodingKey {
            case name, fullName, owner, fork, archived, hasIssues, htmlUrl, cloneUrl, sshUrl
            case defaultBranch, pushedAt, updatedAt, permissions, parent
            case allowMergeCommit, allowSquashMerge, allowRebaseMerge
            case isPrivate = "private"
        }

        /// 三个开关一个都没返回时不知道（nil）；返回了就按开关列出。
        var mergeMethods: [PullRequestMergeMethod]? {
            guard allowMergeCommit != nil || allowSquashMerge != nil || allowRebaseMerge != nil else { return nil }
            var methods: [PullRequestMergeMethod] = []
            if allowMergeCommit ?? false { methods.append(.merge) }
            if allowSquashMerge ?? false { methods.append(.squash) }
            if allowRebaseMerge ?? false { methods.append(.rebase) }
            return methods
        }

        var model: HostingRepository? {
            guard let owner else { return nil }
            return HostingRepository(
                owner: owner.model,
                name: name,
                fullName: fullName,
                cloneURL: JSONCoding.url(cloneUrl),
                sshURL: sshUrl,
                htmlURL: JSONCoding.url(htmlUrl),
                defaultBranch: defaultBranch ?? "main",
                isPrivate: isPrivate ?? false,
                isFork: fork ?? false,
                isArchived: archived ?? false,
                hasIssues: hasIssues ?? true,
                pushedAt: JSONCoding.date(pushedAt) ?? JSONCoding.date(updatedAt),
                permissions: permissions.map {
                    HostingRepositoryPermissions(admin: $0.admin ?? false, push: $0.push ?? false, pull: $0.pull ?? true)
                },
                mergeMethods: mergeMethods,
                parent: parent?.value.model
            )
        }
    }

    /// 打断 `Repository` 的递归定义。
    final class ParentRepository: Decodable, Sendable {
        let value: Repository
        init(from decoder: any Decoder) throws { value = try Repository(from: decoder) }
    }

    struct PullRequestRef: Decodable, Sendable {
        var ref: String
        var sha: String
        var repo: Repository?

        var model: HostingPullRequestRef {
            HostingPullRequestRef(ref: ref, sha: sha, repository: repo?.model)
        }
    }

    struct PullRequest: Decodable, Sendable {
        var number: Int
        var title: String
        var body: String?
        var state: String
        var draft: Bool?
        var user: User?
        var head: PullRequestRef
        var base: PullRequestRef
        var htmlUrl: String?
        var createdAt: String?
        var updatedAt: String?
        var mergedAt: String?
        /// 只有单个 PR 的详情接口返回；GitHub 还在后台算时 `mergeable` 为 null、`mergeable_state` 为 `unknown`。
        var mergeable: Bool?
        var mergeableState: String?
        var requestedReviewers: [User]?

        /// `mergeable_state`：`clean` / `has_hooks` 能合并，`unstable` 能合并但有检查没过，`dirty` 有冲突，
        /// `blocked` 分支保护不满足，`behind` 落后于目标分支，`draft` 草稿，`unknown` 还在算。
        /// 两个字段都没有（列表接口）时为 nil。
        var mergeability: HostingPullRequest.Mergeability? {
            switch mergeableState?.lowercased() {
            case "clean", "has_hooks": return .mergeable
            case "unstable": return .unstable
            case "dirty": return .conflicting
            case "blocked": return .blocked
            case "behind": return .behind
            case "draft": return .draft
            case "unknown": return mergeable == false ? .conflicting : .unknown
            default: break
            }
            guard let mergeable else { return mergeableState == nil ? nil : .unknown }
            return mergeable ? .mergeable : .conflicting
        }

        var model: HostingPullRequest {
            let merged = JSONCoding.date(mergedAt)
            let state: HostingPullRequest.State = if merged != nil {
                .merged
            } else if self.state == "closed" {
                .closed
            } else {
                .open
            }
            return HostingPullRequest(
                number: number,
                title: title,
                body: body ?? "",
                state: state,
                isDraft: draft ?? false,
                author: user?.model,
                head: head.model,
                base: base.model,
                htmlURL: JSONCoding.url(htmlUrl),
                createdAt: JSONCoding.date(createdAt),
                updatedAt: JSONCoding.date(updatedAt),
                mergedAt: merged,
                mergeability: state == .open ? mergeability : nil,
                requestedReviewers: (requestedReviewers ?? []).map(\.model)
            )
        }
    }

    /// PR 下面的普通评论（`issues/{n}/comments`）。
    struct IssueComment: Decodable, Sendable {
        var id: Int64
        var body: String?
        var user: User?
        var htmlUrl: String?
        var createdAt: String?

        var model: HostingComment {
            HostingComment(
                id: "comment-\(id)",
                kind: .comment,
                author: user?.model,
                body: body ?? "",
                createdAt: JSONCoding.date(createdAt),
                htmlURL: JSONCoding.url(htmlUrl)
            )
        }
    }

    /// 一次审查（`pulls/{n}/reviews`）。
    struct Review: Decodable, Sendable {
        var id: Int64
        var body: String?
        var user: User?
        var state: String?
        var htmlUrl: String?
        var submittedAt: String?

        /// 还没提交的（`PENDING`）不算；只留了行内评论、自己没有正文的 `COMMENTED` 也不单独占一条。
        var model: HostingComment? {
            let text = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let reviewState: HostingComment.ReviewState
            switch state?.uppercased() {
            case "APPROVED": reviewState = .approved
            case "CHANGES_REQUESTED": reviewState = .changesRequested
            case "DISMISSED": reviewState = .dismissed
            case "COMMENTED":
                guard !text.isEmpty else { return nil }
                reviewState = .commented
            default: return nil
            }
            return HostingComment(
                id: "review-\(id)",
                kind: .review(reviewState),
                author: user?.model,
                body: text,
                createdAt: JSONCoding.date(submittedAt),
                htmlURL: JSONCoding.url(htmlUrl)
            )
        }
    }

    /// 代码行上的审查评论（`pulls/{n}/comments`）。
    struct ReviewComment: Decodable, Sendable {
        var id: Int64
        var body: String?
        var user: User?
        var path: String?
        var line: Int?
        var originalLine: Int?
        var htmlUrl: String?
        var createdAt: String?

        var model: HostingComment {
            HostingComment(
                id: "review-comment-\(id)",
                kind: .reviewComment(path: path ?? "", line: line ?? originalLine),
                author: user?.model,
                body: body ?? "",
                createdAt: JSONCoding.date(createdAt),
                htmlURL: JSONCoding.url(htmlUrl)
            )
        }
    }

    struct CombinedStatus: Decodable, Sendable {
        var state: String?
        var statuses: [Status]
    }

    struct Status: Decodable, Sendable {
        var id: Int64?
        var context: String?
        var state: String
        var description: String?
        var targetUrl: String?

        var model: CommitCheck {
            CommitCheck(
                source: .status,
                name: context ?? "",
                state: CommitStatusMapping.statusState(state),
                rawState: state,
                description: description ?? "",
                targetURL: JSONCoding.url(targetUrl)
            )
        }
    }

    struct CheckRuns: Decodable, Sendable {
        var totalCount: Int?
        var checkRuns: [CheckRun]
    }

    struct CheckRun: Decodable, Sendable {
        struct App: Decodable, Sendable { var name: String? }
        struct Suite: Decodable, Sendable { var id: Int64 }
        struct Output: Decodable, Sendable { var title: String? }
        struct PullRequestLink: Decodable, Sendable { var number: Int? }

        var id: Int64
        var name: String
        var status: String
        var conclusion: String?
        var htmlUrl: String?
        var detailsUrl: String?
        var startedAt: String?
        var completedAt: String?
        var output: Output?
        var app: App?
        var checkSuite: Suite?
        var pullRequests: [PullRequestLink]?

        var model: CommitCheck {
            CommitCheck(
                source: .checkRun,
                name: name,
                state: CommitStatusMapping.checkRunState(status: status, conclusion: conclusion),
                rawState: conclusion ?? status,
                description: output?.title ?? "",
                targetURL: JSONCoding.url(htmlUrl) ?? JSONCoding.url(detailsUrl),
                appName: app?.name,
                startedAt: JSONCoding.date(startedAt),
                completedAt: JSONCoding.date(completedAt)
            )
        }
    }

    // MARK: GraphQL（CI 批量查询）

    /// 变量名是 GraphQL 的，按原样发出。
    struct GraphQLRequest: VerbatimKeyEncodable, Sendable {
        var query: String
        var variables: [String: String]
    }

    struct GraphQLResponse<T: Decodable & Sendable>: Decodable, Sendable {
        var data: T?
        var errors: [GraphQLError]?
    }

    struct GraphQLError: Decodable, Sendable {
        var type: String?
        var message: String?
        var extensions: Extensions?

        /// 只读认组织策略要用的字段（`saml_failure`）；其余字段忽略。
        struct Extensions: Decodable, Sendable {
            var samlFailure: Bool?
        }
    }

    struct RollupRepository: Decodable, Sendable {
        var repository: Repository?

        /// 别名 `c0`、`c1`……到提交；查不到的提交是 null。
        struct Repository: Decodable, Sendable {
            var commits: [String: RollupCommit?]
            init(from decoder: any Decoder) throws {
                commits = try decoder.singleValueContainer().decode([String: RollupCommit?].self)
            }
        }
    }

    struct RollupCommit: Decodable, Sendable {
        struct Rollup: Decodable, Sendable { var state: String }
        var statusCheckRollup: Rollup?
    }

    // MARK: 请求体

    struct CreatePullRequestBody: Encodable, Sendable {
        var title: String
        var head: String
        var base: String
        var body: String
        var draft: Bool
    }

    struct CreateRepositoryBody: Encodable, Sendable {
        var name: String
        var description: String
        var `private`: Bool
    }

    struct CommentBody: Encodable, Sendable {
        var body: String
    }

    /// `POST` / `DELETE pulls/{n}/requested_reviewers`（只动个人评审人，不碰团队）。
    struct RequestedReviewersBody: Encodable, Sendable {
        var reviewers: [String]
    }

    /// `PUT pulls/{n}/merge`；`sha` 给了且不是当前 head 时平台返回 409。
    struct MergeBody: Encodable, Sendable {
        var mergeMethod: String
        var sha: String?
    }

    struct PullRequestStateBody: Encodable, Sendable {
        var state: String
    }

    /// `PATCH pulls/{n}` 改标题 / 正文；nil 的字段不编码（合成的 `Encodable` 对可选值用 `encodeIfPresent`）。
    struct UpdatePullRequestBody: Encodable, Sendable {
        var title: String?
        var body: String?
    }
}
