import Foundation
import Testing
@testable import HostingKit

/// PR 对话（评论 / 审查）、回复、合并、关闭与重新打开；GitHub 与 Gitea 各一组，全部走 `StubServer`。
@Suite("PR 对话与合并：GitHub")
struct GitHubPullRequestConversationTests {
    private let pull = "/repos/octocat/Hello-World/pulls/1347"
    private let issue = "/repos/octocat/Hello-World/issues/1347"

    @Test("对话：普通评论 + 审查结论 + 行内评论按时间排；没正文的 COMMENTED、PENDING 不出现")
    func conversation() async throws {
        let server = StubServer()
        server.on("GET", "\(issue)/comments", fixture: "github/issue-comments.json")
        server.on("GET", "\(pull)/reviews", fixture: "github/reviews.json")
        server.on("GET", "\(pull)/comments", fixture: "github/review-comments.json")

        let comments = try await TestEndpoints.gitHubClient(server).pullRequestComments(owner: "octocat", name: "Hello-World", number: 1347)
        #expect(comments.map(\.id) == ["comment-101", "review-comment-201", "review-comment-202", "review-81", "comment-103", "review-82"])
        #expect(comments[0].kind == .comment)
        #expect(comments[0].author?.login == "hubot")
        #expect(comments[0].author?.kind == .bot)
        #expect(comments[0].body == "看起来不错，**合并前**再跑一次 CI。")
        #expect(comments[0].createdAt == Date.iso("2024-05-02T09:00:00Z"))
        #expect(comments[0].htmlURL?.absoluteString == "https://github.com/octocat/Hello-World/pull/1347#issuecomment-101")
        #expect(comments[1].kind == .reviewComment(path: "Sources/App/Main.swift", line: 42))
        #expect(comments[2].kind == .reviewComment(path: "README.md", line: 7), "line 为 null 时用 original_line")
        #expect(comments[3].kind == .review(.changesRequested))
        #expect(comments[3].body == "命名再想想。")
        #expect(comments[5].kind == .review(.approved))
        #expect(comments[5].body.isEmpty)
        #expect(Set(comments.map(\.id)).count == comments.count)
        #expect(server.requests(to: "\(issue)/comments").first?.query["per_page"] == "100")
    }

    @Test("审查接口读不到时只显示普通评论；普通评论读不到就抛；401 不吞")
    func conversationPartialFailures() async throws {
        let server = StubServer()
        server.on("GET", "\(issue)/comments", fixture: "github/issue-comments.json")
        server.on("GET", "\(pull)/reviews", status: 500, body: "{}")
        server.on("GET", "\(pull)/comments", status: 404, fixture: "github/error-not-found.json")
        let client = TestEndpoints.gitHubClient(server)
        let comments = try await client.pullRequestComments(owner: "octocat", name: "Hello-World", number: 1347)
        #expect(comments.map(\.id) == ["comment-101", "comment-103"])

        server.on("GET", "\(pull)/reviews", status: 401, fixture: "github/error-bad-credentials.json")
        await #expect(throws: HostingError.unauthorized(message: "Bad credentials")) {
            _ = try await client.pullRequestComments(owner: "octocat", name: "Hello-World", number: 1347)
        }

        server.on("GET", "\(pull)/reviews", fixture: "github/reviews.json")
        server.on("GET", "\(issue)/comments", status: 404, fixture: "github/error-not-found.json")
        await #expect(throws: HostingError.notFound) {
            _ = try await client.pullRequestComments(owner: "octocat", name: "Hello-World", number: 1347)
        }
    }

    @Test("回复：POST issues/{n}/comments，请求体只有 body；token 权限不够时带平台原话抛 forbidden")
    func createComment() async throws {
        let server = StubServer()
        server.on("POST", "\(issue)/comments", status: 201, fixture: "github/issue-comment-created.json")
        let client = TestEndpoints.gitHubClient(server)
        let created = try await client.createPullRequestComment(owner: "octocat", name: "Hello-World", number: 1347, body: "LGTM")
        #expect(created.id == "comment-104")
        #expect(created.body == "LGTM")
        #expect(created.author?.login == "octocat")
        let request = try #require(server.requests(to: "\(issue)/comments").first)
        #expect(request.method == "POST")
        #expect(request.jsonBody?["body"] as? String == "LGTM")
        #expect(request.jsonBody?.count == 1)
        #expect(request.header("Authorization") == "Bearer gho_test")

        server.on("POST", "\(issue)/comments", status: 403, fixture: "github/error-missing-scope.json")
        await #expect(throws: HostingError.forbidden(message: "Resource not accessible by integration")) {
            _ = try await client.createPullRequestComment(owner: "octocat", name: "Hello-World", number: 1347, body: "x")
        }
    }

    @Test("合并：PUT pulls/{n}/merge 带 merge_method 与期望的 head sha；405 / 409 带平台原话")
    func merge() async throws {
        let server = StubServer()
        server.on("PUT", "\(pull)/merge", fixture: "github/merge-success.json")
        let client = TestEndpoints.gitHubClient(server)
        try await client.mergePullRequest(owner: "octocat", name: "Hello-World", number: 1347,
                                          MergePullRequestRequest(method: .squash, expectedHeadSHA: "aaaaaaa"))
        let body = try #require(server.requests(to: "\(pull)/merge").first?.jsonBody)
        #expect(body["merge_method"] as? String == "squash")
        #expect(body["sha"] as? String == "aaaaaaa")
        #expect(body.count == 2)

        try await client.mergePullRequest(owner: "octocat", name: "Hello-World", number: 1347, MergePullRequestRequest(method: .rebase))
        let second = try #require(server.requests(to: "\(pull)/merge").last?.jsonBody)
        #expect(second["merge_method"] as? String == "rebase")
        #expect(second["sha"] == nil, "没给期望 sha 时不发这个字段")

        server.on("PUT", "\(pull)/merge", status: 405, fixture: "github/error-not-mergeable.json")
        await #expect(throws: HostingError.http(status: 405, message: "Pull Request is not mergeable")) {
            try await client.mergePullRequest(owner: "octocat", name: "Hello-World", number: 1347, MergePullRequestRequest())
        }
        server.on("PUT", "\(pull)/merge", status: 409, fixture: "github/error-head-modified.json")
        await #expect(throws: HostingError.http(status: 409, message: "Head branch was modified. Review and try the merge again.")) {
            try await client.mergePullRequest(owner: "octocat", name: "Hello-World", number: 1347, MergePullRequestRequest())
        }
    }

    @Test("关闭 / 重新打开：PATCH pulls/{n} 的 state，返回更新后的 PR")
    func closeAndReopen() async throws {
        let server = StubServer()
        server.on("PATCH", "/repos/octocat/Hello-World/pulls/1348", fixture: "github/pull-closed.json")
        let client = TestEndpoints.gitHubClient(server)
        let closed = try await client.setPullRequestOpen(owner: "octocat", name: "Hello-World", number: 1348, isOpen: false)
        #expect(closed.state == .closed)
        #expect(closed.mergeability == nil, "已关闭的 PR 不谈能不能合并")
        #expect(server.requests.last?.jsonBody?["state"] as? String == "closed")

        server.on("PATCH", "/repos/octocat/Hello-World/pulls/1348", fixture: "github/pull-open-detail.json")
        let reopened = try await client.setPullRequestOpen(owner: "octocat", name: "Hello-World", number: 1348, isOpen: true)
        #expect(reopened.state == .open)
        #expect(server.requests.last?.jsonBody?["state"] as? String == "open")
    }

    @Test("改标题 / 正文：PATCH pulls/{n} 只带给了的字段，返回更新后的 PR；无权限时抛 403")
    func updateTitleAndBody() async throws {
        let server = StubServer()
        let path = "/repos/octocat/Hello-World/pulls/1348"
        server.on("PATCH", path, fixture: "github/pull-edited.json")
        let client = TestEndpoints.gitHubClient(server)
        let updated = try await client.updatePullRequest(
            owner: "octocat", name: "Hello-World", number: 1348,
            UpdatePullRequestRequest(title: "feat: 改过的标题", body: "改过的正文\n\n- [x] 写测试")
        )
        #expect(updated.title == "feat: 改过的标题")
        #expect(updated.body == "改过的正文\n\n- [x] 写测试")
        #expect(updated.state == .open)
        let both = try #require(server.requests(to: path).last?.jsonBody)
        #expect(both.count == 2)
        #expect(both["title"] as? String == "feat: 改过的标题")
        #expect(both["body"] as? String == "改过的正文\n\n- [x] 写测试")

        _ = try await client.updatePullRequest(owner: "octocat", name: "Hello-World", number: 1348, UpdatePullRequestRequest(body: "只改正文"))
        let bodyOnly = try #require(server.requests(to: path).last?.jsonBody)
        #expect(bodyOnly.count == 1, "没给的标题不发，平台上保持原样")
        #expect(bodyOnly["body"] as? String == "只改正文")

        server.on("PATCH", path, status: 403, fixture: "github/error-forbidden.json")
        await #expect(throws: HostingError.self) {
            try await client.updatePullRequest(owner: "octocat", name: "Hello-World", number: 1348, UpdatePullRequestRequest(title: "x"))
        }
    }

    @Test("能否合并：详情接口的 mergeable_state 映射；列表接口没有这两个字段时为 nil")
    func mergeability() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World/pulls/1348", fixture: "github/pull-open-detail.json")
        let detail = try await TestEndpoints.gitHubClient(server).pullRequest(owner: "octocat", name: "Hello-World", number: 1348)
        #expect(detail.mergeability == .mergeable)

        func state(_ fields: String) throws -> HostingPullRequest.Mergeability? {
            let json = """
            { "number": 1, "title": "t", "state": "open", \(fields)
              "head": { "ref": "a", "sha": "1" }, "base": { "ref": "b", "sha": "2" } }
            """
            return try JSONCoding.decode(GitHubDTO.PullRequest.self, from: Data(json.utf8)).model.mergeability
        }
        #expect(try state("") == nil)
        #expect(try state(#""mergeable": null, "mergeable_state": "unknown","#) == .unknown)
        #expect(try state(#""mergeable": false, "mergeable_state": "dirty","#) == .conflicting)
        #expect(try state(#""mergeable": true, "mergeable_state": "blocked","#) == .blocked)
        #expect(try state(#""mergeable": true, "mergeable_state": "behind","#) == .behind)
        #expect(try state(#""mergeable": true, "mergeable_state": "unstable","#) == .unstable)
        #expect(try state(#""mergeable": true, "mergeable_state": "has_hooks","#) == .mergeable)
        #expect(try state(#""mergeable": false, "mergeable_state": "draft","#) == .draft)
        #expect(try state(#""mergeable": true,"#) == .mergeable, "只有 mergeable（GHES 旧版）")
    }

    @Test("仓库允许的合并方式：按 allow_* 开关；没返回时为 nil")
    func mergeMethods() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World", fixture: "github/repo-detail.json")
        let repo = try await TestEndpoints.gitHubClient(server).repository(owner: "octocat", name: "Hello-World")
        #expect(repo.mergeMethods == [.merge, .squash])
        #expect(repo.parent?.mergeMethods == nil)
    }
}

@Suite("PR 对话与合并：Gitea")
struct GiteaPullRequestConversationTests {
    private let pull = "/api/v1/repos/jacky/uGit/pulls/6"
    private let issue = "/api/v1/repos/jacky/uGit/issues/6"

    @Test("对话：普通评论 + 审查 + 该审查的行内评论；REQUEST_REVIEW、没正文的 COMMENT 不出现")
    func conversation() async throws {
        let server = StubServer()
        server.on("GET", "\(issue)/comments", fixture: "gitea/comments.json")
        server.on("GET", "\(pull)/reviews", fixture: "gitea/reviews.json")
        server.on("GET", "\(pull)/reviews/12/comments", fixture: "gitea/review-comments.json")

        let comments = try await TestEndpoints.giteaClient(server).pullRequestComments(owner: "jacky", name: "uGit", number: 6)
        #expect(comments.map(\.id) == ["comment-31", "review-comment-33", "review-13", "comment-35"])
        #expect(comments[0].body == "先合 `native` 再说。")
        #expect(comments[0].author?.login == "jacky")
        #expect(comments[1].kind == .reviewComment(path: "uGit/Core/Model.swift", line: 18))
        #expect(comments[2].kind == .review(.approved))
        #expect(comments[2].body == "可以合了")
        #expect(comments[3].author?.login == "bot", "旧版只有 username")
        #expect(server.requests(to: "\(pull)/reviews/13/comments").isEmpty, "comments_count 为 0 的审查不请求行内评论")
        #expect(server.requests(to: "\(issue)/comments").first?.header("Authorization") == "token gitea-pat")
    }

    @Test("审查接口不存在（旧版 Gitea）时只显示普通评论")
    func conversationWithoutReviews() async throws {
        let server = StubServer()
        server.on("GET", "\(issue)/comments", fixture: "gitea/comments.json")
        server.on("GET", "\(pull)/reviews", status: 404, fixture: "gitea/error-404.json")
        let comments = try await TestEndpoints.giteaClient(server).pullRequestComments(owner: "jacky", name: "uGit", number: 6)
        #expect(comments.map(\.id) == ["comment-31", "comment-35"])
    }

    @Test("回复：POST issues/{index}/comments")
    func createComment() async throws {
        let server = StubServer()
        server.on("POST", "\(issue)/comments", status: 201, fixture: "gitea/comment-created.json")
        let created = try await TestEndpoints.giteaClient(server).createPullRequestComment(owner: "jacky", name: "uGit", number: 6, body: "收到")
        #expect(created.id == "comment-36")
        #expect(created.body == "收到")
        let body = try #require(server.requests(to: "\(issue)/comments").first?.jsonBody)
        #expect(body["body"] as? String == "收到")
        #expect(body.count == 1)
    }

    @Test("合并：POST pulls/{index}/merge，字段名是大写的 Do；405 带平台原话")
    func merge() async throws {
        let server = StubServer()
        server.on("POST", "\(pull)/merge", status: 200, body: "")
        let client = TestEndpoints.giteaClient(server)
        try await client.mergePullRequest(owner: "jacky", name: "uGit", number: 6,
                                          MergePullRequestRequest(method: .rebase, expectedHeadSHA: "3333333333333333333333333333333333333333"))
        let body = try #require(server.requests(to: "\(pull)/merge").first?.jsonBody)
        #expect(body["Do"] as? String == "rebase")
        #expect(body["head_commit_id"] as? String == "3333333333333333333333333333333333333333")
        #expect(body.count == 2)

        try await client.mergePullRequest(owner: "jacky", name: "uGit", number: 6, MergePullRequestRequest(method: .squash))
        let second = try #require(server.requests(to: "\(pull)/merge").last?.jsonBody)
        #expect(second["Do"] as? String == "squash")
        #expect(second.count == 1)

        server.on("POST", "\(pull)/merge", status: 405, fixture: "gitea/error-405.json")
        await #expect(throws: HostingError.http(status: 405, message: "Please try again later")) {
            try await client.mergePullRequest(owner: "jacky", name: "uGit", number: 6, MergePullRequestRequest())
        }
    }

    @Test("关闭 / 重新打开：PATCH pulls/{index} 的 state")
    func closeAndReopen() async throws {
        let server = StubServer()
        server.on("PATCH", pull, fixture: "gitea/pull-closed.json")
        let client = TestEndpoints.giteaClient(server)
        let closed = try await client.setPullRequestOpen(owner: "jacky", name: "uGit", number: 6, isOpen: false)
        #expect(closed.state == .closed)
        #expect(closed.mergeability == nil)
        #expect(server.requests(to: pull).last?.jsonBody?["state"] as? String == "closed")

        server.on("PATCH", pull, fixture: "gitea/pull-open.json")
        let reopened = try await client.setPullRequestOpen(owner: "jacky", name: "uGit", number: 6, isOpen: true)
        #expect(reopened.state == .open)
        #expect(reopened.mergeability == .mergeable)
        #expect(server.requests.last?.jsonBody?["state"] as? String == "open")
    }

    @Test("改标题 / 正文：PATCH /api/v1/…/pulls/{index}，只带给了的字段")
    func updateTitleAndBody() async throws {
        let server = StubServer()
        server.on("PATCH", pull, fixture: "gitea/pull-edited.json")
        let client = TestEndpoints.giteaClient(server)
        let updated = try await client.updatePullRequest(owner: "jacky", name: "uGit", number: 6, UpdatePullRequestRequest(title: "feat: 改过的标题"))
        #expect(updated.title == "feat: 改过的标题")
        #expect(updated.body == "改过的正文\n\n- [x] 写测试")
        let titleOnly = try #require(server.requests(to: pull).last?.jsonBody)
        #expect(titleOnly.count == 1)
        #expect(titleOnly["title"] as? String == "feat: 改过的标题")

        _ = try await client.updatePullRequest(owner: "jacky", name: "uGit", number: 6, UpdatePullRequestRequest(title: "t", body: "b"))
        let both = try #require(server.requests(to: pull).last?.jsonBody)
        #expect(both["title"] as? String == "t")
        #expect(both["body"] as? String == "b")
    }

    @Test("能否合并与允许的合并方式：mergeable / 草稿；仓库默认方式排最前")
    func mergeabilityAndMethods() async throws {
        let server = StubServer()
        server.on("GET", pull, fixture: "gitea/pull-open.json")
        server.on("GET", "/api/v1/repos/jacky/uGit", fixture: "gitea/repo.json")
        let client = TestEndpoints.giteaClient(server)
        #expect(try await client.pullRequest(owner: "jacky", name: "uGit", number: 6).mergeability == .mergeable)
        let repo = try await client.repository(owner: "jacky", name: "uGit")
        #expect(repo.mergeMethods == [.squash, .merge, .rebase])
        #expect(repo.parent?.mergeMethods == nil)

        func state(_ fields: String) throws -> HostingPullRequest.Mergeability? {
            let json = """
            { "id": 1, "number": 1, "title": "t", "state": "open", \(fields)
              "head": { "ref": "a", "sha": "1" }, "base": { "ref": "b", "sha": "2" } }
            """
            return try JSONCoding.decode(GiteaDTO.PullRequest.self, from: Data(json.utf8)).model.mergeability
        }
        #expect(try state("") == nil)
        #expect(try state(#""mergeable": false,"#) == .conflicting)
        #expect(try state(#""mergeable": false, "draft": true,"#) == .draft)
    }
}
