import Foundation
import GitKit
import HostingKit
import Testing
@testable import uGit

/// PR 证据（docs/branch-cleanup.md §2.1 第 5 步）：只认 head 在本仓库的 PR，同一分支多个已合并 PR 取最后合并的。
@Suite("清理的 PR 证据")
@MainActor
struct CleanupPullRequestsTests {
    private static let owner = HostingUser(id: 1, login: "uozi")
    private static let own = HostingRepository(owner: owner, name: "lumen")
    private static let fork = HostingRepository(owner: HostingUser(id: 2, login: "someone"), name: "lumen")

    private func pr(_ number: Int, head: String, sha: String, state: HostingPullRequest.State, repository: HostingRepository? = own,
                    mergedAt: Date? = nil) -> HostingPullRequest {
        HostingPullRequest(number: number, title: "#\(number)", state: state,
                           head: HostingPullRequestRef(ref: head, sha: sha, repository: repository),
                           base: HostingPullRequestRef(ref: "main", sha: "base", repository: Self.own), mergedAt: mergedAt)
    }

    @Test("open PR 标记分支；已合并的取最后合并的 head；fork 与 head 仓库已删的 PR 不算；仓库名不分大小写")
    func signals() {
        let open = [
            pr(1, head: "feature/a", sha: "a1", state: .open),
            pr(2, head: "main", sha: "f1", state: .open, repository: Self.fork),
        ]
        let closed = [
            pr(3, head: "feature/b", sha: "b-old", state: .merged, mergedAt: Date(timeIntervalSince1970: 100)),
            pr(4, head: "feature/b", sha: "b-new", state: .merged, mergedAt: Date(timeIntervalSince1970: 200)),
            pr(5, head: "feature/c", sha: "c1", state: .closed),
            pr(6, head: "feature/d", sha: "d1", state: .merged, repository: nil),
        ]
        let signals = CleanupPullRequests.signals(open: open, closed: closed, owner: "UOZI", name: "Lumen")
        #expect(signals["feature/a"] == GitCleanupHostingSignal(hasOpenPullRequest: true))
        #expect(signals["feature/b"] == GitCleanupHostingSignal(mergedPullRequestHead: "b-new"))
        #expect(signals["main"] == nil)
        #expect(signals["feature/c"] == nil)
        #expect(signals["feature/d"] == nil)
    }

    @Test("联网扫描：压缩合并后 main 又改了同一段（git 判不出）靠已合并的 PR 判可清理；有 open PR 的分支保留")
    func scanUsesPullRequests() async throws {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("lumen")
        try await fixture.commit(["lines.txt": "a\nb\nc\n"], message: "base", in: repo)
        // feature 两个提交，压缩合并进 main，之后 main 又改了同一行：cherry 与 merge-tree 都判不出来。
        try await fixture.git("switch", "--quiet", "-c", "feature", in: repo)
        try await fixture.commit(["lines.txt": "a\nB\nc\n"], message: "b", in: repo)
        try await fixture.commit(["lines.txt": "a\nB\nC\n"], message: "c", in: repo)
        let featureSHA = try await fixture.git("rev-parse", "HEAD", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        try await fixture.git("merge", "--quiet", "--squash", "feature", in: repo)
        try await fixture.git("commit", "--quiet", "-m", "feature (#7)", in: repo)
        try await fixture.commit(["lines.txt": "a\nBB\nC\n"], message: "tweak", in: repo)
        // again：PR 合并之后又推了新提交；接口给的 head 是分支现在的 tip，不能当成「已合并」。
        try await fixture.git("switch", "--quiet", "-c", "again", in: repo)
        try await fixture.commit(["again.txt": "1\n"], message: "again 1", in: repo)
        let againMerged = try await fixture.git("rev-parse", "HEAD", in: repo)
        try await fixture.commit(["again.txt": "2\n"], message: "again 2", in: repo)
        let againNow = try await fixture.git("rev-parse", "HEAD", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        try await fixture.git("switch", "--quiet", "-c", "wip", in: repo)
        try await fixture.commit(["w.txt": "w\n"], message: "wip", in: repo)
        let wipSHA = try await fixture.git("rev-parse", "HEAD", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        try await fixture.git("remote", "add", "origin", "https://git.example.com/lin.xiao/lumen.git", in: repo)

        let stub = HostingStub()
        let repoJSON = #"{"id": 9, "name": "lumen", "full_name": "lin.xiao/lumen", "owner": {"id": 1, "login": "lin.xiao"}}"#
        func pull(_ number: Int, head: String, sha: String, merged: Bool) -> String {
            """
            {"id": \(number), "number": \(number), "title": "#\(number)", "state": "\(merged ? "closed" : "open")", "merged": \(merged),
             "merged_at": \(merged ? "\"2026-11-20T10:00:00+08:00\"" : "null"),
             "head": {"ref": "\(head)", "sha": "\(sha)", "repo": \(repoJSON)},
             "base": {"ref": "main", "sha": "x", "repo": \(repoJSON)}}
            """
        }
        let open = "[\(pull(2, head: "wip", sha: wipSHA, merged: false))]"
        let closed = "[\(pull(1, head: "feature", sha: featureSHA, merged: true)), \(pull(3, head: "again", sha: againNow, merged: true))]"
        let refs = """
        [{"ref": "refs/pull/1/head", "object": {"sha": "\(featureSHA)"}}, {"ref": "refs/pull/3/head", "object": {"sha": "\(againMerged)"}}]
        """
        stub.fallback { request in
            if request.url.path.hasSuffix("/repos/lin.xiao/lumen/git/refs/pull") { return (200, Data(refs.utf8)) }
            guard request.url.path.hasSuffix("/repos/lin.xiao/lumen/pulls") else { return nil }
            let state = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "state" }?.value
            return (200, Data((state == "open" ? open : closed).utf8))
        }
        let accounts = AccountStore(defaults: fixture.defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        try accounts.upsert(HostingAccount(endpoint: HostingEndpoint.gitea("https://git.example.com")!, login: "lin.xiao", id: 1,
                                           token: "test-token-not-real"))
        let hosting = HostingServices(accounts: accounts, clientConfiguration: stub.configuration, oauthInfo: nil)

        let target = CleanupScanService.Target(path: repo.path, title: "lumen")
        let offline = await CleanupScanService.scan(target, options: .init(), client: fixture.environment.client,
                                                    fetch: CleanupScanService.noFetch)
        #expect(offline.pullRequests == .skipped)
        #expect(offline.scan?.branches.first { $0.branch.name == "feature" }?.verdict == .keep)

        let online = await CleanupScanService.scan(target, options: .init(fetch: true, pullRequests: .hosting(hosting)),
                                                   client: fixture.environment.client, fetch: CleanupScanService.noFetch)
        #expect(online.pullRequests == .used, "\(online.pullRequests)")
        let feature = try #require(online.scan?.branches.first { $0.branch.name == "feature" })
        #expect(feature.verdict == .safe)
        #expect(feature.reasons == [.pullRequestMerged])
        let again = try #require(online.scan?.branches.first { $0.branch.name == "again" })
        #expect(again.verdict == .keep)
        #expect(!again.reasons.contains(.pullRequestMerged), "合并后又有新提交，不算已合并")
        let wip = try #require(online.scan?.branches.first { $0.branch.name == "wip" })
        #expect(wip.verdict == .keep)
        #expect(wip.reasons.first == .openPullRequest)
    }
}
