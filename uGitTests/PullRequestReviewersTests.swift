import Foundation
import HostingKit
import Testing
@testable import uGit

/// PR 评审人一览：已请求的人 + 审查记录里各人最新的结论。纯值。
@Suite("PR 评审人一览")
struct PullRequestReviewersTests {
    private func user(_ login: String) -> HostingUser { HostingUser(id: Int64(abs(login.hashValue % 10_000)), login: login) }

    private func review(_ login: String, _ state: HostingComment.ReviewState, _ index: Int) -> HostingComment {
        HostingComment(id: "review-\(index)", kind: .review(state), author: user(login), body: "")
    }

    @Test("同一个人取最后一次明确结论；只评论不覆盖明确结论；普通评论不算")
    func latestDecisiveState() {
        let comments = [
            review("alice", .changesRequested, 1),
            HostingComment(id: "comment-2", author: user("bob"), body: "hi"),
            review("alice", .approved, 3),
            review("alice", .commented, 4),
            review("carol", .commented, 5),
            review("dave", .approved, 6),
            review("dave", .dismissed, 7),
        ]
        let reviewers = PullRequestReviewer.summarize(requested: [], comments: comments, author: "owner")
        #expect(reviewers.map(\.user.login) == ["alice", "carol", "dave"])
        #expect(reviewers.map(\.status) == [.approved, .commented, .dismissed])
    }

    @Test("被重新请求的人显示等待审查；只被请求的人排在后面；作者自己的审查不算（不分大小写）")
    func requestedAndAuthor() {
        let comments = [review("Owner", .commented, 1), review("alice", .approved, 2)]
        let reviewers = PullRequestReviewer.summarize(
            requested: [user("erin"), user("ALICE")],
            comments: comments,
            author: "owner"
        )
        #expect(reviewers.map(\.user.login) == ["ALICE", "erin"])
        #expect(reviewers.map(\.status) == [.requested, .requested])
        #expect(reviewers.allSatisfy { $0.isRequested })
    }

    @Test("名单混着审查过的人（Gitea）：有结论的以结论为准，没审过的才是等待审查")
    func requestedMayIncludeReviewed() {
        let comments = [
            review("alice", .approved, 1),
            review("bob", .changesRequested, 2),
            review("carol", .commented, 3),
            review("dave", .dismissed, 4),
        ]
        let reviewers = PullRequestReviewer.summarize(
            requested: ["alice", "bob", "carol", "dave", "erin"].map(user),
            mayIncludeReviewed: true,
            comments: comments,
            author: "owner"
        )
        #expect(reviewers.map(\.user.login) == ["alice", "bob", "carol", "dave", "erin"])
        #expect(reviewers.map(\.status) == [.approved, .changesRequested, .commented, .dismissed, .requested])
    }

    @Test("名单混着审查过的人、审查记录还没读到：未知，不说成等待审查；名单可靠时照常是等待审查")
    func unknownUntilReviewsLoad() {
        let mixed = PullRequestReviewer.summarize(requested: [user("alice")], mayIncludeReviewed: true, comments: [],
                                                  reviewsLoaded: false, author: nil)
        #expect(mixed.map(\.status) == [.unknown])
        #expect(!mixed[0].isRequested)
        let reliable = PullRequestReviewer.summarize(requested: [user("alice")], comments: [], reviewsLoaded: false, author: nil)
        #expect(reliable.map(\.status) == [.requested])
    }

    @Test("只留了行内评论、没写总结也算评论过；不覆盖明确结论")
    func inlineCommentsOnly() {
        func inline(_ login: String, _ index: Int) -> HostingComment {
            HostingComment(id: "review-comment-\(index)", kind: .reviewComment(path: "a.swift", line: 1), author: user(login), body: "nit")
        }
        let reviewers = PullRequestReviewer.summarize(
            requested: [],
            comments: [inline("alice", 1), review("bob", .approved, 2), inline("bob", 3), inline("owner", 4)],
            author: "owner"
        )
        #expect(reviewers.map(\.user.login) == ["alice", "bob"])
        #expect(reviewers.map(\.status) == [.commented, .approved])
    }
}
