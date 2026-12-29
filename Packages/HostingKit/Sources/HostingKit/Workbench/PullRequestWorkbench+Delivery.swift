import Foundation

// 从 tolo（Apache-2.0，codehost_gitea.go、codehost_gitlab.go）移植：按分支找 PR，创建、合并、自动合并、草稿转正。
// GitHub 的在 PullRequestWorkbench+GitHubDelivery.swift。

public struct PullRequestDelivery: Sendable, Encodable {
    public struct FailedCheck: Sendable, Encodable {
        public var name: String
        public var status = "completed"
        public var conclusion: String
        public var detailsUrl: String
    }

    public var provider: String
    public var number: Int
    public var url: String
    public var title: String
    /// open / draft / merged / closed。
    public var state: String
    /// mergeable / conflicting / unknown。
    public var mergeable = "unknown"
    public var checksStatus: String
    public var checksPassed = 0
    public var checksTotal = 0
    public var failedChecks: [FailedCheck] = []
    public var reviewDecision: String
    public var autoMergeEnabled = false
    public var autoMergeMethod = ""
    public var updatedAt: String

    var isOngoing: Bool { state == "open" || state == "draft" }

    mutating func settleChecks(pending: Int) {
        checksStatus = !failedChecks.isEmpty ? "failing" : pending > 0 ? "pending" : "passing"
    }
}

public struct PullRequestCreation: Sendable, Decodable {
    public var base: String
    public var head: String
    public var title: String
    public var body: String
    public var draft: Bool
    public var autoMerge: Bool
    public var mergeMethod: String
}

public struct PullRequestCreated: Sendable, Encodable {
    public var pullRequest: PullRequestDelivery
    /// PR 有了，但自动合并没打开。
    public var warning: String?
}

/// 这个分支没有 PR。
public struct PullRequestMissing: Error, Sendable, Equatable {
    public var message: String
}

extension PullRequestWorkbench {
    private var label: String { host == .gitlab ? "GitLab" : "Gitea" }

    /// 和 PR 面板不同，失败时带上平台的原话。
    @discardableResult
    private func deliver(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> JSON {
        let data = try body.map { try JSONSerialization.data(withJSONObject: $0, options: [.sortedKeys]) }
        let reply = try await transport.send(PullRequestCall(method: method, url: base + path, body: data, cache: nil))
        guard (200..<300).contains(reply.status) else {
            throw PullRequestFailure("\(label) API error (\(reply.status)): \(reason(reply.body))")
        }
        let text = String(decoding: reply.body, as: UTF8.self).trimmed
        return text.isEmpty ? JSON(nil) : try JSON(data: reply.body)
    }

    private func reason(_ body: Data) -> String {
        let text = String(decoding: body, as: UTF8.self).trimmed
        guard let message = (try? JSON(data: body))?["message"] else { return text }
        if !message.string.trimmed.isEmpty { return message.string.trimmed }
        // GitLab 有时给一组。
        let parts = host == .gitlab ? message.array.map(\.string.trimmed).filter { !$0.isEmpty } : []
        return parts.isEmpty ? text : parts.joined(separator: "; ")
    }

    // MARK: 查

    /// 分支对应的 PR：开着的优先，否则最近更新的一个；没有时为 `nil`。
    public func delivery(branch: String) async throws -> PullRequestDelivery? {
        if host == .github { return try await gitHubDelivery(branch: branch) }
        guard var pull = try await find(branch) else { return nil }
        if host == .gitlab, let detail = try? await deliver("GET", pullPath(pull["iid"].int)), detail["iid"].int == pull["iid"].int { pull = detail }
        return await status(of: pull)
    }

    private func find(_ branch: String) async throws -> JSON? {
        let branch = branch.trimmed
        guard !branch.isEmpty else { return nil }
        let isGitLab = host == .gitlab
        let query = isGitLab
            ? "/merge_requests?state=all&order_by=updated_at&sort=desc&per_page=20&source_branch=\(branch.queryEscaped)"
            : "/pulls?state=all&sort=recentupdate&limit=50"
        let matches = try await deliver("GET", repository + query).array.filter {
            (isGitLab ? $0["source_branch"] : $0["head"]["ref"]).string.trimmed == branch
        }
        return matches.first { $0["state"].string.lowercased() == (isGitLab ? "opened" : "open") } ?? matches.first
    }

    private func number(_ number: Int, branch: String) async throws -> Int {
        if number > 0 { return number }
        let found = try await find(branch)?[host == .gitlab ? "iid" : "number"].int ?? 0
        guard found > 0 else { throw PullRequestMissing(message: "\(host == .gitlab ? "Merge" : "Pull") request not found for branch") }
        return found
    }

    private func status(of pull: JSON) async -> PullRequestDelivery {
        host == .gitlab ? await gitLabStatus(pull) : await giteaStatus(pull)
    }

    private func giteaStatus(_ pull: JSON) async -> PullRequestDelivery {
        let title = pull["title"].string.trimmed
        var result = PullRequestDelivery(
            provider: host.rawValue, number: pull["number"].int, url: pull["html_url"].string.trimmed, title: title,
            state: pull["merged"].bool ? "merged" : pull["state"].string.lowercased() == "closed" ? "closed"
                : pull["draft"].bool || title.isGiteaDraftTitle ? "draft" : "open",
            checksStatus: "unknown", reviewDecision: "unknown", updatedAt: pull["updated_at"].string.trimmed
        )
        if result.isOngoing, let mergeable = pull["mergeable"].optionalBool { result.mergeable = mergeable ? "mergeable" : "conflicting" }
        let sha = pull["head"]["sha"].string.trimmed
        if !sha.isEmpty, let combined = try? await deliver("GET", "\(repository)/commits/\(sha.pathEscaped)/status") {
            let statuses = combined["statuses"].array
            result.checksTotal = statuses.count
            var pending = 0
            for item in statuses {
                switch item["status"].string.trimmed.lowercased() {
                case "success": result.checksPassed += 1
                case "pending": pending += 1
                case let conclusion:
                    let name = item["context"].string.trimmed
                    result.failedChecks.append(.init(name: name.isEmpty ? "check" : name, conclusion: conclusion, detailsUrl: item["target_url"].string.trimmed))
                }
            }
            if statuses.isEmpty {
                result.checksStatus = switch combined["state"].string.trimmed.lowercased() {
                case "success": "passing"
                case "pending": "pending"
                case "failure", "error", "warning": "failing"
                default: "none"
                }
            } else {
                result.settleChecks(pending: pending)
            }
        }
        if result.number > 0, let review = try? await giteaReviewDecision(result.number) { result.reviewDecision = review }
        return result
    }

    private func gitLabStatus(_ pull: JSON) async -> PullRequestDelivery {
        let title = pull["title"].string.trimmed, state = pull["state"].string.trimmed.lowercased()
        var result = PullRequestDelivery(
            provider: host.rawValue, number: pull["iid"].int, url: pull["web_url"].string.trimmed, title: title,
            state: state == "merged" || state == "closed" ? state
                : pull["draft"].bool || pull["work_in_progress"].bool || title.isGitLabDraftTitle ? "draft" : "open",
            checksStatus: "none", reviewDecision: "none",
            autoMergeEnabled: pull["merge_when_pipeline_succeeds"].bool || pull["auto_merge_enabled"].bool, updatedAt: pull["updated_at"].string.trimmed
        )
        if result.autoMergeEnabled { result.autoMergeMethod = pull["squash"].bool ? "squash" : "merge" }
        if result.isOngoing {
            let detailed = pull["detailed_merge_status"].string.trimmed.lowercased(), legacy = pull["merge_status"].string.trimmed.lowercased()
            if pull["has_conflicts"].bool || detailed == "conflict" || legacy == "cannot_be_merged" {
                result.mergeable = "conflicting"
            } else if detailed == "mergeable" || legacy == "can_be_merged" {
                result.mergeable = "mergeable"
            }
        }
        let pipeline = pull["head_pipeline"]
        if !pipeline.isNull {
            result.checksStatus = CheckRules.gitLabPipeline(pipeline["status"].string)
            if pipeline["id"].int > 0 {
                let jobs = (try? await deliver("GET", "\(repository)/pipelines/\(pipeline["id"].int)/jobs?per_page=100"))?.array ?? []
                addJobs(jobs, pipeline, to: &result)
            }
        }
        if result.number > 0, let approvals = try? await deliver("GET", "\(pullPath(result.number))/approvals") {
            let left = approvals["approvals_left"].int
            if approvals["approved"].bool || (!approvals["approved_by"].array.isEmpty && left <= 0) {
                result.reviewDecision = "approved"
            } else if left > 0 {
                result.reviewDecision = "review_required"
            }
        }
        return result
    }

    private func addJobs(_ jobs: [JSON], _ pipeline: JSON, to result: inout PullRequestDelivery) {
        guard !jobs.isEmpty else {
            if result.checksStatus == "failing" {
                result.failedChecks = [.init(name: "pipeline", conclusion: pipeline["status"].string.trimmed.lowercased(), detailsUrl: pipeline["web_url"].string.trimmed)]
            }
            return
        }
        result.checksTotal = jobs.count
        var pending = 0
        for job in jobs {
            let status = job["status"].string.trimmed.lowercased()
            switch status {
            case "success", "skipped": result.checksPassed += 1
            case "failed", "canceled":
                // 允许失败的任务不拦合并。
                if job["allow_failure"].bool { result.checksPassed += 1; continue }
                let name = job["name"].string.trimmed
                result.failedChecks.append(.init(name: name.isEmpty ? "job" : name, conclusion: status, detailsUrl: job["web_url"].string.trimmed))
            default: pending += 1
            }
        }
        result.settleChecks(pending: pending)
    }

    // MARK: 改

    /// 分支已经有开着的 PR 时直接用它，不重复创建。
    public func create(_ request: PullRequestCreation) async throws -> PullRequestCreated {
        let method = PullRequestMergeChoice.normalized(request.mergeMethod)
        var pull: PullRequestDelivery
        if let existing = try? await delivery(branch: request.head), existing.isOngoing {
            pull = existing
            guard existing.state == "open", !existing.autoMergeEnabled else { return PullRequestCreated(pullRequest: existing) }
        } else if host == .github {
            pull = try await createGitHub(request)
        } else {
            let isGitLab = host == .gitlab
            var title = request.title.trimmed
            if request.draft, !(isGitLab ? title.isGitLabDraftTitle : title.isGiteaDraftTitle) { title = (isGitLab ? "Draft: " : "WIP: ") + title }
            let created = isGitLab
                ? try await deliver("POST", "\(repository)/merge_requests", [
                    "source_branch": request.head, "target_branch": request.base, "title": title, "description": request.body.trimmed, "squash": method == "squash",
                ])
                : try await deliver("POST", "\(repository)/pulls", ["title": title, "body": request.body.trimmed, "head": request.head, "base": request.base])
            pull = await status(of: created)
        }
        guard request.autoMerge, !request.draft else { return PullRequestCreated(pullRequest: pull) }
        do {
            try await enableAutoMerge(number: pull.number, branch: request.head, method: method)
        } catch let failure as PullRequestFailure {
            return PullRequestCreated(pullRequest: pull, warning: failure.message)
        } catch let missing as PullRequestMissing {
            return PullRequestCreated(pullRequest: pull, warning: missing.message)
        }
        // GitHub 上条件已经满足时会直接合并，重新读一次才知道。
        if host == .github, let refreshed = try? await delivery(branch: request.head) { return PullRequestCreated(pullRequest: refreshed) }
        (pull.autoMergeEnabled, pull.autoMergeMethod) = (true, method)
        return PullRequestCreated(pullRequest: pull)
    }

    public func merge(number: Int, branch: String, method: String, deleteBranch: Bool) async throws {
        if host == .github { return try await mergeGitHub(number: number, branch: branch, method: method, deleteBranch: deleteBranch, auto: false) }
        let path = "\(pullPath(try await self.number(number, branch: branch)))/merge", method = PullRequestMergeChoice.normalized(method)
        if host == .gitlab {
            try await deliver("PUT", path, ["squash": method == "squash", "should_remove_source_branch": deleteBranch])
        } else {
            try await deliver("POST", path, ["Do": method, "delete_branch_after_merge": deleteBranch])
        }
    }

    public func enableAutoMerge(number: Int, branch: String, method: String) async throws {
        if host == .github { return try await mergeGitHub(number: number, branch: branch, method: method, deleteBranch: false, auto: true) }
        let path = "\(pullPath(try await self.number(number, branch: branch)))/merge", method = PullRequestMergeChoice.normalized(method)
        if host == .gitlab {
            try await deliver("PUT", path, ["merge_when_pipeline_succeeds": true, "auto_merge": true, "squash": method == "squash"])
        } else {
            try await deliver("POST", path, ["Do": method, "merge_when_checks_succeed": true])
        }
    }

    public func disableAutoMerge(number: Int, branch: String) async throws {
        if host == .github { return try await disableGitHubAutoMerge(number: number, branch: branch) }
        let path = pullPath(try await self.number(number, branch: branch))
        if host == .gitlab {
            try await deliver("POST", "\(path)/cancel_merge_when_pipeline_succeeds")
        } else {
            try await deliver("DELETE", "\(path)/merge")
        }
    }

    /// 两个平台都用标题前缀表示草稿，去掉它就是转正。
    public func markReady(number: Int, branch: String) async throws {
        if host == .github { return try await markGitHubReady(number: number, branch: branch) }
        let path = pullPath(try await self.number(number, branch: branch))
        let title = try await deliver("GET", path)["title"].string.trimmed
        let stripped = title.withoutDraftPrefix(gitLab: host == .gitlab)
        try await deliver(host == .gitlab ? "PUT" : "PATCH", path, ["title": stripped.isEmpty ? title : stripped])
    }
}

extension String {
    /// 查询参数的值，空格写成 `+`，和 Go 的 `url.QueryEscape` 相同。
    var queryEscaped: String {
        (addingPercentEncoding(withAllowedCharacters: CharacterSet(charactersIn:
            "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_.~ ")) ?? self).replacingOccurrences(of: " ", with: "+")
    }

    var isGitLabDraftTitle: Bool {
        let upper = trimmed.uppercased()
        return upper.hasPrefix("DRAFT:") || upper.hasPrefix("DRAFT ") || upper.hasPrefix("[DRAFT]") || isGiteaDraftTitle
    }

    func withoutDraftPrefix(gitLab: Bool) -> String {
        for prefix in (gitLab ? ["DRAFT:", "[DRAFT]", "DRAFT "] : []) + ["WIP:", "[WIP]", "WIP "] where trimmed.uppercased().hasPrefix(prefix) {
            return String(trimmed.dropFirst(prefix.count)).trimmed
        }
        return trimmed
    }
}
