import AppKit
import Foundation
import GitKit
import HostingKit
import Synchronization
import Testing
@testable import uGit

private let gitea = HostingEndpoint.gitea("https://git.example.com:3000")!

private func account(_ endpoint: HostingEndpoint, _ login: String, token: String = "tok") -> HostingAccount {
    HostingAccount(endpoint: endpoint, login: login, id: 1, token: token)
}

private func repo(_ fullName: String, pushed: TimeInterval = 0) -> HostingRepository {
    let parts = fullName.split(separator: "/").map(String.init)
    return HostingRepository(
        owner: HostingUser(id: 1, login: parts[0]),
        name: parts[1],
        pushedAt: Date(timeIntervalSince1970: pushed)
    )
}

private func pullRequest(_ number: Int, head: String, headRepo: String?, baseRepo: String = "team/app") -> HostingPullRequest {
    HostingPullRequest(
        number: number,
        title: "PR \(number)",
        head: HostingPullRequestRef(ref: head, sha: "h\(number)", repository: headRepo.map { repo($0) }),
        base: HostingPullRequestRef(ref: "main", sha: "b", repository: repo(baseRepo))
    )
}

@Suite("托管仓库解析")
struct HostedRepositoryResolverTests {
    @Test("优先 origin；按主机 + 端口匹配到账号")
    func matchesOrigin() throws {
        let remotes = [
            GitRemote(name: "upstream", url: "https://github.com/up/app.git"),
            GitRemote(name: "origin", url: "https://git.example.com:3000/team/app.git"),
        ]
        let target = try #require(HostedRepositoryResolver.resolve(remotes: remotes, accounts: [account(gitea, "jacky"), account(.gitHubDotCom, "octo")]))
        #expect(target.remoteName == "origin")
        #expect(target.owner == "team")
        #expect(target.name == "app")
        #expect(target.match == .account(account(gitea, "jacky")))
        #expect(target.hostLabel == "git.example.com:3000")
    }

    @Test("origin 匹配不到账号时用其他 remote；都匹配不到返回首个可识别的 remote 并提示登录")
    func fallbacks() throws {
        let remotes = [
            GitRemote(name: "origin", url: "https://git.example.com:3000/team/app.git"),
            GitRemote(name: "mirror", url: "git@github.com:octo/app.git"),
        ]
        let viaMirror = try #require(HostedRepositoryResolver.resolve(remotes: remotes, accounts: [account(.gitHubDotCom, "octo")]))
        #expect(viaMirror.remoteName == "mirror")
        let none = try #require(HostedRepositoryResolver.resolve(remotes: remotes, accounts: []))
        #expect(none.remoteName == "origin")
        #expect(none.match == .none)
        #expect(none.inferredEndpoint == nil)
        #expect(HostedRepositoryResolver.resolve(remotes: [GitRemote(name: "origin", url: "/tmp/bare.git")], accounts: []) == nil)
    }

    @Test("非标准端口不匹配默认端口的账号；token 为空的账号不参与")
    func strictPort() throws {
        let remotes = [GitRemote(name: "origin", url: "https://git.example.com:3000/team/app.git")]
        let target = try #require(HostedRepositoryResolver.resolve(remotes: remotes, accounts: [account(.gitea("git.example.com")!, "a"), account(gitea, "b", token: "")]))
        #expect(target.match == .none)
    }
}

@Suite("PR 检出与链接")
struct PullRequestPlanTests {
    @Test("同仓库 PR：取分支到 remote-tracking，再新建跟踪分支")
    func sameRepositoryNewBranch() {
        let plan = PullRequestCheckoutPlan.make(pullRequest: pullRequest(3, head: "feature/x", headRepo: "team/app"), remote: "origin", localBranches: ["main"], currentBranch: "main")
        #expect(plan.localBranch == "feature/x")
        #expect(plan.steps == [
            ["fetch", "origin", "+refs/heads/feature/x:refs/remotes/origin/feature/x"],
            ["checkout", "--track", "-b", "feature/x", "origin/feature/x"],
        ])
    }

    @Test("同仓库 PR，本地已有并且就是当前分支：只 fetch")
    func sameRepositoryCurrent() {
        let plan = PullRequestCheckoutPlan.make(pullRequest: pullRequest(3, head: "dev", headRepo: "Team/App"), remote: "origin", localBranches: ["dev"], currentBranch: "dev")
        #expect(plan.steps == [["fetch", "origin", "+refs/heads/dev:refs/remotes/origin/dev"]])
    }

    @Test("fork 来的 PR（或 fork 已删除）：取 refs/pull/<n>/head 到 pr/<n>")
    func forkPullRequest() {
        let fresh = PullRequestCheckoutPlan.make(pullRequest: pullRequest(12, head: "main", headRepo: "someone/app"), remote: "origin", localBranches: ["main"], currentBranch: "main")
        #expect(fresh.localBranch == "pr/12")
        #expect(fresh.steps == [["fetch", "origin", "refs/pull/12/head"], ["checkout", "-b", "pr/12", "FETCH_HEAD"]])

        let existing = PullRequestCheckoutPlan.make(pullRequest: pullRequest(12, head: "main", headRepo: nil), remote: "upstream", localBranches: ["pr/12"], currentBranch: "main")
        #expect(existing.steps == [["fetch", "upstream", "refs/pull/12/head"], ["checkout", "pr/12"], ["merge", "--ff-only", "FETCH_HEAD"]])
    }

    @Test("GitHub 新建 PR 的 compare 地址")
    func compareURL() {
        let url = PullRequestWebLinks.compareURL(repositoryHTMLURL: URL(string: "https://github.com/octo/app")!, base: "main", head: "feature/中文 x")
        #expect(url?.absoluteString == "https://github.com/octo/app/compare/main...feature/%E4%B8%AD%E6%96%87%20x?expand=1")
        #expect(PullRequestWebLinks.repositoryURL(endpoint: gitea, owner: "team", name: "app").absoluteString == "https://git.example.com:3000/team/app")
    }

    @Test("创建 PR 的 head 取上游分支名")
    func headName() {
        #expect(PullRequestHead.remoteBranchName(upstream: "origin/feature/x", fallback: "local") == "feature/x")
        #expect(PullRequestHead.remoteBranchName(upstream: nil, fallback: "local") == "local")
    }
}

@Suite("托管仓库选择器：过滤与分组")
struct HostedRepositoryFilterTests {
    @Test("自己的仓库在最前，其余按 owner 排序；组内按最近推送倒序；多关键词都要命中")
    func grouping() {
        let repositories = [repo("zeta/tool", pushed: 5), repo("jacky/old", pushed: 1), repo("Jacky/new", pushed: 9), repo("acme/web", pushed: 3), repo("acme/api", pushed: 7)]
        let groups = HostedRepositoryFilter.groups(repositories, login: "jacky", query: "")
        #expect(groups.map(\.isOwn) == [true, false, false])
        #expect(groups.map(\.title).dropFirst() == ["acme", "zeta"])
        #expect(groups[1].repositories.map(\.fullName) == ["acme/api", "acme/web"])
        #expect(HostedRepositoryFilter.groups(repositories, login: "jacky", query: "acme W").flatMap(\.repositories).map(\.fullName) == ["acme/web"])
        #expect(HostedRepositoryFilter.groups(repositories, login: "jacky", query: "nothing").isEmpty)
    }
}

/// 计数 + 记录最大并发的假查询。
nonisolated private final class FetchProbe: Sendable {
    private struct State {
        var calls: [String] = []
        var running = 0
        var maxRunning = 0
    }
    private let state = Mutex(State())

    var calls: [String] { state.withLock { $0.calls } }
    var maxRunning: Int { state.withLock { $0.maxRunning } }

    func enter(_ sha: String) {
        state.withLock {
            $0.calls.append(sha)
            $0.running += 1
            $0.maxRunning = max($0.maxRunning, $0.running)
        }
    }

    func leave() { state.withLock { $0.running -= 1 } }
}

nonisolated private func summary(_ state: CommitCheckState) -> CommitStatusSummary {
    CommitStatusSummary(state: state, checks: [CommitCheck(source: .status, name: "ci", state: state, rawState: state.rawValue)])
}

/// 把逐个 sha 的查询包成整批查询（批内并发，全部回来一起返回）。
nonisolated private func eachSha(_ body: @escaping @Sendable (String) async throws -> CommitStatusSummary?) -> CommitStatusStore.Fetch {
    { shas in await CommitStatusBatch.fanOut(shas, limit: shas.count, fetch: body) }
}

@Suite("CI 状态缓存与节流")
struct CommitStatusStoreTests {
    @Test("只查请求的 sha、去重、按批查、同时批数不超过上限；缓存有效期内不重查")
    func throttleAndCache() async {
        let probe = FetchProbe()
        let store = CommitStatusStore(batchSize: 2, maxConcurrent: 1)
        store.reset { shas in
            probe.enter(shas.joined(separator: ","))
            try? await Task.sleep(for: .milliseconds(20))
            probe.leave()
            return Dictionary(uniqueKeysWithValues: shas.map { sha in
                (sha, CommitStatusResult.success(sha == "none" ? nil : summary(sha == "bad" ? .failure : .success)))
            })
        }
        store.request(["a", "b", "a", "bad", "none"])
        await store.waitUntilIdle()
        #expect(probe.calls == ["a,b", "bad,none"])
        #expect(probe.maxRunning <= 1)
        #expect(store.state(for: "bad") == .failure)
        #expect(store.state(for: "none") == nil)
        #expect(store.entry(for: "none") != nil)

        store.request(["a", "b"])
        await store.waitUntilIdle()
        #expect(probe.calls.count == 2)

        let fetchedAt = store.entry(for: "a")?.fetchedAt
        #expect(!store.isLoading("a"))
        store.refresh("a")
        #expect(store.isLoading("a"), "刷新中：刷新按钮转圈")
        #expect(store.entry(for: "a")?.fetchedAt == fetchedAt, "刷新只标记过期，不改上次查询时间（面板曾显示 0001-01-01）")
        await store.waitUntilIdle()
        #expect(probe.calls == ["a,b", "bad,none", "a"])
        #expect(store.entry(for: "a")?.isStale == false)
        #expect(!store.isLoading("a"))
    }

    @Test("成批显示：一批可见行整批回来才通知列表重画一次，不是每到一个结果就重画")
    func publishesOncePerBatch() async {
        let probe = FetchProbe()
        let store = CommitStatusStore()
        let fetchEach = eachSha { sha in
            // 回来的时间错开，模拟网络快慢不一。
            try? await Task.sleep(for: .milliseconds(10 * (Int(sha) ?? 1)))
            return summary(.success)
        }
        store.reset { shas in
            probe.enter(shas.joined(separator: ","))
            defer { probe.leave() }
            return await fetchEach(shas)
        }
        let before = store.version
        store.request(["1", "2", "3", "4", "5", "6"])
        await store.waitUntilIdle()
        #expect((1...6).allSatisfy { store.state(for: String($0)) == .success })
        #expect(probe.calls == ["1,2,3,4,5,6"], "一屏只发一批")
        #expect(store.version == before + 1, "6 个结果只该触发一次重画：\(store.version - before) 次")
    }

    @Test("一批慢了不挡住另一批：先回来的那批先显示")
    func slowBatchDoesNotBlockOthers() async {
        // 慢请求一直卡着，直到测试放行：不靠墙钟比快慢，全量并行跑时主线程忙也不会误判。
        let gate = Mutex(false)
        let store = CommitStatusStore(batchSize: 1, maxConcurrent: 2)
        store.reset(fetch: eachSha { sha in
            if sha == "slow" {
                while !gate.withLock({ $0 }) { try? await Task.sleep(for: .milliseconds(10)) }
            }
            return summary(.success)
        })
        let before = store.version
        store.request(["slow", "fast"])
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { store.version > before }, "快的那批应在慢的回来之前显示")
        #expect(store.state(for: "fast") == .success)
        #expect(store.state(for: "slow") == nil)
        gate.withLock { $0 = true }
        await store.waitUntilIdle()
        #expect(store.state(for: "slow") == .success)
    }

    @Test("可见行单独成批、先查；预取的附近行排在后面另成一批")
    func visibleRowsBatchFirst() async {
        let probe = FetchProbe()
        let store = CommitStatusStore(batchSize: 10, maxConcurrent: 1)
        store.reset { shas in
            probe.enter(shas.joined(separator: ","))
            probe.leave()
            return Dictionary(uniqueKeysWithValues: shas.map { ($0, CommitStatusResult.success(summary(.success))) })
        }
        store.request(["a", "b"], prefetch: ["c", "d", "a"])
        await store.waitUntilIdle()
        #expect(probe.calls == ["a,b", "c,d"])
        #expect(store.state(for: "d") == .success)
    }

    @Test("槽位占满时，已经滚走的批次被取消，新的可见行马上开查")
    func staleBatchCancelled() async {
        let probe = FetchProbe()
        let store = CommitStatusStore(batchSize: 5, maxConcurrent: 1)
        store.reset { shas in
            probe.enter(shas.joined(separator: ","))
            defer { probe.leave() }
            if shas == ["old"] {
                // 一直卡着，只有被取消才回来。
                while !Task.isCancelled { try? await Task.sleep(for: .milliseconds(5)) }
                return ["old": .failure(CancellationError())]
            }
            return Dictionary(uniqueKeysWithValues: shas.map { ($0, CommitStatusResult.success(summary(.success))) })
        }
        store.request(["old"])
        #expect(await UIProbe.waitUntil { probe.calls == ["old"] })
        store.request(["new"])
        await store.waitUntilIdle()
        #expect(probe.calls == ["old", "new"])
        #expect(store.state(for: "new") == .success)
        #expect(store.entry(for: "old") == nil, "取消的不记结果，再滚回来会重查")
        #expect(!store.isLoading("old"))
    }

    @Test("预取范围：可见区下方一屏在前，再是上方半屏（就近往外）")
    func nearbyRows() {
        #expect(CommitTableView.Coordinator.nearbyRows(around: 10..<14, count: 100) == [14, 15, 16, 17, 9, 8])
        #expect(CommitTableView.Coordinator.nearbyRows(around: 0..<4, count: 6) == [4, 5])
    }

    @Test("列表只拿总结论；面板要明细时单独查一个提交，查过且没过期就不再查；刷新走明细")
    func detailsLoadedSeparately() async {
        let batches = FetchProbe()
        let detailCalls = FetchProbe()
        let store = CommitStatusStore()
        store.reset(
            fetch: { shas in
                batches.enter(shas.joined(separator: ",")); batches.leave()
                return Dictionary(uniqueKeysWithValues: shas.map { ($0, CommitStatusResult.success(.stateOnly(.success))) })
            },
            details: { sha in
                detailCalls.enter(sha); detailCalls.leave()
                return summary(.success)
            }
        )
        store.request(["a", "b"])
        await store.waitUntilIdle()
        #expect(store.summary(for: "a")?.checksIncluded == false)

        store.loadDetails("a")
        #expect(store.isLoading("a"))
        await store.waitUntilIdle()
        #expect(detailCalls.calls == ["a"])
        #expect(store.summary(for: "a")?.checks.count == 1)
        store.loadDetails("a")
        await store.waitUntilIdle()
        #expect(detailCalls.calls == ["a"], "明细还新鲜，不再查")

        // 列表重查同一结论时保留明细（开着的面板不退回「正在读取」）。
        store.refresh("b")
        await store.waitUntilIdle()
        #expect(detailCalls.calls == ["a", "b"], "刷新走明细接口")
        #expect(batches.calls == ["a,b"])
    }

    @Test("只有总结论的结果不覆盖同结论的明细；结论变了才换成新结论")
    func stateOnlyKeepsSameStateDetails() async {
        let state = Mutex(CommitCheckState.success)
        let clock = Mutex(Date(timeIntervalSince1970: 1_000_000))
        let store = CommitStatusStore(now: { clock.withLock { $0 } })
        store.reset(
            fetch: { shas in
                let current = state.withLock { $0 }
                return Dictionary(uniqueKeysWithValues: shas.map { ($0, CommitStatusResult.success(.stateOnly(current))) })
            },
            details: { _ in summary(.success) }
        )
        store.loadDetails("a")
        await store.waitUntilIdle()
        #expect(store.summary(for: "a")?.checksIncluded == true)

        // 过了有效期，列表重查结论：结论没变，保留明细。
        clock.withLock { $0 += 3600 }
        store.request(["a"])
        await store.waitUntilIdle()
        #expect(store.summary(for: "a")?.checksIncluded == true, "同结论保留明细")
        #expect(store.entry(for: "a")?.fetchedAt == clock.withLock { $0 })

        state.withLock { $0 = .failure }
        clock.withLock { $0 += 3600 }
        store.request(["a"])
        await store.waitUntilIdle()
        #expect(store.summary(for: "a") == .stateOnly(.failure), "结论变了，旧明细作废")
    }

    @Test("结果里缺的 sha 记为查询失败")
    func missingResultIsFailure() async {
        let store = CommitStatusStore()
        store.reset { _ in ["a": .success(summary(.success))] }
        store.request(["a", "b"])
        await store.waitUntilIdle()
        #expect(store.state(for: "a") == .success)
        #expect(store.entry(for: "b")?.failed == true)
    }

    @Test("提交详情的 CI 徽标：已推送且有结论或查询失败才显示；没有任何检查、还没查回来、没推送都不显示")
    func checksBadgeVisibility() {
        let now = Date()
        let failed = CommitStatusStore.Entry(summary: nil, fetchedAt: now, failed: true)
        let success = CommitStatusStore.Entry(summary: summary(.success), fetchedAt: now, failed: false)
        #expect(!CommitChecksBadge.showsBadge(nil, published: true), "还没查回来")
        #expect(!CommitChecksBadge.showsBadge(CommitStatusStore.Entry(summary: nil, fetchedAt: now, failed: false), published: true), "没有任何检查（无 CI）")
        #expect(CommitChecksBadge.showsBadge(failed, published: true), "查询失败显示「CI 未知」")
        #expect(CommitChecksBadge.showsBadge(success, published: true))
        #expect(CommitChecksBadge.showsBadge(CommitStatusStore.Entry(summary: summary(.pending), fetchedAt: now, failed: false), published: true))
        #expect(!CommitChecksBadge.showsBadge(failed, published: false), "没推送的提交远端不会有 CI，不显示「CI 未知」")
        #expect(!CommitChecksBadge.showsBadge(success, published: false))
        #expect(!CommitChecksBadge.showsBadge(success, published: nil), "还在判断是否已推送")
    }

    @Test("新的可见行替换掉还没开始的排队")
    func latestRequestWins() async {
        let probe = FetchProbe()
        let store = CommitStatusStore(batchSize: 1, maxConcurrent: 1)
        store.reset(fetch: eachSha { sha in
            probe.enter(sha)
            try? await Task.sleep(for: .milliseconds(30))
            probe.leave()
            return summary(.success)
        })
        store.request(["a", "b", "c"])
        store.request(["x"])
        await store.waitUntilIdle()
        // 排队中的 b、c 被替换掉；进行中的 a 和新请求不相干、又占着唯一的槽位，也被取消（见 staleBatchCancelled）。
        #expect(probe.calls.contains("x"))
        #expect(!probe.calls.contains("b") && !probe.calls.contains("c"), "\(probe.calls)")
        #expect(store.state(for: "x") == .success)
    }

    @Test("限流时暂停、不丢请求；401 后停止查询")
    func rateLimitAndUnauthorized() async throws {
        let calls = Mutex(0)
        let store = CommitStatusStore(maxConcurrent: 1)
        store.reset(fetch: eachSha { _ in
            let count = calls.withLock { $0 += 1; return $0 }
            if count == 1 { throw HostingError.rateLimited(resetAt: Date().addingTimeInterval(0.05)) }
            return summary(.pending)
        })
        store.request(["a"])
        try await Task.sleep(for: .milliseconds(1500))
        await store.waitUntilIdle()
        #expect(store.state(for: "a") == .pending)
        #expect(calls.withLock { $0 } == 2)

        store.reset(fetch: eachSha { _ in throw HostingError.unauthorized(message: nil) })
        store.request(["b", "c"])
        await store.waitUntilIdle()
        #expect(store.isUnauthorized)
        #expect(!store.isEnabled)
    }

    @Test("缓存期限：进行中短、有结论长、失败更短")
    func cachePolicy() {
        let now = Date()
        func entry(_ state: CommitCheckState?, failed: Bool = false, age: TimeInterval) -> CommitStatusStore.Entry {
            CommitStatusStore.Entry(summary: state.map(summary), fetchedAt: now.addingTimeInterval(-age), failed: failed)
        }
        #expect(!CommitStatusCachePolicy.isFresh(entry(.pending, age: 30), now: now))
        #expect(CommitStatusCachePolicy.isFresh(entry(.success, age: 300), now: now))
        #expect(CommitStatusCachePolicy.isFresh(entry(nil, age: 300), now: now))
        #expect(!CommitStatusCachePolicy.isFresh(entry(nil, failed: true, age: 300), now: now))
        var stale = entry(.success, age: 0)
        stale.isStale = true
        #expect(!CommitStatusCachePolicy.isFresh(stale, now: now), "点了刷新的不算新鲜")
    }

    @Test("没有可用账号时不查")
    func disabled() {
        let store = CommitStatusStore()
        store.reset(fetch: nil)
        store.request(["a"])
        #expect(store.entry(for: "a") == nil)
        #expect(!store.isEnabled)
    }
}

@Suite("头像加载")
struct AvatarImageStoreTests {
    /// 1×1 PNG。
    nonisolated static let png = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==")!

    @Test("候选地址按顺序尝试，前一个失败用下一个；同一身份只下载一次")
    func fallsBack() async {
        let loads = Mutex<[String]>([])
        let resolver = AvatarResolver(accounts: []) { _, _ in nil }
        let store = AvatarImageStore(resolver: resolver) { url in
            loads.withLock { $0.append(url.host() ?? "") }
            return url.host() == "www.gravatar.com" ? nil : Self.png
        }
        let identity = AvatarIdentity(name: "Jacky", email: "jacky@example.com", endpoint: gitea)
        store.request([identity, identity])
        await store.waitUntilIdle()
        #expect(store.image(for: identity) != nil)
        #expect(loads.withLock { $0 } == ["www.gravatar.com", "avatars.githubusercontent.com"])
        store.request([identity])
        await store.waitUntilIdle()
        #expect(loads.withLock { $0 }.count == 2)
    }

    @Test("全部失败记为无头像，短期内不重试；没有邮箱不请求")
    func missing() async {
        let loads = Mutex(0)
        let store = AvatarImageStore(resolver: AvatarResolver(accounts: []) { _, _ in nil }) { _ in
            loads.withLock { $0 += 1 }
            return nil
        }
        let identity = AvatarIdentity(name: "x", email: "x@example.com", endpoint: nil)
        store.request([identity, AvatarIdentity(name: "y", email: "", endpoint: nil)])
        await store.waitUntilIdle()
        let first = loads.withLock { $0 }
        store.request([identity])
        await store.waitUntilIdle()
        #expect(store.image(for: identity) == nil)
        #expect(loads.withLock { $0 } == first)
        #expect(first == 1)
    }
}
