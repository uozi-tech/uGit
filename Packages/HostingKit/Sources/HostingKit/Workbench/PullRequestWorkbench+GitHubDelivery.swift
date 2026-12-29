import Foundation

// GitHub 的按分支交付。tolo 原来用 `gh pr …`，这里照 gh 2.108（MIT，cli/cli）的规则：找哪个 PR、什么时候算能合并、
// 合并队列怎么处理。文字也沿用它的，去掉了让人去敲命令的提示。

extension PullRequestWorkbench {
    /// 一个 PR 和决定怎么合并要用的状态。
    private struct GitHubPull {
        var raw: JSON
        var id: String { raw["id"].string }
        var number: Int { raw["number"].int }
        var state: String { raw["state"].string }
        /// 平台给的合并状态：CLEAN、BLOCKED、BEHIND、DIRTY、UNSTABLE、HAS_HOOKS、DRAFT、UNKNOWN。
        var mergeState: String { raw["mergeStateStatus"].string }
        var isMergeableNow: Bool { ["CLEAN", "HAS_HOOKS", "UNSTABLE"].contains(mergeState) }

        var blockedReason: String? {
            switch mergeState {
            case "BLOCKED": "the base branch policy prohibits the merge"
            case "BEHIND": "the head branch is not up to date with the base branch"
            case "DIRTY": "the merge commit cannot be cleanly created"
            default: nil
            }
        }
    }

    private static let gitHubFields = """
    id number url title state isDraft mergeable mergeStateStatus reviewDecision updatedAt isCrossRepository headRefName baseRefName \
    isInMergeQueue isMergeQueueEnabled autoMergeRequest{mergeMethod}
    """

    private func label(_ pull: GitHubPull) -> String { "Pull request \(owner)/\(name)#\(pull.number)" }

    /// 开着的优先，其次最近创建的；不认别人 fork 里的同名分支。分支就是默认分支时，不拿已经结束的 PR 来充数。
    private func findGitHub(_ branch: String) async throws -> GitHubPull? {
        let branch = branch.trimmed
        guard !branch.isEmpty else { return nil }
        let repo = try await graphQL("""
        query($owner:String!,$name:String!,$branch:String!){repository(owner:$owner,name:$name){\
        pullRequests(headRefName:$branch,first:30,orderBy:{field:CREATED_AT,direction:DESC}){nodes{\(Self.gitHubFields)}} defaultBranchRef{name}}}
        """, ["owner": owner, "name": name, "branch": branch])["repository"]
        guard !repo.isNull else { throw PullRequestFailure("Could not resolve to a Repository with the name '\(owner)/\(name)'.") }
        let pulls = repo["pullRequests"]["nodes"].array.map(GitHubPull.init).filter {
            !$0.raw["isCrossRepository"].bool && $0.raw["headRefName"].string == branch
        }
        return pulls.first { $0.state == "OPEN" } ?? (repo["defaultBranchRef"]["name"].string == branch ? nil : pulls.first)
    }

    private func gitHubPull(_ number: Int, branch: String) async throws -> GitHubPull {
        if number > 0 {
            let pull = try await graphQL(
                "query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){\(Self.gitHubFields)}}}",
                ["owner": owner, "name": name, "number": number]
            )["repository"]["pullRequest"]
            guard pull["number"].int == number else { throw PullRequestMissing(message: "Pull request #\(number) not found") }
            return GitHubPull(raw: pull)
        }
        guard let pull = try await findGitHub(branch) else {
            throw PullRequestMissing(message: "no pull requests found for branch \"\(branch.trimmed)\"")
        }
        return pull
    }

    /// 变更里有任何错误都算没做成；查询可以只用拿到的部分，变更不行。
    private func mutate(_ field: String, _ input: String, _ variables: [String: Any], declaring declarations: String, returning: String = "clientMutationId") async throws -> JSON {
        let reply = try await graphQLReply("mutation(\(declarations)){\(field)(input:{\(input)}){\(returning)}}", variables)
        let errors = reply["errors"].array.map { error in
            let path = error["path"].array.map { $0.string.isEmpty ? String($0.int) : $0.string }.joined(separator: ".")
            return error["message"].string + (path.isEmpty ? "" : " (\(path))")
        }
        guard errors.isEmpty else { throw PullRequestFailure("GraphQL: \(errors.joined(separator: ", "))") }
        guard !reply["data"][field].isNull else { throw PullRequestFailure("Remote did not confirm the change") }
        return reply["data"][field]
    }

    // MARK: 查

    func gitHubDelivery(branch: String) async throws -> PullRequestDelivery? {
        guard let pull = try await findGitHub(branch) else { return nil }
        return await gitHubStatus(pull)
    }

    private func gitHubStatus(_ pull: GitHubPull) async -> PullRequestDelivery {
        let raw = pull.raw
        let state = switch pull.state {
        case "MERGED": "merged"
        case "CLOSED": "closed"
        default: raw["isDraft"].bool ? "draft" : "open"
        }
        var result = PullRequestDelivery(
            provider: host.rawValue, number: pull.number, url: raw["url"].string.trimmed, title: raw["title"].string.trimmed,
            state: state,
            checksStatus: "unknown", reviewDecision: CheckRules.gitHubReview(raw["reviewDecision"]), updatedAt: raw["updatedAt"].string.trimmed
        )
        result.mergeable = switch raw["mergeable"].string {
        case "MERGEABLE": "mergeable"
        case "CONFLICTING": "conflicting"
        default: "unknown"
        }
        if !raw["autoMergeRequest"].isNull {
            (result.autoMergeEnabled, result.autoMergeMethod) = (true, PullRequestMergeChoice.normalized(raw["autoMergeRequest"]["mergeMethod"].string))
        }
        guard let items = try? await gitHubCheckItems(pull.number).items else { return result }
        result.checksTotal = items.count
        var pending = 0
        for item in items {
            let status = item["status"].string.trimmed.lowercased(), conclusion = item["conclusion"].string.trimmed.lowercased()
            let state = item["state"].string.trimmed.lowercased()
            switch CheckRules.run(status: status, conclusion: conclusion, state: state) {
            case "pending": pending += 1
            case "failing":
                let name = [item["name"], item["context"]].map(\.string.trimmed).first { !$0.isEmpty } ?? "check"
                let url = [item["detailsUrl"], item["targetUrl"]].map(\.string.trimmed).first { !$0.isEmpty } ?? ""
                result.failedChecks.append(.init(name: name, conclusion: conclusion.isEmpty ? state : conclusion, detailsUrl: url))
            default: result.checksPassed += 1
            }
        }
        if items.isEmpty { result.checksStatus = "none" } else { result.settleChecks(pending: pending) }
        return result
    }

    // MARK: 改

    func createGitHub(_ request: PullRequestCreation) async throws -> PullRequestDelivery {
        do {
            let repo = try await graphQL("query($owner:String!,$name:String!){repository(owner:$owner,name:$name){id}}", ["owner": owner, "name": name])["repository"]
            guard !repo["id"].string.isEmpty else { throw PullRequestFailure("Could not resolve to a Repository with the name '\(owner)/\(name)'.") }
            let created = try await mutate(
                "createPullRequest", "repositoryId:$repo,baseRefName:$base,headRefName:$head,title:$title,body:$body,draft:$draft,maintainerCanModify:true",
                ["repo": repo["id"].string, "base": request.base, "head": request.head, "title": request.title, "body": request.body, "draft": request.draft],
                declaring: "$repo:ID!,$base:String!,$head:String!,$title:String!,$body:String!,$draft:Boolean!", returning: "pullRequest{\(Self.gitHubFields)}"
            )["pullRequest"]
            return await gitHubStatus(GitHubPull(raw: created))
        } catch let failure as PullRequestFailure {
            throw PullRequestFailure("pull request create failed: \(failure.message)")
        }
    }

    /// `auto`：条件满足后再合并；已经满足就直接合并。目标分支用合并队列时，两种都是排队。
    func mergeGitHub(number: Int, branch: String, method: String, deleteBranch: Bool, auto: Bool) async throws {
        let pull = try await gitHubPull(number, branch: branch)
        if pull.raw["isInMergeQueue"].bool { throw PullRequestFailure("\(label(pull)) is already queued to merge") }
        let queue = pull.raw["isMergeQueueEnabled"].bool, waits = auto && !pull.isMergeableNow
        // 合并过的不算错，也不再删分支。
        if pull.state == "MERGED" { return }
        if queue {
            // 排队时删分支会关掉 PR 并退出队列。
            if deleteBranch { throw PullRequestFailure("Cannot delete the branch when merge queue enabled") }
        } else if !waits, let reason = pull.blockedReason {
            throw PullRequestFailure("\(label(pull)) is not mergeable: \(reason).")
        }
        let field = queue || waits ? "enablePullRequestAutoMerge" : "mergePullRequest"
        _ = try await mutate(field, "pullRequestId:$id,mergeMethod:$method",
                             ["id": pull.id, "method": PullRequestMergeChoice.normalized(method).uppercased()], declaring: "$id:ID!,$method:PullRequestMergeMethod!")
        guard deleteBranch, !waits, !pull.raw["isCrossRepository"].bool else { return }
        let head = pull.raw["headRefName"].string
        let reply = try await transport.send(PullRequestCall(method: "DELETE", url: "\(base)\(repository)/git/refs/heads/\(head.pathEscaped)", body: nil, cache: nil))
        // 仓库设了合并后自动删分支时，这里已经没有了。
        guard (200..<300).contains(reply.status) || reply.status == 404 || reply.status == 422 else {
            throw PullRequestFailure("Pull request merged, but failed to delete remote branch \(head): HTTP \(reply.status)")
        }
    }

    func disableGitHubAutoMerge(number: Int, branch: String) async throws {
        let pull = try await gitHubPull(number, branch: branch)
        if pull.raw["isInMergeQueue"].bool { throw PullRequestFailure("\(label(pull)) is already queued to merge") }
        _ = try await mutate("disablePullRequestAutoMerge", "pullRequestId:$id", ["id": pull.id], declaring: "$id:ID!")
    }

    func markGitHubReady(number: Int, branch: String) async throws {
        let pull = try await gitHubPull(number, branch: branch)
        guard pull.state == "OPEN" else {
            throw PullRequestFailure("\(label(pull)) is closed. Only draft pull requests can be marked as \"ready for review\"")
        }
        guard pull.raw["isDraft"].bool else { return }
        _ = try await mutate("markPullRequestReadyForReview", "pullRequestId:$id", ["id": pull.id], declaring: "$id:ID!")
    }
}
