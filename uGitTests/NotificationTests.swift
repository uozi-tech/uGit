import Foundation
import GitKit
import HostingKit
import Testing
@testable import uGit

/// M6 通知：偏好过滤、只请求一次授权、长操作门槛、后台获取发现新提交、PR 的 CI 从进行中到结论。
/// 全部用 `RecordingNotificationSender`，不碰系统通知中心、不请求系统授权。
@Suite("系统通知", .serialized)
@MainActor
struct NotificationTests {
    private func makeNotifier(granted: Bool = true) throws -> (AppNotifier, RecordingNotificationSender, UserDefaults) {
        let defaults = try #require(UserDefaults(suiteName: "uGitTests.notify.\(UUID().uuidString)"))
        let sender = RecordingNotificationSender()
        sender.granted = granted
        return (AppNotifier(sender: sender, defaults: defaults), sender, defaults)
    }

    private func note(_ kind: UGitNotification.Kind, _ id: String = UUID().uuidString) -> UGitNotification {
        UGitNotification(kind: kind, title: "t", body: "b", repositoryPath: "/r", pullRequestNumber: nil, identifier: id)
    }

    @Test("偏好：缺键全开；总开关关掉什么都不发；单项关掉只挡那一类")
    func preferences() async throws {
        let (notifier, sender, defaults) = try makeNotifier()
        #expect(UGitNotification.Kind.allCasesForTests.allSatisfy(notifier.isEnabled))
        defaults.set(false, forKey: DefaultsKey.notifyChecks)
        notifier.post(note(.checks))
        notifier.post(note(.remoteCommits))
        #expect(await UIProbe.waitUntil { sender.delivered.count == 1 })
        #expect(sender.delivered.first?.kind == .remoteCommits)
        defaults.set(false, forKey: DefaultsKey.notificationsEnabled)
        notifier.post(note(.remoteCommits))
        notifier.post(note(.operation))
        try await Task.sleep(for: .milliseconds(100))
        #expect(sender.delivered.count == 1)
    }

    @Test("授权只请求一次（并发的几条共用）；被拒后不发也不再问")
    func authorizationOnce() async throws {
        let (notifier, sender, _) = try makeNotifier()
        notifier.post(note(.operation, "1"))
        notifier.post(note(.operation, "2"))
        notifier.post(note(.remoteCommits, "3"))
        #expect(await UIProbe.waitUntil { sender.delivered.count == 3 })
        #expect(sender.authorizationRequests == 1)
        #expect(notifier.authorized == true)

        let (denied, deniedSender, _) = try makeNotifier(granted: false)
        denied.post(note(.operation))
        #expect(await UIProbe.waitUntil { denied.authorized == false })
        denied.post(note(.operation))
        try await Task.sleep(for: .milliseconds(100))
        #expect(deniedSender.delivered.isEmpty)
        #expect(deniedSender.authorizationRequests == 1)
    }

    @Test("长操作：App 在前台不发；不到 5 秒不发；后台且够久才发，文案按结果")
    func longOperations() async throws {
        let (notifier, sender, _) = try makeNotifier()
        var active = true
        notifier.isAppActive = { active }
        notifier.operationFinished(repositoryPath: "/r", repositoryName: "repo", title: "正在推送…", outcome: .succeeded, duration: .seconds(30))
        active = false
        notifier.operationFinished(repositoryPath: "/r", repositoryName: "repo", title: "正在推送…", outcome: .succeeded, duration: .seconds(2))
        notifier.operationFinished(repositoryPath: "/r", repositoryName: "repo", title: "正在推送…", outcome: .failed, duration: .seconds(8))
        #expect(await UIProbe.waitUntil { sender.delivered.count == 1 })
        try await Task.sleep(for: .milliseconds(50))
        #expect(sender.delivered.count == 1)
        #expect(sender.delivered[0].title == "repo")
        #expect(sender.delivered[0].body == "正在推送：失败，返回 uGit 查看原因")
    }

    @Test("点通知的路由：userInfo 里带仓库与 PR")
    func route() {
        let notification = UGitNotification(kind: .checks, title: "t", body: "b", repositoryPath: "/r/x", pullRequestNumber: 7, identifier: "i")
        let route = UGitNotification.Route(userInfo: notification.userInfo)
        #expect(route == UGitNotification.Route(repositoryPath: "/r/x", pullRequestNumber: 7))
        #expect(UGitNotification.Route(userInfo: [:]) == nil)
    }

    @Test("后台获取后：上游多了提交就发「远端有新提交」；没变化不发")
    func remoteCommits() async throws {
        let fixture = try UIFixture()
        let bare = try await fixture.makeRepository("bare")
        try await fixture.git("config", "core.bare", "true", in: bare)
        let local = try await fixture.makeRepository("local")
        try await fixture.commit(["a.txt": "a\n"], message: "a", in: local)
        try await fixture.git("remote", "add", "origin", bare.path, in: local)
        try await fixture.git("push", "--quiet", "-u", "origin", "main", in: local)
        let other = fixture.scratch.appendingPathComponent("other")
        try await fixture.git("clone", "--quiet", bare.path, other.path, in: fixture.scratch)
        try await fixture.commit(["b.txt": "b\n"], message: "b", in: other)
        try await fixture.commit(["c.txt": "c\n"], message: "c", in: other)
        try await fixture.git("push", "--quiet", "origin", "main", in: other)

        let (notifier, sender, _) = try makeNotifier()
        let model = try await fixture.openRepository(local)
        defer { model.stop() }
        model.notifier = notifier
        #expect(await UIProbe.waitUntil { model.status?.branch.upstream == "origin/main" })
        let before = try #require(model.status?.branch)
        await model.notifyNewRemoteCommits(before: before)   // 还没获取：不发
        try await fixture.git("fetch", "--quiet", "origin", in: local)
        await model.notifyNewRemoteCommits(before: before)
        #expect(await UIProbe.waitUntil { sender.delivered.count == 1 })
        let delivered = try #require(sender.delivered.first)
        #expect(delivered.kind == .remoteCommits)
        #expect(delivered.body.contains("origin/main 有 2 个新提交"))
        #expect(delivered.repositoryPath == local.path)
    }

    @Test("PR 的 CI：进行中 → 失败 / 通过发通知（带 PR 号）；第一次查到的结论不发")
    func checkTransitions() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "a\n"], message: "a", in: url)
        let model = try await fixture.openRepository(url)
        defer { model.stop() }
        let services = HostingServices.live(isRunningTests: true)
        let (notifier, sender, _) = try makeNotifier()
        services.notifier = notifier
        let hosting = services.model(for: model)
        hosting.applyPullRequests([HostingPullRequest(
            number: 12, title: "修复登录",
            head: HostingPullRequestRef(ref: "fix", sha: "headsha"), base: HostingPullRequestRef(ref: "main", sha: "b")
        )])

        let states = StateScript([.failure, .pending, .success, .pending, .failure])
        hosting.statuses.reset { shas in Dictionary(uniqueKeysWithValues: shas.map { ($0, .success(CommitStatusSummary(state: states.next(), checks: []))) }) }
        func fetchOnce() async {
            hosting.statuses.refresh("headsha")
            await hosting.statuses.waitUntilIdle()
        }
        await fetchOnce()   // 第一次：failure，不发
        await fetchOnce()   // pending
        await fetchOnce()   // pending → success：发
        await fetchOnce()   // pending
        await fetchOnce()   // pending → failure：发
        #expect(await UIProbe.waitUntil { sender.delivered.count == 2 })
        #expect(sender.delivered.map(\.title) == ["PR #12 的检查已通过", "PR #12 的检查失败"])
        #expect(sender.delivered.allSatisfy { $0.pullRequestNumber == 12 && $0.kind == .checks })
        #expect(sender.delivered[0].body.contains("修复登录"))

        // 不是 PR 头提交的变化不发。
        hosting.checkStateChanged(sha: "other", old: .pending, new: .failure)
        try await Task.sleep(for: .milliseconds(50))
        #expect(sender.delivered.count == 2)
    }
}

/// 依次吐出给定的检查结论（假的 CI 接口）。
private nonisolated final class StateScript: @unchecked Sendable {
    private let lock = NSLock()
    private var states: [CommitCheckState]
    init(_ states: [CommitCheckState]) { self.states = states }
    func next() -> CommitCheckState { lock.withLock { states.isEmpty ? .success : states.removeFirst() } }
}

extension UGitNotification.Kind {
    static let allCasesForTests: [UGitNotification.Kind] = [.remoteCommits, .checks, .operation]
}
