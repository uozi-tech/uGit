import Foundation
import GitKit
import HostingKit
import Testing
@testable import uGit

/// PR 详情的「提交」「改动文件」（`PullRequestChangesModel`）：真实 git（`UIFixture` 隔离配置），本地裸仓库当 remote。
@Suite("PR：提交与改动文件")
struct PullRequestChangesTests {
    /// 本地仓库 `local`：main：init → main 2（改 a.txt）；feature 从 init 分出：feature 1 → feature 2（f.txt）。
    /// `origin` 是本地裸仓库，推了 main。
    struct Setup {
        var fixture: UIFixture
        var local: URL
        var origin: URL
        var initSHA: String
        var mainHead: String
        var feature1: String
        var featureHead: String
    }

    static func makeSetup() async throws -> Setup {
        let fixture = try UIFixture()
        let local = try await fixture.makeRepository("local")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: local)
        let initSHA = try await fixture.git("rev-parse", "HEAD", in: local)
        try await fixture.git("checkout", "--quiet", "-b", "feature", in: local)
        try await fixture.commit(["f.txt": "1\n"], message: "feature 1", in: local)
        let feature1 = try await fixture.git("rev-parse", "HEAD", in: local)
        try await fixture.commit(["f.txt": "2\n"], message: "feature 2", in: local)
        let featureHead = try await fixture.git("rev-parse", "HEAD", in: local)
        try await fixture.git("checkout", "--quiet", "main", in: local)
        try await fixture.commit(["a.txt": "b\n"], message: "main 2", in: local)
        let mainHead = try await fixture.git("rev-parse", "HEAD", in: local)

        let origin = try fixture.makeDirectory("origin.git")
        try await fixture.git("init", "--quiet", "--bare", "--initial-branch=main", in: origin)
        try await fixture.git("remote", "add", "origin", origin.path, in: local)
        try await fixture.git("push", "--quiet", "origin", "main", in: local)
        return Setup(fixture: fixture, local: local, origin: origin, initSHA: initSHA, mainHead: mainHead,
                     feature1: feature1, featureHead: featureHead)
    }

    static func pullRequest(_ number: Int, head: String, base: String, baseRef: String = "main") -> HostingPullRequest {
        HostingPullRequest(
            number: number,
            title: "PR \(number)",
            head: HostingPullRequestRef(ref: "feature", sha: head),
            base: HostingPullRequestRef(ref: baseRef, sha: base)
        )
    }

    /// 记下每次取了什么；真的到 `repository` 里跑 `git fetch`（本地裸仓库，不走凭据）。
    final class FetchLog {
        var calls: [(remote: String, refspecs: [String])] = []
    }

    static func source(_ setup: Setup, in repository: URL? = nil, log: FetchLog,
                       before: @escaping @MainActor () async -> Void = {}) -> PullRequestChangesModel.Source {
        let client = setup.fixture.environment.client
        let root = repository ?? setup.local
        return PullRequestChangesModel.Source(
            repository: root, client: client, remoteNames: ["origin"], remote: "origin",
            fetch: { remote, refspecs in
                log.calls.append((remote, refspecs))
                await before()
                try await client.fetch(remote: remote, refspecs: refspecs, in: root)
            }
        )
    }

    @Test("提交都在本地：选中就读 base..head 的提交与三点比较的改动文件，不联网")
    func localCommits() async throws {
        let setup = try await Self.makeSetup()
        let log = FetchLog()
        let model = PullRequestChangesModel()
        // base 是 main 2：feature 从 init 分出，三点比较从合并基础算起，不该算进 main 上改的 a.txt。
        model.show(Self.pullRequest(1, head: setup.featureHead, base: setup.mainHead), source: Self.source(setup, log: log))
        await model.waitForLoad()

        #expect(model.range == .init(base: setup.mainHead, head: setup.featureHead))
        #expect(model.history.list.commits.map(\.subject) == ["feature 2", "feature 1"])
        #expect(model.commitCount?.count == 2 && model.commitCount?.isComplete == true)
        #expect(model.files?.map(\.path) == ["f.txt"])
        #expect(model.stats == GitDiffStat(added: 1, removed: 0))
        #expect(log.calls.isEmpty, "提交都在本地时不该去取")
        #expect(model.selectedFilePath == nil, "停在「对话」时不读 diff")

        model.tab = .files
        #expect(model.selectedFilePath == "f.txt", "切到「改动文件」自动选第一个文件")
        model.tab = .commits
        model.history.select(sha: setup.feature1)
        #expect(await UIProbe.waitUntil { model.history.detail.files.map(\.path) == ["f.txt"] })
    }

    @Test("head 变了（新推送）就重读；同一对 sha 重复调用不重读")
    func reloadsOnHeadChange() async throws {
        let setup = try await Self.makeSetup()
        let log = FetchLog()
        let model = PullRequestChangesModel()
        let source = Self.source(setup, log: log)
        model.show(Self.pullRequest(1, head: setup.feature1, base: setup.initSHA), source: source)
        await model.waitForLoad()
        #expect(model.history.list.commits.map(\.subject) == ["feature 1"])
        let generation = model.history.list.generation

        model.show(Self.pullRequest(1, head: setup.feature1, base: setup.initSHA), source: source)
        #expect(model.phase == .ready(.init(base: setup.initSHA, head: setup.feature1)))
        #expect(model.history.list.generation == generation, "同一对 sha 不该重读")

        model.show(Self.pullRequest(1, head: setup.featureHead, base: setup.initSHA), source: source)
        #expect(model.files == nil, "head 变了先清掉旧的")
        await model.waitForLoad()
        #expect(model.history.list.commits.map(\.subject) == ["feature 2", "feature 1"])
        #expect(model.target?.head == setup.featureHead)
    }

    @Test("本地缺 head：停在「对话」不联网；打开「提交」才取 refs/pull/N/head，只进 FETCH_HEAD、不建分支")
    func fetchesMissingHead() async throws {
        let setup = try await Self.makeSetup()
        // 另一个人从 init 分出两个提交，推到 origin 的 refs/pull/7/head（本地没有这些对象）。
        let author = try await setup.fixture.makeRepository("author")
        try await setup.fixture.git("fetch", "--quiet", setup.origin.path, "main", in: author)
        try await setup.fixture.git("checkout", "--quiet", "-b", "topic", setup.initSHA, in: author)
        try await setup.fixture.commit(["t.txt": "1\n"], message: "topic 1", in: author)
        try await setup.fixture.commit(["t.txt": "2\n", "a.txt": "topic\n"], message: "topic 2", in: author)
        let topicHead = try await setup.fixture.git("rev-parse", "HEAD", in: author)
        try await setup.fixture.git("push", "--quiet", setup.origin.path, "HEAD:refs/pull/7/head", in: author)
        let client = setup.fixture.environment.client
        #expect(try await client.resolveCommit(topicHead, in: setup.local) == nil)

        let log = FetchLog()
        let model = PullRequestChangesModel()
        model.show(Self.pullRequest(7, head: topicHead, base: setup.initSHA), source: Self.source(setup, log: log))
        await model.waitForLoad()
        #expect(model.phase == .missing)
        #expect(log.calls.isEmpty, "停在「对话」时不联网")
        #expect(model.commitCount == nil)

        model.tab = .commits
        await model.waitForLoad()
        #expect(log.calls.map(\.refspecs) == [["refs/pull/7/head"]])
        #expect(log.calls.first?.remote == "origin")
        #expect(model.range == .init(base: setup.initSHA, head: topicHead))
        #expect(model.history.list.commits.map(\.subject) == ["topic 2", "topic 1"])
        #expect(Set(model.files?.map(\.path) ?? []) == ["a.txt", "t.txt"])
        let branches = try await setup.fixture.git("for-each-ref", "--format=%(refname)", "refs/heads", in: setup.local)
        #expect(branches.split(separator: "\n").sorted() == ["refs/heads/feature", "refs/heads/main"], "不该建本地分支")
    }

    @Test("取不到（remote 上没有这个 PR 的 ref）：失败带 git 原始输出；推上去后重试成功")
    func fetchFailureAndRetry() async throws {
        let setup = try await Self.makeSetup()
        let author = try await setup.fixture.makeRepository("author")
        try await setup.fixture.git("fetch", "--quiet", setup.origin.path, "main", in: author)
        try await setup.fixture.git("checkout", "--quiet", "-b", "topic", setup.initSHA, in: author)
        try await setup.fixture.commit(["t.txt": "1\n"], message: "topic 1", in: author)
        let topicHead = try await setup.fixture.git("rev-parse", "HEAD", in: author)

        let log = FetchLog()
        let model = PullRequestChangesModel()
        model.tab = .files
        model.show(Self.pullRequest(9, head: topicHead, base: setup.initSHA), source: Self.source(setup, log: log))
        await model.waitForLoad()
        guard case .failed(let message, let detail) = model.phase else {
            Issue.record("应失败，实际 \(model.phase)")
            return
        }
        #expect(message.contains("#9"))
        #expect(!(message + (detail ?? "")).isEmpty)
        #expect(model.files == nil)

        try await setup.fixture.git("push", "--quiet", setup.origin.path, "HEAD:refs/pull/9/head", in: author)
        model.retry()
        await model.waitForLoad()
        #expect(model.range?.head == topicHead)
        #expect(model.files?.map(\.path) == ["t.txt"])
        #expect(model.selectedFilePath == "t.txt", "「改动文件」开着：读到就选第一个文件")
        #expect(log.calls.count == 2)
    }

    @Test("base 的 sha 不在本地时退回 <remote>/<base.ref>")
    func baseFallsBackToTrackingRef() async throws {
        let setup = try await Self.makeSetup()
        try await setup.fixture.git("fetch", "--quiet", "origin", in: setup.local)
        let missing = String(repeating: "0", count: 39) + "1"
        let resolved = try await PullRequestChangesModel.resolve(
            .init(number: 1, head: setup.featureHead, base: missing, baseRef: "main"),
            client: setup.fixture.environment.client, repository: setup.local, remote: "origin")
        #expect(resolved.range == .init(base: setup.mainHead, head: setup.featureHead))
        // 跟踪分支也没有：缺 base，取的时候顺带更新跟踪分支。
        #expect(PullRequestChangesModel.refspecs(
            for: .init(number: 3, head: "h", base: missing, baseRef: "dev"), remote: "origin", head: false, base: true)
            == ["+refs/heads/dev:refs/remotes/origin/dev"])
    }

    @Test("换了 PR 后，前一个 PR 迟到的结果被丢掉")
    func staleResultsIgnored() async throws {
        let setup = try await Self.makeSetup()
        let author = try await setup.fixture.makeRepository("author")
        try await setup.fixture.git("fetch", "--quiet", setup.origin.path, "main", in: author)
        try await setup.fixture.git("checkout", "--quiet", "-b", "topic", setup.initSHA, in: author)
        try await setup.fixture.commit(["t.txt": "1\n"], message: "topic 1", in: author)
        let topicHead = try await setup.fixture.git("rev-parse", "HEAD", in: author)
        try await setup.fixture.git("push", "--quiet", setup.origin.path, "HEAD:refs/pull/5/head", in: author)

        // PR #5 的 fetch 卡在闸门上（不理会取消），期间换到 PR #1；放行后 #5 的结果不能盖掉 #1。
        let gate = FetchGate()
        let log = FetchLog()
        let model = PullRequestChangesModel()
        model.tab = .commits
        model.show(Self.pullRequest(5, head: topicHead, base: setup.initSHA), source: Self.source(setup, log: log) { await gate.wait() })
        #expect(await UIProbe.waitUntil { model.phase == .fetching && gate.isWaiting })

        model.show(Self.pullRequest(1, head: setup.featureHead, base: setup.initSHA), source: Self.source(setup, log: log))
        await model.waitForLoad()
        #expect(model.history.list.commits.map(\.subject) == ["feature 2", "feature 1"])

        gate.open()
        try? await Task.sleep(for: .milliseconds(300))
        #expect(model.target?.number == 1)
        #expect(model.range == .init(base: setup.initSHA, head: setup.featureHead))
        #expect(model.history.list.commits.map(\.subject) == ["feature 2", "feature 1"])
        #expect(model.files?.map(\.path) == ["f.txt"])
    }

    @Test("已合并、源分支还在往前推：按 PR 自己的头提交与分叉点列，不是「0 个提交」，也不混进后来的提交")
    func mergedPullRequest() async throws {
        let setup = try await Self.makeSetup()
        // feature 合并进 main 后又推了一个提交；另一处克隆里没有这些对象。
        try await setup.fixture.git("merge", "--quiet", "--no-ff", "-m", "Merge #3", "feature", in: setup.local)
        try await setup.fixture.git("push", "--quiet", "origin", "main", "\(setup.featureHead):refs/pull/3/head", in: setup.local)
        try await setup.fixture.git("checkout", "--quiet", "feature", in: setup.local)
        try await setup.fixture.commit(["later.txt": "1\n"], message: "feature 3", in: setup.local)
        try await setup.fixture.git("push", "--quiet", "origin", "feature", in: setup.local)

        // 用真的 Gitea 客户端解出这个 PR：接口给的是两个分支现在的 tip。
        let featureNow = try await setup.fixture.git("rev-parse", "feature", in: setup.local)
        let mainNow = try await setup.fixture.git("rev-parse", "main", in: setup.local)
        let stub = HostingStub()
        let api = "https://git.example.com/api/v1/repos/o/r"
        stub.on("\(api)/pulls/3", json: """
        {"id": 3, "number": 3, "title": "Dev", "state": "closed", "merged": true, "merge_base": "\(setup.initSHA)",
         "head": {"ref": "feature", "sha": "\(featureNow)"}, "base": {"ref": "main", "sha": "\(mainNow)"}}
        """)
        stub.on("\(api)/git/refs/pull/3/head", json: #"[{"ref": "refs/pull/3/head", "object": {"sha": "\#(setup.featureHead)"}}]"#)
        let account = HostingAccount(endpoint: HostingEndpoint.gitea("https://git.example.com")!, login: "lin.xiao", id: 1, token: "test-token-not-real")
        let accounts = AccountStore(defaults: setup.fixture.defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        let hosting = HostingServices(accounts: accounts, clientConfiguration: stub.configuration, oauthInfo: nil)
        let pullRequest = try await hosting.client(for: account).pullRequest(owner: "o", name: "r", number: 3)

        let log = FetchLog()
        let model = PullRequestChangesModel()
        model.show(pullRequest, source: Self.source(setup, log: log))
        await model.waitForLoad()
        #expect(model.range == .init(base: setup.initSHA, head: setup.featureHead))
        #expect(model.history.list.commits.map(\.subject) == ["feature 2", "feature 1"])
        #expect(model.files?.map(\.path) == ["f.txt"])
        #expect(log.calls.isEmpty)
    }

    @Test("平台给不出头提交：停在「对话」不报错，打开「提交」说明原因、不联网")
    func unknownHead() async throws {
        let setup = try await Self.makeSetup()
        let log = FetchLog()
        let model = PullRequestChangesModel()
        model.show(Self.pullRequest(8, head: "", base: setup.initSHA), source: Self.source(setup, log: log))
        await model.waitForLoad()
        #expect(model.phase == .missing)
        model.tab = .commits
        await model.waitForLoad()
        guard case .failed(let message, _) = model.phase else {
            Issue.record("应失败，实际 \(model.phase)")
            return
        }
        #expect(message.contains("#8"))
        #expect(log.calls.isEmpty)
    }

    @Test("没有选中 PR：清空，页签留着")
    func resetKeepsTab() async throws {
        let setup = try await Self.makeSetup()
        let model = PullRequestChangesModel()
        model.tab = .files
        model.show(Self.pullRequest(1, head: setup.featureHead, base: setup.initSHA), source: Self.source(setup, log: FetchLog()))
        await model.waitForLoad()
        #expect(model.files != nil)
        model.show(nil, source: nil)
        #expect(model.phase == .idle && model.files == nil && model.target == nil)
        #expect(model.tab == .files)
    }
}

/// 不理会取消的闸门：`wait()` 一直挂着，直到 `open()`。
@MainActor
final class FetchGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var opened = false
    var isWaiting: Bool { continuation != nil }

    func wait() async {
        guard !opened else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func open() {
        opened = true
        continuation?.resume()
        continuation = nil
    }
}
