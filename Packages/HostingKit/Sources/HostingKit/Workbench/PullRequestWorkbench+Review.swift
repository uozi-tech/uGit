import Foundation

public struct PullRequestThread: Sendable, Encodable {
    public struct Comment: Sendable, Encodable {
        public var id: String
        public var author: String
        public var body: String
        public var createdAt: String
        public var updatedAt: String
        public var url = ""
        public var inReplyTo = ""
    }

    public var id: String
    public var path: String
    /// old / new。
    public var side: String
    public var line: Int
    public var startLine = 0
    public var originalLine = 0
    public var resolved = false
    public var outdated = false
    public var commitSha: String
    public var diffHunk = ""
    public var url = ""
    public var comments: [Comment]
}

public struct PullRequestWatchComment: Sendable, Encodable {
    public var id: String
    /// issue_comment / review_comment。
    public var kind: String
    public var author: String
    public var body: String
    public var path = ""
    public var side = ""
    public var line = 0
    public var resolved = false
    public var createdAt: String
    public var updatedAt: String
    public var url = ""
}

public struct PullRequestWatchResult: Sendable, Encodable {
    public var comments: [PullRequestWatchComment]
    public var notModified: Bool
}

public struct PullRequestAction: Sendable, Decodable {
    public struct LineComment: Sendable, Decodable {
        public var path: String
        public var side: String?
        public var line: Int
        public var startLine: Int?
        public var body: String
    }

    public var target: PullRequestTarget
    /// comment / approve / request_changes / close / merge / submit_review / reply_thread / mark_ready / enable_auto_merge / disable_auto_merge。
    public var action: String
    public var body: String?
    public var mergeMethod: String?
    public var event: String?
    public var expectedHeadSha: String?
    public var comments: [LineComment]?
    public var threadId: String?
    public var commentId: String?
    public var path: String?
    public var side: String?
    public var line: Int?
}

extension PullRequestWorkbench {
    // MARK: 评审线程

    public func reviewThreads(number: Int) async throws -> [PullRequestThread] {
        guard number > 0 else { throw PullRequestFailure("Invalid pull request number") }
        let threads = switch host {
        case .github: try await gitHubThreads(number)
        case .gitea: try await giteaThreads(number)
        case .gitlab: try await gitLabThreads(number)
        }
        return threads.sorted {
            if $0.path != $1.path { return $0.path.precedes($1.path) }
            return $0.line == $1.line ? $0.id.precedes($1.id) : $0.line < $1.line
        }
    }

    static func isOld(_ side: String) -> Bool { ["old", "left"].contains(side.trimmed.lowercased()) }
    static func side(_ side: String) -> String { isOld(side) ? "old" : "new" }

    private func gitHubThreads(_ number: Int) async throws -> [PullRequestThread] {
        // 只有 GraphQL 说得出线程是否已解决。
        if isAuthenticated, let threads = try? await gitHubGraphQLThreads(number) { return threads }
        var threads: [PullRequestThread] = []
        var index: [Int: Int] = [:]
        for comment in try await get("\(pullPath(number))/comments?per_page=\(Self.timelinePage)").array {
            let id = comment["id"].int, replyTo = comment["in_reply_to_id"].int
            let root = replyTo > 0 ? replyTo : id
            if index[root] == nil {
                index[root] = threads.count
                let line = comment["line"].line, original = comment["original_line"].line
                threads.append(PullRequestThread(
                    id: String(root), path: comment["path"].string, side: Self.side(comment["side"].string), line: line ?? original ?? 0,
                    startLine: comment["start_line"].line ?? comment["original_start_line"].line ?? 0, originalLine: original ?? 0,
                    outdated: line == nil && original != nil, commitSha: comment["commit_id"].string, diffHunk: comment["diff_hunk"].string,
                    url: comment["html_url"].string.webLink, comments: []
                ))
            }
            threads[index[root]!].comments.append(restComment(comment, author: "user", inReplyTo: replyTo > 0 ? String(replyTo) : ""))
        }
        return threads.filter { !$0.path.trimmed.isEmpty }
    }

    private func restComment(_ raw: JSON, author: String, inReplyTo: String) -> PullRequestThread.Comment {
        PullRequestThread.Comment(
            id: String(raw["id"].int), author: raw[author].handle, body: raw["body"].string.eventBody, createdAt: raw["created_at"].string,
            updatedAt: raw["updated_at"].string, url: raw["html_url"].string.webLink, inReplyTo: inReplyTo
        )
    }

    private func gitHubGraphQLThreads(_ number: Int) async throws -> [PullRequestThread] {
        let pull = try await graphQL("""
        query($owner:String!,$name:String!,$number:Int!){repository(owner:$owner,name:$name){pullRequest(number:$number){\
        reviewThreads(first:100){nodes{id isResolved isOutdated path line originalLine startLine originalStartLine diffSide \
        comments(first:50){nodes{id databaseId body url createdAt updatedAt diffHunk commit{oid} author{login}}}}}}}}
        """, ["owner": owner, "name": name, "number": number])["repository"]["pullRequest"]
        guard !pull.isNull else { throw PullRequestFailure("Pull request not found in GraphQL response") }
        return pull["reviewThreads"]["nodes"].array.compactMap { node in
            let raw = node["comments"]["nodes"].array
            guard !node["path"].string.trimmed.isEmpty, let first = raw.first else { return nil }
            func id(_ comment: JSON) -> String { comment["databaseId"].int > 0 ? String(comment["databaseId"].int) : comment["id"].string }
            let root = id(first)
            let original = node["originalLine"].line
            return PullRequestThread(
                id: node["id"].string.trimmed.isEmpty ? root : node["id"].string.trimmed, path: node["path"].string,
                side: Self.side(node["diffSide"].string), line: node["line"].line ?? original ?? 0,
                startLine: node["startLine"].line ?? node["originalStartLine"].line ?? 0, originalLine: original ?? 0,
                resolved: node["isResolved"].bool, outdated: node["isOutdated"].bool, commitSha: first["commit"]["oid"].string,
                diffHunk: first["diffHunk"].string, url: first["url"].string.webLink,
                comments: raw.enumerated().map { index, comment in
                    PullRequestThread.Comment(id: id(comment), author: comment["author"]["login"].string, body: comment["body"].string.eventBody,
                                              createdAt: comment["createdAt"].string, updatedAt: comment["updatedAt"].string,
                                              url: comment["url"].string.webLink, inReplyTo: index > 0 ? root : "")
                }
            )
        }
    }

    /// Gitea 的行内评论按评审分开给，同一行的归成一个线程。
    private func giteaThreads(_ number: Int) async throws -> [PullRequestThread] {
        let reviews = try await get("\(pullPath(number))/reviews?limit=\(Self.timelinePage)").array.map { $0["id"].int }.filter { $0 > 0 }
        let store = Replies()
        await Self.concurrently(reviews) { review in
            if let data = try? await request("GET", "\(pullPath(number))/reviews/\(review)/comments") { await store.add(data) }
        }
        let comments = await store.replies.flatMap { (try? JSON(data: $0))?.array ?? [] }.sorted {
            let (left, right) = ($0["created_at"].string, $1["created_at"].string)
            return left == right ? $0["id"].int < $1["id"].int : left.precedes(right)
        }
        var threads: [PullRequestThread] = []
        var index: [String: Int] = [:]
        for comment in comments where !comment["path"].string.trimmed.isEmpty {
            let path = comment["path"].string
            var side = "new", line = comment["new_line_num"].int
            if line == 0, comment["old_line_num"].int > 0 { (side, line) = ("old", comment["old_line_num"].int) }
            if line == 0 { line = comment["position"].int }
            let key = "\(path):\(side):\(line)", resolved = !comment["resolver"].isNull
            if index[key] == nil {
                index[key] = threads.count
                threads.append(PullRequestThread(
                    id: String(comment["id"].int), path: path, side: side, line: line,
                    outdated: comment["position"].int == 0 && comment["original_position"].int > 0,
                    commitSha: comment["commit_id"].string, diffHunk: comment["diff_hunk"].string, url: comment["html_url"].string.webLink, comments: []
                ))
            }
            let thread = index[key]!
            if resolved { threads[thread].resolved = true }
            threads[thread].comments.append(restComment(comment, author: "user", inReplyTo: threads[thread].comments.first?.id ?? ""))
        }
        return threads
    }

    private actor Replies {
        var replies: [Data] = []
        func add(_ data: Data) { replies.append(data) }
    }

    private func gitLabThreads(_ number: Int) async throws -> [PullRequestThread] {
        try await get("\(pullPath(number))/discussions?per_page=\(Self.timelinePage)").array.compactMap { discussion in
            let notes = discussion["notes"].array.filter { !$0["system"].bool }
            var anchor: (path: String, side: String, line: Int)?
            var commit = ""
            for note in notes where anchor == nil && !note["position"].isNull {
                let position = note["position"]
                commit = position["head_sha"].string
                let (new, old) = (position["new_path"].string, position["old_path"].string)
                if let line = position["new_line"].line {
                    anchor = (new.isEmpty ? old : new, "new", line)
                } else if let line = position["old_line"].line {
                    anchor = (old.isEmpty ? new : old, "old", line)
                }
                if anchor?.path.isEmpty == true { anchor = nil }
            }
            guard let anchor, !anchor.path.trimmed.isEmpty else { return nil }
            let resolvable = notes.filter { $0["resolvable"].bool }
            let root = String(notes[0]["id"].int)
            return PullRequestThread(
                id: discussion["id"].string, path: anchor.path, side: anchor.side, line: anchor.line,
                resolved: !resolvable.isEmpty && resolvable.allSatisfy { $0["resolved"].bool }, commitSha: commit,
                comments: notes.enumerated().map { restComment($0.element, author: "author", inReplyTo: $0.offset > 0 ? root : "") }
            )
        }
    }

    // MARK: 盯 PR 用的评论

    /// 所有评论。GitHub 和 Gitea 用条件请求，没有变化时不耗接口额度。
    public func watchComments(number: Int) async throws -> PullRequestWatchResult {
        guard number > 0 else { throw PullRequestFailure("Invalid pull request number") }
        var result: [PullRequestWatchComment] = []
        func add(_ threads: [PullRequestThread]?, id: (PullRequestThread, PullRequestThread.Comment) -> String) {
            for thread in threads ?? [] {
                result += thread.comments.map {
                    PullRequestWatchComment(id: id(thread, $0), kind: "review_comment", author: $0.author, body: $0.body, path: thread.path,
                                            side: thread.side, line: thread.line, resolved: thread.resolved, createdAt: $0.createdAt,
                                            updatedAt: $0.updatedAt, url: $0.url)
                }
            }
        }
        func issueComment(_ raw: JSON, id: String, author: String) -> PullRequestWatchComment {
            PullRequestWatchComment(id: id, kind: "issue_comment", author: raw[author].handle, body: raw["body"].string.eventBody,
                                    createdAt: raw["created_at"].string, updatedAt: raw["updated_at"].string, url: raw["html_url"].string.webLink)
        }
        if host == .gitlab {
            let notes = try await get("\(pullPath(number))/notes?sort=desc&order_by=updated_at&per_page=\(Self.timelinePage)").array
            result = notes.filter { !$0["system"].bool }.map { issueComment($0, id: String($0["id"].int), author: "author") }
            add(try? await reviewThreads(number: number)) { "thread:\($0.id):\($1.id)" }
            return PullRequestWatchResult(comments: result, notModified: false)
        }
        let issue = try await conditionalGet("\(repository)/issues/\(number)/comments?per_page=\(Self.timelinePage)&limit=\(Self.timelinePage)")
        let review = host == .github ? try await conditionalGet("\(pullPath(number))/comments?per_page=\(Self.timelinePage)") : nil
        result = ((try? JSON(data: issue.body))?.array ?? []).map { issueComment($0, id: "issue:\($0["id"].int)", author: "user") }
        if let review {
            for raw in (try? JSON(data: review.body))?.array ?? [] {
                var comment = issueComment(raw, id: "review:\(raw["id"].int)", author: "user")
                (comment.kind, comment.path, comment.side, comment.line) = ("review_comment", raw["path"].string, Self.side(raw["side"].string), raw["line"].int)
                result.append(comment)
            }
        } else {
            add(try? await reviewThreads(number: number)) { "review:\($1.id)" }
        }
        return PullRequestWatchResult(comments: result, notModified: issue.notModified && review?.notModified ?? true)
    }

    // MARK: 写

    /// 执行前重新读一遍 PR：账号、仓库、最新提交和调用方看到的不一样就不做。
    public func perform(_ action: PullRequestAction, preferredMergeMethod: String) async throws {
        let detail = try await inspect(action.target.number)
        if let expected = action.expectedHeadSha?.trimmed, !expected.isEmpty, detail.target.headSha != expected {
            throw PullRequestFailure("Pull request head changed since review started. Refresh before continuing")
        }
        guard detail.target == action.target, detail.target.actorId > 0, detail.target.headSha.isGitCommit else {
            throw PullRequestFailure("Remote identity or pull request head changed. Refresh before continuing")
        }
        let number = detail.target.number, sha = detail.target.headSha, path = pullPath(number)
        let text = action.body ?? ""
        let hasText = !text.trimmed.isEmpty && text.utf8.count <= 32_000
        switch action.action {
        case "comment":
            guard hasText else { throw PullRequestFailure("Invalid comment") }
            try await request("POST", host == .gitlab ? "\(path)/notes" : "\(repository)/issues/\(number)/comments", ["body": text])
        case "approve":
            guard detail.canReview else { throw PullRequestFailure("Approval unavailable") }
            if host == .gitlab {
                try await request("POST", "\(path)/approve", ["sha": sha])
            } else {
                try await request("POST", "\(path)/reviews", ["event": host == .gitea ? "APPROVED" : "APPROVE", "commit_id": sha])
            }
        case "request_changes":
            guard detail.canRequestChanges else { throw PullRequestFailure("Requesting changes unavailable") }
            guard hasText else { throw PullRequestFailure("Invalid comment") }
            try await request("POST", "\(path)/reviews", ["event": "REQUEST_CHANGES", "body": text, "commit_id": sha])
        case "close":
            guard detail.canClose else { throw PullRequestFailure("Close unavailable") }
            let reply = host == .gitlab
                ? try await request("PUT", path, ["state_event": "close"])
                : try await request("PATCH", path, ["state": "closed"])
            guard let state = (try? JSON(data: reply))?["state"].string, state == "closed" || state.isEmpty else {
                throw PullRequestFailure("Remote did not confirm close")
            }
        case "merge":
            guard detail.canMerge else { throw PullRequestFailure("Merge unavailable") }
            var method = PullRequestMergeChoice.pick(detail.mergeMethods, preferred: preferredMergeMethod)
            if let chosen = action.mergeMethod, !chosen.isEmpty {
                guard PullRequestMergeChoice.normalized(chosen) == chosen else { throw PullRequestFailure("Invalid merge method") }
                method = chosen
            }
            guard detail.mergeMethods.contains(method) else { throw PullRequestFailure("Merge method unavailable") }
            switch host {
            case .github:
                let reply = try await request("PUT", "\(path)/merge", ["sha": sha, "merge_method": method])
                guard (try? JSON(data: reply))?["merged"].bool == true else { throw PullRequestFailure("Remote did not confirm merge") }
            case .gitea: try await request("POST", "\(path)/merge", ["Do": method, "head_commit_id": sha])
            case .gitlab: try await request("PUT", "\(path)/merge", ["sha": sha, "squash": method == "squash"])
            }
        case "submit_review": try await submitReview(action, detail)
        case "reply_thread": try await reply(action, detail)
        case "mark_ready":
            guard detail.canMarkReady else { throw PullRequestFailure("Mark ready unavailable") }
            try await markReady(number: number, branch: detail.headBranch)
        case "enable_auto_merge", "disable_auto_merge":
            guard detail.canAutoMerge else { throw PullRequestFailure("Auto-merge unavailable") }
            if action.action == "disable_auto_merge" { return try await disableAutoMerge(number: number, branch: detail.headBranch) }
            let chosen = action.mergeMethod ?? ""
            try await enableAutoMerge(number: number, branch: detail.headBranch, method: chosen.isEmpty ? preferredMergeMethod : chosen)
        default: throw PullRequestFailure("Invalid review action")
        }
    }

    private func submitReview(_ action: PullRequestAction, _ detail: PullRequestDetail) async throws {
        let requested = (action.event ?? "").trimmed.uppercased()
        let event = requested.isEmpty ? "COMMENT" : requested
        guard ["COMMENT", "APPROVE", "REQUEST_CHANGES"].contains(event) else { throw PullRequestFailure("Invalid review event") }
        if event == "APPROVE", !detail.canReview { throw PullRequestFailure("Approval unavailable") }
        if event == "REQUEST_CHANGES", !detail.canRequestChanges { throw PullRequestFailure("Requesting changes unavailable") }
        let summary = (action.body ?? "").trimmed, comments = action.comments ?? []
        if summary.utf8.count > 32_000 { throw PullRequestFailure("Review summary exceeds size limit") }
        if comments.isEmpty, summary.isEmpty, event != "APPROVE" { throw PullRequestFailure("Review requires at least one comment or summary") }
        if comments.count > 100 { throw PullRequestFailure("Too many review comments") }
        for comment in comments {
            if comment.path.trimmed.isEmpty || comment.line < 1 { throw PullRequestFailure("Invalid review comment line anchor") }
            if comment.body.trimmed.isEmpty || comment.body.utf8.count > 32_000 { throw PullRequestFailure("Invalid review comment body") }
        }
        let path = pullPath(detail.target.number), sha = detail.target.headSha
        if host != .gitlab {
            var body: [String: Any] = ["commit_id": sha, "event": host == .gitea && event == "APPROVE" ? "APPROVED" : event, "body": summary]
            if !comments.isEmpty { body["comments"] = comments.map(host == .gitea ? giteaEntry : gitHubEntry) }
            try await request("POST", "\(path)/reviews", body)
            return
        }
        // GitLab 没有「一次评审」，逐条发；中途失败时前面的已经发出去了。
        if !comments.isEmpty {
            let refs = try await get(path)["diff_refs"]
            let head = refs["head_sha"].string.isEmpty ? sha : refs["head_sha"].string
            guard head == sha else { throw PullRequestFailure("Remote identity or pull request head changed. Refresh before continuing") }
            for comment in comments {
                try await request("POST", "\(path)/discussions", ["body": comment.body, "position": [
                    "position_type": "text", "base_sha": refs["base_sha"].string, "start_sha": refs["start_sha"].string, "head_sha": head,
                    "old_path": comment.path, "new_path": comment.path, Self.isOld(comment.side ?? "") ? "old_line" : "new_line": comment.line,
                ] as [String: Any]])
            }
        }
        if !summary.isEmpty { try await request("POST", "\(path)/notes", ["body": summary]) }
        if event == "APPROVE" { try await request("POST", "\(path)/approve", ["sha": sha]) }
    }

    private func gitHubEntry(_ comment: PullRequestAction.LineComment) -> [String: Any] {
        let side = Self.isOld(comment.side ?? "") ? "LEFT" : "RIGHT"
        var entry: [String: Any] = ["path": comment.path, "line": comment.line, "side": side, "body": comment.body]
        if let start = comment.startLine, start > 0, start < comment.line { (entry["start_line"], entry["start_side"]) = (start, side) }
        return entry
    }

    private func giteaEntry(_ comment: PullRequestAction.LineComment) -> [String: Any] {
        ["path": comment.path, "body": comment.body, Self.isOld(comment.side ?? "") ? "old_position" : "new_position": comment.line]
    }

    private func reply(_ action: PullRequestAction, _ detail: PullRequestDetail) async throws {
        let text = (action.body ?? "").trimmed
        guard !text.isEmpty, text.utf8.count <= 32_000 else { throw PullRequestFailure("Invalid comment") }
        let thread = (action.threadId ?? "").trimmed, comment = (action.commentId ?? "").trimmed
        guard !thread.isEmpty || !comment.isEmpty else { throw PullRequestFailure("Review thread identifier is required") }
        let number = detail.target.number, path = pullPath(number)
        switch host {
        case .github:
            if let id = [comment, thread].first(where: { Int64($0) != nil }) {
                try await request("POST", "\(path)/comments/\(id.pathEscaped)/replies", ["body": text])
            } else if !thread.isEmpty {
                try await graphQL("mutation($threadId:ID!,$body:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:$threadId,body:$body}){comment{id}}}",
                                  ["threadId": thread, "body": text])
            } else {
                throw PullRequestFailure("Invalid review thread identifier")
            }
        case .gitlab:
            try await request("POST", "\(path)/discussions/\((thread.isEmpty ? comment : thread).pathEscaped)/notes", ["body": text])
        case .gitea:
            if let file = action.path?.trimmed, !file.isEmpty, let line = action.line, line > 0 {
                let entry = giteaEntry(.init(path: file, side: action.side, line: line, body: text))
                try await request("POST", "\(path)/reviews", ["commit_id": detail.target.headSha, "event": "COMMENT", "comments": [entry]])
            } else {
                try await request("POST", "\(repository)/issues/\(number)/comments", ["body": text])
            }
        }
    }
}
