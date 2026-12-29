import Foundation

// MARK: - 合并条件与自动合并

extension GiteaClient {
    /// 目标分支（`branches/{name}`）+ 审查（`pulls/{n}/reviews`）+ head 提交的检查 + 时间线（`issues/{n}/timeline`），
    /// 四个请求并发。分支读不到（权限、旧版）时当作不知道保护规则；审查、时间线读不到时当作没有。
    /// 要重新登录、限流照常抛。
    public func pullRequestMergeRequirements(owner: String, name: String, pullRequest: HostingPullRequest) async throws -> PullRequestMergeRequirements {
        let number = String(pullRequest.number)
        // 分支名里的 `/` 按路径段原样发：Gitea 的路由是 `branches/*`，转义成 %2F 反而找不到。
        let branchURL = api.url(["repos", owner, name, "branches"] + pullRequest.base.ref.split(separator: "/").map(String.init))
        async let branch = capture { try await api.get(GiteaDTO.Branch.self, branchURL) }
        async let reviews = capture { try await fetchAll(GiteaDTO.Review.self, segments: ["repos", owner, name, "pulls", number, "reviews"]) }
        async let timeline = capture { try await fetchAll(GiteaDTO.TimelineEvent.self, segments: ["repos", owner, name, "issues", number, "timeline"]) }
        async let checks = capture { try await commitStatus(owner: owner, name: name, ref: pullRequest.head.sha) }

        return Self.mergeRequirements(
            branch: try optionalValue(await branch),
            reviews: try optionalPart(await reviews),
            timeline: try optionalPart(await timeline),
            checks: try optionalValue(await checks) ?? nil
        )
    }

    /// 合并接口带 `merge_when_checks_succeed`：条件没满足时 Gitea 安排自动合并、回 201；都满足了就直接合并、回 200。
    public func enableAutoMerge(owner: String, name: String, number: Int, _ request: MergePullRequestRequest) async throws -> AutoMergeOutcome {
        let body = GiteaDTO.MergeBody(style: request.method.rawValue, headCommitID: request.expectedHeadSHA, mergeWhenChecksSucceed: true)
        let response = try await api.send("POST", api.url(["repos", owner, name, "pulls", String(number), "merge"]), body: body)
        return response.statusCode == 201 ? .scheduled : .merged
    }

    /// `DELETE pulls/{n}/merge`：取消安排好的自动合并。
    public func disableAutoMerge(owner: String, name: String, number: Int) async throws {
        try await api.send("DELETE", api.url(["repos", owner, name, "pulls", String(number), "merge"]))
    }

    /// 纯函数，便于单测。
    ///
    /// - 审查：每人只看最后一次表态（批准 / 请求修改）；批准只数 `official`、没被驳回的（Gitea 的分支保护就这么数）。
    ///   分支要求批准时给出 `reviewDecision`；「请求修改」拦不拦合并取决于分支的「被拒绝的审查阻止合并」，
    ///   那个开关只有管理员读得到，所以这里只列出人，不当作拦截。
    /// - 检查：分支开了状态检查时，每个必需的 context（glob）至少要有一条匹配的检查，匹配到的都要通过；
    ///   一条都没匹配到记为「还没上报」。
    /// - 自动合并：时间线里最后一条「安排 / 取消自动合并」。
    static func mergeRequirements(
        branch: GiteaDTO.Branch?,
        reviews: [GiteaDTO.Review],
        timeline: [GiteaDTO.TimelineEvent],
        checks: CommitStatusSummary?
    ) -> PullRequestMergeRequirements {
        var latest: [String: GiteaDTO.Review] = [:]
        var order: [String] = []
        for review in reviews.sorted(by: { $0.id < $1.id }) {
            let state = review.state?.uppercased()
            guard state == "APPROVED" || state == "REQUEST_CHANGES", review.dismissed != true,
                  let login = review.user?.loginName, !login.isEmpty else { continue }
            if latest[login] == nil { order.append(login) }
            latest[login] = review
        }
        let opinions = order.compactMap { latest[$0] }.filter { $0.official != false }
        let approvals = opinions.filter { $0.state?.uppercased() == "APPROVED" }.compactMap { $0.user?.model() }
        let changesRequested = opinions.filter { $0.state?.uppercased() == "REQUEST_CHANGES" }.compactMap { $0.user?.model() }

        let protected = branch?.protected == true
        let required = protected ? (branch?.requiredApprovals ?? 0) : 0
        let decision: PullRequestMergeRequirements.ReviewDecision? = required > 0
            ? (approvals.count >= required ? .approved : .reviewRequired)
            : nil

        var requiredChecks: [PullRequestMergeRequirements.RequiredCheck] = []
        if protected, branch?.enableStatusCheck == true {
            let reported = checks?.checks ?? []
            for pattern in branch?.statusCheckContexts ?? [] where !pattern.isEmpty {
                let matched = reported.filter { PullRequestMergeRequirements.matches(pattern: pattern, context: $0.name) }
                if matched.isEmpty {
                    requiredChecks.append(.init(name: pattern, state: nil))
                } else {
                    requiredChecks += matched.map { .init(name: $0.name, state: $0.state) }
                }
            }
        }

        let autoMergeEvent = timeline.last { $0.type == "pull_scheduled_merge" || $0.type == "pull_cancel_scheduled_merge" }
        let autoMerge = autoMergeEvent.flatMap { event in
            event.type == "pull_scheduled_merge"
                ? PullRequestMergeRequirements.AutoMerge(enabledBy: event.user?.model(), enabledAt: JSONCoding.date(event.createdAt))
                : nil
        }

        return PullRequestMergeRequirements(
            reviewDecision: decision,
            requiredApprovals: required > 0 ? required : nil,
            approvals: approvals,
            changesRequestedBy: changesRequested,
            requiredChecks: requiredChecks,
            viewerCanMerge: branch?.userCanMerge,
            autoMerge: autoMerge
        )
    }
}

/// 单个值版的 `optionalPart`：读不到当作不知道（nil），只有取消、要重新登录、限流照常抛。
func optionalValue<T>(_ result: Result<T, any Error>) throws -> T? {
    switch result {
    case let .success(value):
        return value
    case let .failure(error):
        if error is CancellationError { throw error }
        if let hosting = error as? HostingError, hosting.reason == .authentication || hosting.reason == .rateLimited {
            throw hosting
        }
        return nil
    }
}
