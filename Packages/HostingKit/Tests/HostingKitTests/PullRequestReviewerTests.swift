import Foundation
import Testing
@testable import HostingKit

/// PR 评审人：读已请求的评审人、列候选人、增删。GitHub 与 Gitea 各一组，全部走 `StubServer`。
@Suite("PR 评审人")
struct PullRequestReviewerTests {
    private static func gitHubPull(reviewers: [String]) -> String {
        let users = reviewers.enumerated().map { #"{"id": \#($0.offset + 10), "login": "\#($0.element)", "type": "User"}"# }
        return """
        {"number": 1347, "title": "t", "state": "open", "user": {"id": 1, "login": "octocat"},
         "head": {"ref": "f", "sha": "1111111111111111111111111111111111111111"},
         "base": {"ref": "main", "sha": "2222222222222222222222222222222222222222"},
         "requested_reviewers": [\(users.joined(separator: ","))], "requested_teams": []}
        """
    }

    private static func giteaPull(reviewers: [String]?) -> String {
        let field = reviewers.map { list in
            #", "requested_reviewers": ["# + list.enumerated().map { #"{"id": \#($0.offset + 10), "login": "\#($0.element)"}"# }.joined(separator: ",") + "]"
        } ?? ""
        return """
        {"id": 902, "number": 6, "title": "t", "state": "open", "user": {"id": 7, "login": "jacky"},
         "head": {"ref": "f", "sha": "3333333333333333333333333333333333333333"},
         "base": {"ref": "native", "sha": "2222222222222222222222222222222222222222"}\(field)}
        """
    }

    // MARK: GitHub

    @Test("GitHub：PR 里的 requested_reviewers 解码成评审人；列表接口没有这个字段时为空")
    func gitHubDecodesRequestedReviewers() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World/pulls/1347", body: Self.gitHubPull(reviewers: ["hubot", "monalisa"]))
        let pull = try await TestEndpoints.gitHubClient(server).pullRequest(owner: "octocat", name: "Hello-World", number: 1347)
        #expect(pull.requestedReviewers.map(\.login) == ["hubot", "monalisa"])

        server.on("PATCH", "/repos/octocat/Hello-World/pulls/1348", fixture: "github/pull-closed.json")
        let closed = try await TestEndpoints.gitHubClient(server).setPullRequestOpen(owner: "octocat", name: "Hello-World", number: 1348, isOpen: false)
        #expect(closed.requestedReviewers.isEmpty)
    }

    @Test("GitHub 候选人：先取协作者；没权限（403）时退回可指派的人")
    func gitHubCandidates() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World/collaborators", body: #"[{"id": 1, "login": "octocat"}, {"id": 2, "login": "hubot"}]"#)
        let client = TestEndpoints.gitHubClient(server)
        #expect(try await client.reviewerCandidates(owner: "octocat", name: "Hello-World").map(\.login) == ["octocat", "hubot"])
        #expect(server.requests(to: "/repos/octocat/Hello-World/collaborators").first?.query["per_page"] == "100")

        server.on("GET", "/repos/octocat/Hello-World/collaborators", status: 403, body: #"{"message": "Must have push access"}"#)
        server.on("GET", "/repos/octocat/Hello-World/assignees", body: #"[{"id": 3, "login": "monalisa"}]"#)
        #expect(try await client.reviewerCandidates(owner: "octocat", name: "Hello-World").map(\.login) == ["monalisa"])
    }

    @Test("GitHub 增删：先 DELETE 再 POST requested_reviewers，body 是 reviewers 数组；用最后一次响应里的 PR")
    func gitHubUpdate() async throws {
        let server = StubServer()
        let path = "/repos/octocat/Hello-World/pulls/1347/requested_reviewers"
        server.on("DELETE", path, body: Self.gitHubPull(reviewers: []))
        server.on("POST", path, status: 201, body: Self.gitHubPull(reviewers: ["monalisa"]))
        let updated = try await TestEndpoints.gitHubClient(server)
            .updateRequestedReviewers(owner: "octocat", name: "Hello-World", number: 1347, adding: ["monalisa"], removing: ["hubot"])
        #expect(updated.requestedReviewers.map(\.login) == ["monalisa"])
        let requests = server.requests(to: path)
        #expect(requests.map(\.method) == ["DELETE", "POST"])
        #expect(requests[0].jsonBody?["reviewers"] as? [String] == ["hubot"])
        #expect(requests[1].jsonBody?["reviewers"] as? [String] == ["monalisa"])
    }

    @Test("GitHub：请求审查被拒（比如请了 PR 作者）时抛 422 带平台原话")
    func gitHubUpdateRejected() async throws {
        let server = StubServer()
        server.on("POST", "/repos/octocat/Hello-World/pulls/1347/requested_reviewers", status: 422,
                  body: #"{"message": "Review cannot be requested from pull request author."}"#)
        await #expect(throws: HostingError.http(status: 422, message: "Review cannot be requested from pull request author.")) {
            _ = try await TestEndpoints.gitHubClient(server)
                .updateRequestedReviewers(owner: "octocat", name: "Hello-World", number: 1347, adding: ["octocat"], removing: [])
        }
    }

    // MARK: Gitea

    @Test("Gitea：requested_reviewers 解码；旧版没有这个字段时为空")
    func giteaDecodesRequestedReviewers() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls/6", body: Self.giteaPull(reviewers: ["alice"]))
        let client = TestEndpoints.giteaClient(server)
        #expect(try await client.pullRequest(owner: "jacky", name: "uGit", number: 6).requestedReviewers.map(\.login) == ["alice"])

        server.on("GET", "/api/v1/repos/jacky/uGit/pulls/6", body: Self.giteaPull(reviewers: nil))
        #expect(try await client.pullRequest(owner: "jacky", name: "uGit", number: 6).requestedReviewers.isEmpty)
    }

    @Test("Gitea 候选人：GET repos/{o}/{r}/reviewers")
    func giteaCandidates() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/reviewers", body: #"[{"id": 1, "login": "alice"}, {"id": 2, "username": "bob"}]"#)
        let logins = try await TestEndpoints.giteaClient(server).reviewerCandidates(owner: "jacky", name: "uGit").map(\.login)
        #expect(logins == ["alice", "bob"])
    }

    @Test("Gitea 增删：DELETE / POST requested_reviewers 不返回 PR，最后重读一次")
    func giteaUpdate() async throws {
        let server = StubServer()
        let path = "/api/v1/repos/jacky/uGit/pulls/6/requested_reviewers"
        server.on("DELETE", path, status: 204, body: "")
        server.on("POST", path, status: 201, body: "[]")
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls/6", body: Self.giteaPull(reviewers: ["bob"]))
        let updated = try await TestEndpoints.giteaClient(server)
            .updateRequestedReviewers(owner: "jacky", name: "uGit", number: 6, adding: ["bob"], removing: ["alice"])
        #expect(updated.requestedReviewers.map(\.login) == ["bob"])
        let requests = server.requests(to: path)
        #expect(requests.map(\.method) == ["DELETE", "POST"])
        #expect(requests[0].jsonBody?["reviewers"] as? [String] == ["alice"])
        #expect(requests[1].jsonBody?["reviewers"] as? [String] == ["bob"])
        #expect(requests[1].header("Authorization") == "token gitea-pat")
    }

    // MARK: Gitea：requested_reviewers 里混着审查过的人

    private static let giteaReviews = "/api/v1/repos/jacky/uGit/pulls/6/reviews"

    private static func giteaReview(_ id: Int, _ login: String, _ state: String, at time: String, dismissed: Bool = false) -> String {
        """
        {"id": \(id), "user": {"id": \(id), "login": "\(login)"}, "state": "\(state)", "body": "", "dismissed": \(dismissed),
         "comments_count": 0, "submitted_at": "2026-12-25T\(time)Z", "updated_at": "2026-12-25T\(time)Z"}
        """
    }

    @Test("Gitea：审查过的人（批准 / 要求修改 / 只评论）不算还在等；没审的、批准后又被重新请求的还在")
    func giteaDropsReviewed() async throws {
        let server = StubServer()
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls/6", body: Self.giteaPull(reviewers: ["approver", "objector", "talker", "again", "Waiting"]))
        server.on("GET", Self.giteaReviews, body: "[" + [
            Self.giteaReview(1, "approver", "APPROVED", at: "08:18:04"),
            Self.giteaReview(2, "objector", "REQUEST_CHANGES", at: "08:18:05"),
            Self.giteaReview(3, "talker", "COMMENT", at: "08:18:06"),
            Self.giteaReview(4, "again", "APPROVED", at: "08:18:07"),
            Self.giteaReview(5, "waiting", "REQUEST_REVIEW", at: "08:18:08"),
            Self.giteaReview(6, "again", "REQUEST_REVIEW", at: "08:18:09"),
        ].joined(separator: ",") + "]")
        let pull = try await TestEndpoints.giteaClient(server).pullRequest(owner: "jacky", name: "uGit", number: 6)
        #expect(pull.requestedReviewers.map(\.login) == ["again", "Waiting"])
        #expect(!pull.requestedReviewersMayIncludeReviewed)
    }

    @Test("Gitea：每人最新一条按 updated_at 取、相同取 id 大的；被驳回的和没提交的不算")
    func giteaLatestReview() throws {
        let json = "[" + [
            // 草稿先建（id 小）、请求之后才提交：以提交为准。
            Self.giteaReview(1, "drafted", "APPROVED", at: "10:00:00"),
            Self.giteaReview(2, "drafted", "REQUEST_REVIEW", at: "09:00:00"),
            Self.giteaReview(3, "tie", "APPROVED", at: "09:00:00"),
            Self.giteaReview(4, "tie", "REQUEST_REVIEW", at: "09:00:00"),
            Self.giteaReview(5, "dismissed", "REQUEST_REVIEW", at: "08:00:00"),
            Self.giteaReview(6, "dismissed", "APPROVED", at: "09:00:00", dismissed: true),
            Self.giteaReview(7, "pending", "REQUEST_REVIEW", at: "08:00:00"),
            Self.giteaReview(8, "pending", "PENDING", at: "09:00:00"),
        ].joined(separator: ",") + "]"
        let reviews = try JSONCoding.decode([GiteaDTO.Review].self, from: Data(json.utf8))
        let users = ["drafted", "tie", "dismissed", "pending"].map { HostingUser(id: 0, login: $0) }
        #expect(GiteaClient.pendingReviewers(users, reviews: reviews).map(\.login) == ["tie", "dismissed", "pending"])
    }

    @Test("Gitea：审查记录读不到时名单原样留着并标明没筛过；列表接口也标明；没有评审人时不多发请求")
    func giteaUnresolved() async throws {
        let server = StubServer()
        let client = TestEndpoints.giteaClient(server)
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls/6", body: Self.giteaPull(reviewers: ["alice"]))
        server.on("GET", Self.giteaReviews, status: 404, body: "{}")
        let failed = try await client.pullRequest(owner: "jacky", name: "uGit", number: 6)
        #expect(failed.requestedReviewers.map(\.login) == ["alice"])
        #expect(failed.requestedReviewersMayIncludeReviewed)

        server.on("GET", "/api/v1/repos/jacky/uGit/pulls", body: "[\(Self.giteaPull(reviewers: ["alice"]))]")
        let listed = try await client.openPullRequests(owner: "jacky", name: "uGit")
        #expect(listed.map(\.requestedReviewersMayIncludeReviewed) == [true])

        let before = server.requests(to: Self.giteaReviews).count
        server.on("GET", "/api/v1/repos/jacky/uGit/pulls/6", body: Self.giteaPull(reviewers: []))
        let empty = try await client.pullRequest(owner: "jacky", name: "uGit", number: 6)
        #expect(!empty.requestedReviewersMayIncludeReviewed)
        #expect(server.requests(to: Self.giteaReviews).count == before)
    }

    @Test("GitHub：名单本来就只有还没审的人，不标、不多查审查记录")
    func gitHubListIsReliable() async throws {
        let server = StubServer()
        server.on("GET", "/repos/octocat/Hello-World/pulls/1347", body: Self.gitHubPull(reviewers: ["hubot"]))
        let pull = try await TestEndpoints.gitHubClient(server).pullRequest(owner: "octocat", name: "Hello-World", number: 1347)
        #expect(!pull.requestedReviewersMayIncludeReviewed)
        #expect(server.requests.count == 1)
    }
}
