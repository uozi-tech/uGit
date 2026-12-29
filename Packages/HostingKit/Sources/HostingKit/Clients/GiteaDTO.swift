import Foundation

// Gitea API v1 的响应 / 请求体，只声明用到的字段。

enum GiteaDTO {
    struct User: Decodable, Sendable {
        var id: Int64
        var login: String?
        /// 旧版 Gitea / 组织接口用 `username`。
        var username: String?
        var fullName: String?
        var avatarUrl: String?
        var htmlUrl: String?

        var loginName: String { login ?? username ?? "" }

        func model(kind: HostingUser.Kind = .user) -> HostingUser {
            let name = fullName?.trimmingCharacters(in: .whitespaces)
            return HostingUser(
                id: id,
                login: loginName,
                name: (name?.isEmpty ?? true) ? nil : name,
                avatarURL: JSONCoding.url(avatarUrl),
                htmlURL: JSONCoding.url(htmlUrl),
                kind: kind
            )
        }
    }

    struct Organization: Decodable, Sendable {
        var id: Int64
        var name: String?
        var username: String?
        var fullName: String?
        var avatarUrl: String?

        var model: HostingUser {
            HostingUser(
                id: id,
                login: username ?? name ?? "",
                name: fullName.flatMap { $0.isEmpty ? nil : $0 },
                avatarURL: JSONCoding.url(avatarUrl),
                kind: .organization
            )
        }
    }

    struct Email: Decodable, Sendable {
        var email: String
        var verified: Bool?
        var primary: Bool?

        /// Gitea 不返回 verified 时视为已验证（同 Electron 版）。
        var model: HostingEmail {
            HostingEmail(email: email, isVerified: verified ?? true, isPrimary: primary ?? false)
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
        var owner: User
        var isPrivate: Bool?
        var fork: Bool?
        var archived: Bool?
        var hasIssues: Bool?
        var htmlUrl: String?
        var cloneUrl: String?
        var sshUrl: String?
        var defaultBranch: String?
        var updatedAt: String?
        var permissions: Permissions?
        var parent: ParentRepository?
        /// 合并方式开关（`allow_rebase` 是「变基后快进」，对应 `Do: rebase`）与默认方式。
        var allowMergeCommits: Bool?
        var allowSquashMerge: Bool?
        var allowRebase: Bool?
        var defaultMergeStyle: String?

        enum CodingKeys: String, CodingKey {
            case name, fullName, owner, fork, archived, hasIssues, htmlUrl, cloneUrl, sshUrl
            case defaultBranch, updatedAt, permissions, parent
            case allowMergeCommits, allowSquashMerge, allowRebase, defaultMergeStyle
            case isPrivate = "private"
        }

        /// 开关一个都没返回（旧版）时不知道（nil）；仓库的默认方式排在最前。
        var mergeMethods: [PullRequestMergeMethod]? {
            guard allowMergeCommits != nil || allowSquashMerge != nil || allowRebase != nil else { return nil }
            var methods: [PullRequestMergeMethod] = []
            if allowMergeCommits ?? false { methods.append(.merge) }
            if allowSquashMerge ?? false { methods.append(.squash) }
            if allowRebase ?? false { methods.append(.rebase) }
            if let preferred = defaultMergeStyle.flatMap(PullRequestMergeMethod.init(rawValue:)),
               let index = methods.firstIndex(of: preferred) {
                methods.insert(methods.remove(at: index), at: 0)
            }
            return methods
        }

        var model: HostingRepository {
            HostingRepository(
                owner: owner.model(),
                name: name,
                fullName: fullName,
                cloneURL: JSONCoding.url(cloneUrl),
                sshURL: sshUrl,
                htmlURL: JSONCoding.url(htmlUrl),
                defaultBranch: defaultBranch.flatMap { $0.isEmpty ? nil : $0 } ?? "main",
                isPrivate: isPrivate ?? false,
                isFork: fork ?? false,
                isArchived: archived ?? false,
                hasIssues: hasIssues ?? true,
                pushedAt: JSONCoding.date(updatedAt),
                permissions: permissions.map {
                    HostingRepositoryPermissions(admin: $0.admin ?? false, push: $0.push ?? false, pull: $0.pull ?? true)
                },
                mergeMethods: mergeMethods,
                parent: parent?.value.model
            )
        }
    }

    final class ParentRepository: Decodable, Sendable {
        let value: Repository
        init(from decoder: any Decoder) throws { value = try Repository(from: decoder) }
    }

    struct SearchResults: Decodable, Sendable {
        var data: [Repository]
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
        var id: Int
        var number: Int?
        var index: Int?
        var title: String
        var body: String?
        var state: String
        var merged: Bool?
        var mergedAt: String?
        var draft: Bool?
        /// 没有冲突、能自动合并（标题带 `WIP:` 前缀的草稿为 false）；Gitea 的列表与详情接口都返回。
        var mergeable: Bool?
        var user: User?
        var head: PullRequestRef
        var base: PullRequestRef
        /// 分叉点。已结束的 PR 停在结束时的值，而 `base.sha` 一直是目标分支现在的 tip。
        var mergeBase: String?
        var htmlUrl: String?
        var createdAt: String?
        var updatedAt: String?
        /// Gitea 1.15+；旧版没有这个字段。名字是「被请求的人」，其实是「每个评审人最新一条审查」的人，审查过的也在里面。
        var requestedReviewers: [User]?

        var model: HostingPullRequest {
            let mergedDate = JSONCoding.date(mergedAt)
            let state: HostingPullRequest.State = if merged == true || mergedDate != nil {
                .merged
            } else if self.state == "closed" {
                .closed
            } else {
                .open
            }
            // 已结束的 PR 用分叉点当 base：目标分支现在的 tip 已经包含了这个 PR，拿它比较会得出「0 个提交」。
            var base = base.model
            if state != .open, let mergeBase, !mergeBase.isEmpty { base.sha = mergeBase }
            return HostingPullRequest(
                number: number ?? index ?? id,
                title: title,
                body: body ?? "",
                state: state,
                isDraft: draft ?? false,
                author: user?.model(),
                head: head.model,
                base: base,
                htmlURL: JSONCoding.url(htmlUrl),
                createdAt: JSONCoding.date(createdAt),
                updatedAt: JSONCoding.date(updatedAt),
                mergedAt: mergedDate,
                mergeability: state == .open ? mergeability : nil,
                requestedReviewers: (requestedReviewers ?? []).map { $0.model() }.filter { !$0.login.isEmpty },
                requestedReviewersMayIncludeReviewed: requestedReviewers?.isEmpty == false
            )
        }

        private var mergeability: HostingPullRequest.Mergeability? {
            if draft == true { return .draft }
            return mergeable.map { $0 ? .mergeable : .conflicting }
        }
    }

    /// 一个 git ref（`git/refs/{前缀}`）。
    struct GitRef: Decodable, Sendable {
        struct Object: Decodable, Sendable {
            var sha: String
        }

        var ref: String
        var object: Object
    }

    /// PR 下面的普通评论（`issues/{index}/comments`）。
    struct Comment: Decodable, Sendable {
        var id: Int64
        var body: String?
        var user: User?
        var htmlUrl: String?
        var createdAt: String?

        var model: HostingComment {
            HostingComment(
                id: "comment-\(id)",
                kind: .comment,
                author: user?.model(),
                body: body ?? "",
                createdAt: JSONCoding.date(createdAt),
                htmlURL: JSONCoding.url(htmlUrl)
            )
        }
    }

    /// 一次审查（`pulls/{index}/reviews`）。
    struct Review: Decodable, Sendable {
        var id: Int64
        var body: String?
        var user: User?
        var state: String?
        var dismissed: Bool?
        /// 审查人有权批准（在批准白名单里或有写权限）：只有官方审查算进分支保护的「需要几个批准」。
        var official: Bool?
        /// 审查之后又有新提交。
        var stale: Bool?
        var commentsCount: Int?
        var htmlUrl: String?
        var submittedAt: String?
        var updatedAt: String?

        /// `PENDING`（没提交）、`REQUEST_REVIEW`（请求审查）不算；没有正文的 `COMMENT` 不单独占一条。
        var model: HostingComment? {
            let text = (body ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let reviewState: HostingComment.ReviewState
            switch state?.uppercased() {
            case "APPROVED": reviewState = dismissed == true ? .dismissed : .approved
            case "REQUEST_CHANGES": reviewState = dismissed == true ? .dismissed : .changesRequested
            case "COMMENT":
                guard !text.isEmpty else { return nil }
                reviewState = .commented
            default: return nil
            }
            return HostingComment(
                id: "review-\(id)",
                kind: .review(reviewState),
                author: user?.model(),
                body: text,
                createdAt: JSONCoding.date(submittedAt),
                htmlURL: JSONCoding.url(htmlUrl)
            )
        }
    }

    /// 代码行上的审查评论（`pulls/{index}/reviews/{id}/comments`）。`position` 是新文件里的行号，0 表示没有。
    struct ReviewComment: Decodable, Sendable {
        var id: Int64
        var body: String?
        var user: User?
        var path: String?
        var position: Int?
        var originalPosition: Int?
        var htmlUrl: String?
        var createdAt: String?

        var model: HostingComment {
            let line = [position, originalPosition].compactMap { $0 }.first { $0 > 0 }
            return HostingComment(
                id: "review-comment-\(id)",
                kind: .reviewComment(path: path ?? "", line: line),
                author: user?.model(),
                body: body ?? "",
                createdAt: JSONCoding.date(createdAt),
                htmlURL: JSONCoding.url(htmlUrl)
            )
        }
    }

    struct CommitStatus: Decodable, Sendable {
        var id: Int64?
        var context: String?
        /// 新版字段名是 `status`，旧版是 `state`。
        var status: String?
        var state: String?
        var description: String?
        var targetUrl: String?
        var createdAt: String?
        var updatedAt: String?

        var rawState: String { status ?? state ?? "failure" }

        /// `webURL`：实例的网页根。Gitea Actions 写的 `target_url` 是站内相对路径，要按它补全。
        func model(webURL: URL) -> CommitCheck {
            CommitCheck(
                source: .status,
                name: context ?? "",
                state: CommitStatusMapping.statusState(rawState),
                rawState: rawState,
                description: description ?? "",
                targetURL: JSONCoding.url(targetUrl, relativeTo: webURL)
            )
        }
    }

    /// `actions/runs` 的返回（Gitea 1.24+，字段同 GitHub 的 workflow run）。
    struct ActionRuns: Decodable, Sendable {
        var workflowRuns: [ActionRun]?
    }

    struct ActionRun: Decodable, Sendable {
        var id: Int64?
        var name: String?
        var displayTitle: String?
        /// 工作流文件，例如 `ci.yml@refs/heads/main`。
        var path: String?
        var event: String?
        var status: String?
        var conclusion: String?
        var headSha: String?
        var htmlUrl: String?
        var startedAt: String?
        var completedAt: String?

        /// 工作流名：`name`，没有时用工作流文件名（去掉 `@ref`）。
        var workflowName: String {
            if let name, !name.isEmpty { return name }
            let file = path?.split(separator: "@").first.map(String.init) ?? ""
            return file.split(separator: "/").last.map(String.init) ?? displayTitle ?? ""
        }

        func model(webURL: URL) -> CommitCheck {
            let status = status ?? "completed"
            return CommitCheck(
                source: .checkRun,
                name: workflowName,
                state: CommitStatusMapping.checkRunState(status: status, conclusion: conclusion),
                rawState: conclusion ?? status,
                description: event.map { "on: \($0)" } ?? "",
                targetURL: JSONCoding.url(htmlUrl, relativeTo: webURL),
                appName: "Gitea Actions",
                startedAt: JSONCoding.date(startedAt),
                completedAt: JSONCoding.date(completedAt)
            )
        }
    }

    // MARK: 请求体

    struct CreatePullRequestBody: Encodable, Sendable {
        var base: String
        var head: String
        var title: String
        var body: String
    }

    struct CreateRepositoryBody: Encodable, Sendable {
        var name: String
        var description: String
        var `private`: Bool
    }

    struct EmptyBody: Encodable, Sendable {}

    /// `POST` / `DELETE pulls/{index}/requested_reviewers`（只动个人评审人，不碰团队）。
    struct RequestedReviewersBody: Encodable, Sendable {
        var reviewers: [String]
    }

    struct CommentBody: Encodable, Sendable {
        var body: String
    }

    /// `POST pulls/{index}/merge`。Gitea 的表单字段名是 `Do`（大写），不能走 snake_case 转换。
    struct MergeBody: VerbatimKeyEncodable, Sendable {
        var style: String
        var headCommitID: String?
        /// true：条件还没满足时安排自动合并（201），已满足则直接合并（200）。
        var mergeWhenChecksSucceed: Bool?

        enum CodingKeys: String, CodingKey {
            case style = "Do"
            case headCommitID = "head_commit_id"
            case mergeWhenChecksSucceed = "merge_when_checks_succeed"
        }
    }

    /// `GET branches/{name}`：分支保护里「当前账号视角」的那部分，有读权限就能看。
    struct Branch: Decodable, Sendable {
        var name: String?
        var protected: Bool?
        var requiredApprovals: Int?
        var enableStatusCheck: Bool?
        var statusCheckContexts: [String]?
        var userCanMerge: Bool?
    }

    /// 时间线里的一条（只读认自动合并要的字段）。
    struct TimelineEvent: Decodable, Sendable {
        var type: String?
        var user: User?
        var createdAt: String?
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
