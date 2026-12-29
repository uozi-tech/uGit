import Foundation

public struct PullRequestTarget: Sendable, Codable, Equatable {
    public var origin: String
    public var repository: String
    public var repoId: Int
    public var number: Int
    public var headSha: String
    public var actorId: Int
    public var actor: String
}

public struct PullRequestDetail: Sendable, Encodable {
    public struct Check: Sendable, Encodable {
        public var name: String
        /// passing / pending / failing / skipped。
        public var status: String
        public var url: String
        /// GitHub Actions 的运行号、任务号，GitLab 的任务号；从链接里认出来的，没有时为空。
        public var runId: String
        public var jobId: String
    }

    public var target: PullRequestTarget
    public var body: String
    public var canMerge = false
    public var canReview = false
    public var checks = "unknown"
    public var review = "unknown"
    public var state: String
    public var draft: Bool
    public var checkRuns: [Check] = []
    public var canRequestChanges = false
    public var canClose = false
    public var mergeMethods: [String]
    public var mergeMethod = ""
    /// mergeable / conflicting / unknown。
    public var mergeable = "unknown"
    public var autoMergeEnabled = false
    public var canAutoMerge = false
    public var canMarkReady = false
    public var headBranch: String
    public var baseBranch: String

    var pipelineID = 0

    enum CodingKeys: String, CodingKey {
        case target, body, canMerge, canReview, checks, review, state, draft, checkRuns, canRequestChanges, canClose, mergeMethods, mergeMethod
        case mergeable, autoMergeEnabled, canAutoMerge, canMarkReady, headBranch, baseBranch
    }
}

extension [PullRequestDetail.Check] {
    mutating func append(name: String, status: String, url: String, jobId: Int = 0) {
        guard count < 200 else { return }
        let url = url.webLink
        var ids = CheckLink.gitHub(url)
        if ids.job.isEmpty { ids.job = CheckLink.gitLabJob(url) }
        if ids.job.isEmpty, jobId > 0 { ids.job = String(jobId) }
        append(PullRequestDetail.Check(name: name.trimmed.isEmpty ? "check" : name.trimmed, status: status, url: url, runId: ids.run, jobId: ids.job))
    }
}

public struct PullRequestPatch: Sendable, Encodable {
    public var text: String
    public var more: Bool
}

public struct PullRequestEvent: Sendable, Encodable {
    public var kind: String
    public var author: String
    public var body: String
    public var state = ""
    public var createdAt: String
    public var url = ""
}

extension PullRequestWorkbench {
    public func detail(number: Int, preferredMergeMethod: String) async throws -> PullRequestDetail {
        var detail = try await inspect(number)
        let store = Detail(detail)
        await limited { await addStatus(to: store) }
        detail = await store.detail
        detail.canRequestChanges = detail.canRequestChanges && detail.canReview
        detail.mergeMethod = PullRequestMergeChoice.pick(detail.mergeMethods, preferred: preferredMergeMethod)
        return detail
    }

    private actor Detail {
        var detail: PullRequestDetail
        init(_ detail: PullRequestDetail) { self.detail = detail }
        func update(_ change: @Sendable (inout PullRequestDetail) -> Void) { change(&detail) }
    }

    /// 读仓库、PR 和当前账号，算出能做什么。写操作前也用它核对目标没有变。
    func inspect(_ number: Int) async throws -> PullRequestDetail {
        guard number > 0 else { throw PullRequestFailure("Invalid pull request number") }
        let repo = try await get(repository)
        let pull = try await get(pullPath(number))
        // 没登录也能看；身份接口用不了时只是不能操作。
        let actor = isAuthenticated ? ((try? await get("/user")) ?? JSON(nil)) : JSON(nil)

        let isGitLab = host == .gitlab
        // 平台没说的合并方式当作可用。
        func methods(_ flags: [(String, String)]) -> [String] { flags.filter { repo[$0.1].optionalBool ?? true }.map(\.0) }
        let mergeMethods: [String] = switch host {
        case .github: methods([("squash", "allow_squash_merge"), ("merge", "allow_merge_commit"), ("rebase", "allow_rebase_merge")])
        case .gitea: methods([("squash", "allow_squash_merge"), ("merge", "allow_merge_commits"), ("rebase", "allow_rebase")])
        case .gitlab:
            switch repo["squash_option"].string {
            case "always": ["squash"]
            case "never": ["merge"]
            default: ["merge", "squash"]
            }
        }
        var detail = PullRequestDetail(
            target: PullRequestTarget(
                origin: base, repository: "\(owner)/\(name)", repoId: repo["id"].int, number: number,
                headSha: isGitLab ? pull["sha"].string : pull["head"]["sha"].string,
                actorId: actor["id"].int, actor: actor[isGitLab ? "username" : "login"].string
            ),
            body: pull[isGitLab ? "description" : "body"].string,
            state: isGitLab ? Self.mergeRequestState(pull) : Self.state(pull),
            draft: pull["draft"].bool || (isGitLab && pull["work_in_progress"].bool) || (host == .gitea && pull["title"].string.isGiteaDraftTitle),
            mergeMethods: mergeMethods,
            headBranch: (isGitLab ? pull["source_branch"] : pull["head"]["ref"]).string.trimmed,
            baseBranch: (isGitLab ? pull["target_branch"] : pull["base"]["ref"]).string.trimmed
        )
        switch host {
        case .gitlab:
            detail.mergeable = Self.gitLabMergeable(pull)
            detail.autoMergeEnabled = pull["merge_when_pipeline_succeeds"].bool || pull["auto_merge_enabled"].bool
        case .gitea, .github:
            if host == .github { detail.autoMergeEnabled = !pull["auto_merge"].isNull }
            if host == .github, pull["mergeable_state"].string.lowercased() == "dirty" {
                detail.mergeable = "conflicting"
            } else if let mergeable = pull["mergeable"].optionalBool {
                detail.mergeable = mergeable ? "mergeable" : "conflicting"
            }
        }
        if isGitLab, !pull["head_pipeline"].isNull {
            detail.pipelineID = pull["head_pipeline"]["id"].int
            detail.checks = CheckRules.gitLabPipeline(pull["head_pipeline"]["status"].string)
        }
        guard pull[isGitLab ? "iid" : "number"].int == number, detail.target.repoId > 0 else {
            throw PullRequestFailure("Remote pull request identity mismatch")
        }
        let author = pull[isGitLab ? "author" : "user"]["id"].int
        let writable = isGitLab ? pull["user"]["can_merge"].bool : repo["permissions"]["push"].bool
        let target = detail.target
        guard target.actorId > 0, !target.actor.isEmpty, target.headSha.isGitCommit, detail.state == "open" else { return detail }
        detail.canReview = author != 0 && author != target.actorId
        detail.canRequestChanges = detail.canReview && !isGitLab
        detail.canMerge = !detail.draft && writable && !mergeMethods.isEmpty
        detail.canClose = writable || (author != 0 && author == target.actorId)
        detail.canMarkReady = detail.draft && detail.canClose
        detail.canAutoMerge = !detail.draft && writable && host != .gitea
        return detail
    }

    static func gitLabMergeable(_ pull: JSON) -> String {
        let detailed = pull["detailed_merge_status"].string.trimmed.lowercased(), legacy = pull["merge_status"].string.trimmed.lowercased()
        if pull["has_conflicts"].bool || detailed == "conflict" || legacy == "cannot_be_merged" { return "conflicting" }
        return detailed == "mergeable" || legacy == "can_be_merged" ? "mergeable" : "unknown"
    }

    private func addStatus(to store: Detail) async {
        let detail = await store.detail
        let (number, sha) = (detail.target.number, detail.target.headSha)
        switch host {
        case .github:
            if isAuthenticated, let (runs, pull) = try? await gitHubChecks(number) {
                let review = CheckRules.gitHubReview(pull["reviewDecision"]), mergeable = Self.gitHubMergeable(pull), auto = !pull["autoMergeRequest"].isNull
                await store.update {
                    ($0.checkRuns, $0.checks, $0.review, $0.autoMergeEnabled) = (runs.runs, runs.summary, review, auto)
                    if mergeable != "unknown" { $0.mergeable = mergeable }
                }
            } else if !sha.isEmpty, let runs = try? await gitHubRESTChecks(sha) {
                await store.update { ($0.checkRuns, $0.checks) = (runs, CheckRules.summary(runs)) }
            }
        case .gitea:
            if !sha.isEmpty, let checks = try? await giteaChecks(sha) {
                await store.update { ($0.checkRuns, $0.checks) = (checks.runs, checks.summary) }
            }
            if let review = try? await giteaReviewDecision(number) { await store.update { $0.review = review } }
        case .gitlab:
            if detail.pipelineID > 0, let jobs = try? await get("\(repository)/pipelines/\(detail.pipelineID)/jobs?per_page=100") {
                var runs: [PullRequestDetail.Check] = []
                for job in jobs.array {
                    let stage = job["stage"].string
                    runs.append(name: (stage.isEmpty ? "" : "\(stage) / ") + job["name"].string,
                                status: CheckRules.gitLabJob(job["status"].string), url: job["web_url"].string, jobId: job["id"].int)
                }
                await store.update { [runs] in $0.checkRuns = runs }
            }
            guard let approvals = try? await get("\(pullPath(number))/approvals") else { return }
            let approved = approvals["approved"].bool, left = approvals["approvals_left"].optionalInt
            let canApprove = approvals["user_can_approve"].optionalBool ?? true
            await store.update {
                if approved { $0.review = "approved" } else if let left { $0.review = left > 0 ? "review_required" : "none" }
                $0.canReview = $0.canReview && canApprove
            }
        }
    }

    private func gitHubChecks(_ number: Int) async throws -> ((runs: [PullRequestDetail.Check], summary: String), JSON) {
        let (items, pull) = try await gitHubCheckItems(number)
        var runs: [PullRequestDetail.Check] = []
        // 明细最多留 200 条，结论要看全部。
        var states: Set<String> = []
        for item in items {
            let state = CheckRules.run(status: item["status"].string, conclusion: item["conclusion"].string, state: item["state"].string)
            states.insert(state)
            runs.append(name: item["name"].string.isEmpty ? item["context"].string : item["name"].string, status: state,
                        url: item["detailsUrl"].string.isEmpty ? item["targetUrl"].string : item["detailsUrl"].string)
        }
        let summary = states.isEmpty ? "none" : states.contains("failing") ? "failing" : states.contains("pending") ? "pending" : "passing"
        return ((runs, summary), pull)
    }

    static func gitHubMergeable(_ pull: JSON) -> String {
        switch pull["mergeable"].string {
        case "MERGEABLE": "mergeable"
        case "CONFLICTING": "conflicting"
        default: "unknown"
        }
    }

    /// 最新提交的全部检查，和带评审结论、能否合并的 PR；检查多时翻页。
    func gitHubCheckItems(_ number: Int) async throws -> (items: [JSON], pull: JSON) {
        var items: [JSON] = []
        var cursor: Any = NSNull()
        var pull = JSON(nil)
        for _ in 0..<10 {
            pull = try await graphQL("""
            query($owner:String!,$name:String!,$number:Int!,$cursor:String){repository(owner:$owner,name:$name){pullRequest(number:$number){\
            number reviewDecision mergeable autoMergeRequest{mergeMethod} commits(last:1){nodes{commit{statusCheckRollup{contexts(first:100,after:$cursor){pageInfo{hasNextPage endCursor} nodes{\
            ...on CheckRun{name status conclusion detailsUrl} ...on StatusContext{context state targetUrl}}}}}}}}}}
            """, ["owner": owner, "name": name, "number": number, "cursor": cursor])["repository"]["pullRequest"]
            guard pull["number"].int == number else { throw PullRequestFailure("Pull request not found in GraphQL response") }
            let contexts = pull["commits"]["nodes"].array.first?["commit"]["statusCheckRollup"]["contexts"] ?? JSON(nil)
            items += contexts["nodes"].array
            guard contexts["pageInfo"]["hasNextPage"].bool, !contexts["pageInfo"]["endCursor"].string.isEmpty else { break }
            cursor = contexts["pageInfo"]["endCursor"].string
        }
        return (items, pull)
    }

    private func gitHubRESTChecks(_ sha: String) async throws -> [PullRequestDetail.Check] {
        let commit = "\(repository)/commits/\(sha.pathEscaped)"
        var runs: [PullRequestDetail.Check] = []
        for run in try await get("\(commit)/check-runs?per_page=100")["check_runs"].array {
            runs.append(name: run["name"].string, status: CheckRules.run(status: run["status"].string, conclusion: run["conclusion"].string, state: ""),
                        url: run["details_url"].string.isEmpty ? run["html_url"].string : run["details_url"].string)
        }
        for status in (try? await get("\(commit)/status"))?["statuses"].array ?? [] {
            runs.append(name: status["context"].string, status: CheckRules.run(status: "", conclusion: "", state: status["state"].string),
                        url: status["target_url"].string)
        }
        return runs
    }

    // MARK: 差异与时间线

    /// 一页差异。Gitea 一次给出整个补丁，另外两家每页 20 个文件。
    public func diff(number: Int, page: Int) async throws -> PullRequestPatch {
        guard number > 0, page > 0 else { throw PullRequestFailure("Invalid pull request or page") }
        if host == .gitea {
            return PullRequestPatch(text: String(decoding: try await request("GET", pullPath(number) + ".diff"), as: UTF8.self), more: false)
        }
        let isGitLab = host == .gitlab
        let files = try await get("\(pullPath(number))/\(isGitLab ? "diffs" : "files")?per_page=20&page=\(page)").array
        return PullRequestPatch(
            text: files.map { "\($0[isGitLab ? "new_path" : "filename"].string)\n\($0[isGitLab ? "diff" : "patch"].string)\n" }.joined(),
            more: files.count == 20
        )
    }

    /// 评论和评审，从旧到新，最多 200 条。
    public func timeline(number: Int) async throws -> [PullRequestEvent] {
        guard number > 0 else { throw PullRequestFailure("Invalid pull request number") }
        var events: [PullRequestEvent] = []
        if host == .gitlab {
            for note in try await get("\(pullPath(number))/notes?sort=desc&order_by=created_at&per_page=\(Self.timelinePage)").array {
                let body = note["body"].string
                let approval = note["system"].bool && body.hasPrefix("approved this merge request")
                events.append(PullRequestEvent(kind: approval ? "review" : note["system"].bool ? "event" : "comment", author: note["author"].handle,
                                               body: body.eventBody, state: approval ? "approved" : "", createdAt: note["created_at"].string))
            }
            return Self.sorted(events)
        }
        for comment in try await get("\(repository)/issues/\(number)/comments?per_page=\(Self.timelinePage)&limit=\(Self.timelinePage)").array {
            events.append(PullRequestEvent(kind: "comment", author: comment["user"].handle, body: comment["body"].string.eventBody,
                                           createdAt: comment["created_at"].string, url: comment["html_url"].string.webLink))
        }
        for review in try await get("\(pullPath(number))/reviews?per_page=\(Self.timelinePage)&limit=\(Self.timelinePage)").array {
            var state: String
            switch review["state"].string.uppercased() {
            case "APPROVED": state = "approved"
            case "CHANGES_REQUESTED", "REQUEST_CHANGES": state = "changes_requested"
            case "COMMENTED", "COMMENT": state = "commented"
            case "DISMISSED": state = "dismissed"
            default: continue
            }
            if review["dismissed"].bool { state = "dismissed" }
            let body = review["body"].string
            if state == "commented", body.trimmed.isEmpty { continue }
            events.append(PullRequestEvent(kind: "review", author: review["user"].handle, body: body.eventBody, state: state,
                                           createdAt: review["submitted_at"].string, url: review["html_url"].string.webLink))
        }
        return Self.sorted(events)
    }

    private static func sorted(_ events: [PullRequestEvent]) -> [PullRequestEvent] {
        events.enumerated().map { (time: JSONCoding.date($0.element.createdAt) ?? .distantPast, order: $0.offset, event: $0.element) }
            .sorted { ($0.time, $0.order) < ($1.time, $1.order) }
            .map(\.event).suffix(200)
    }
}
