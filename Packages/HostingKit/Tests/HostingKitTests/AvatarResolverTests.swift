#if canImport(CryptoKit)
import Foundation
import Synchronization
import Testing
@testable import HostingKit

@Suite("头像解析")
struct AvatarResolverTests {
    /// 记录查询次数、返回预设结果的假查询。
    final class FakeLookup: Sendable {
        private let calls = Mutex<[String]>([])
        let users: [String: HostingUser]
        let failing: Bool

        init(users: [String: HostingUser] = [:], failing: Bool = false) {
            self.users = users
            self.failing = failing
        }

        var callCount: Int { calls.withLock { $0.count } }
        var logins: [String] { calls.withLock { $0 } }

        var lookup: AvatarResolver.UserLookup {
            { [self] _, login in
                calls.withLock { $0.append(login) }
                if failing { throw HostingError.network("offline") }
                return users[login]
            }
        }
    }

    final class Clock: Sendable {
        let value = Mutex(Date(timeIntervalSince1970: 1_000_000))
        func advance(_ seconds: TimeInterval) { value.withLock { $0.addTimeInterval(seconds) } }
        var now: @Sendable () -> Date { { [self] in value.withLock { $0 } } }
    }

    let gitea = TestEndpoints.gitea
    var giteaAccount: HostingAccount {
        HostingAccount(
            endpoint: gitea,
            login: "jacky",
            id: 7,
            avatarURL: URL(string: "https://git.example.com:3000/avatars/abc123"),
            emails: [HostingEmail(email: "jacky@example.com")],
            token: "pat"
        )
    }

    let alice = HostingUser(id: 12, login: "alice", avatarURL: URL(string: "https://git.example.com:3000/avatars/alice"))

    @Test("Gitea 第一步：账号头像（邮箱可归属），不再查询")
    func giteaAccountAvatar() async {
        let fake = FakeLookup()
        let resolver = AvatarResolver(accounts: [giteaAccount], lookupUser: fake.lookup)
        let urls = await resolver.candidates(for: AvatarIdentity(name: "Jacky", email: "JACKY@example.com", endpoint: gitea), size: 40)
        #expect(urls.first?.absoluteString == "https://git.example.com:3000/avatars/abc123?s=40")
        #expect(urls.count == 3, "账号头像 + Gravatar + GitHub 邮箱头像")
        #expect(fake.callCount == 0)
    }

    @Test("Gitea 第二步：按作者名查用户；第三步：Gravatar 与 GitHub 邮箱头像兜底")
    func giteaUserLookup() async throws {
        let fake = FakeLookup(users: ["alice": alice])
        let resolver = AvatarResolver(accounts: [giteaAccount], lookupUser: fake.lookup)
        let urls = await resolver.candidates(for: AvatarIdentity(name: " alice ", email: "Alice@Example.com", endpoint: gitea), size: 64)
        #expect(urls.map(\.absoluteString) == [
            "https://git.example.com:3000/avatars/alice?s=64",
            try #require(AvatarResolver.gravatarURL(email: "alice@example.com", size: 64)).absoluteString,
            "https://avatars.githubusercontent.com/u/e?email=Alice@Example.com&s=64",
        ])
        #expect(fake.logins == ["alice"])
    }

    @Test("查询结果缓存（成功与失败），过期后重查")
    func caching() async {
        let fake = FakeLookup(users: ["alice": alice])
        let clock = Clock()
        let resolver = AvatarResolver(accounts: [giteaAccount], successLifetime: 100, failureLifetime: 10, now: clock.now, lookupUser: fake.lookup)
        let aliceIdentity = AvatarIdentity(name: "alice", email: "a@x.com", endpoint: gitea)
        let ghost = AvatarIdentity(name: "ghost", email: "g@x.com", endpoint: gitea)

        _ = await resolver.candidates(for: aliceIdentity)
        _ = await resolver.candidates(for: AvatarIdentity(name: "ALICE", email: "a@x.com", endpoint: gitea))
        _ = await resolver.candidates(for: ghost)
        _ = await resolver.candidates(for: ghost)
        #expect(fake.logins == ["alice", "ghost"])

        clock.advance(11)
        _ = await resolver.candidates(for: ghost)
        _ = await resolver.candidates(for: aliceIdentity)
        #expect(fake.logins == ["alice", "ghost", "ghost"], "失败缓存已过期，成功缓存未过期")

        clock.advance(100)
        _ = await resolver.candidates(for: aliceIdentity)
        #expect(fake.logins.last == "alice")
    }

    @Test("并发请求同一作者只查一次")
    func coalescing() async {
        let fake = FakeLookup(users: ["alice": alice])
        let resolver = AvatarResolver(accounts: [giteaAccount], lookupUser: fake.lookup)
        let identity = AvatarIdentity(name: "alice", email: "a@x.com", endpoint: gitea)
        await withTaskGroup(of: [URL].self) { group in
            for _ in 0..<8 { group.addTask { await resolver.candidates(for: identity) } }
            for await urls in group { #expect(urls.first?.lastPathComponent == "alice") }
        }
        #expect(fake.callCount == 1)
    }

    @Test("查询出错时只用邮箱兜底；不像 login 的作者名不发请求")
    func lookupFailureAndInvalidLogin() async {
        let fake = FakeLookup(failing: true)
        let resolver = AvatarResolver(accounts: [giteaAccount], lookupUser: fake.lookup)
        let urls = await resolver.candidates(for: AvatarIdentity(name: "alice", email: "a@x.com", endpoint: gitea))
        #expect(urls.count == 2)
        _ = await resolver.candidates(for: AvatarIdentity(name: "Alice Smith", email: "a@x.com", endpoint: gitea))
        _ = await resolver.candidates(for: AvatarIdentity(name: "", email: "a@x.com", endpoint: gitea))
        #expect(fake.logins == ["alice"])
    }

    @Test("没有该 Gitea 实例的账号时不查询")
    func noGiteaAccount() async {
        let fake = FakeLookup(users: ["alice": alice])
        let resolver = AvatarResolver(accounts: [], lookupUser: fake.lookup)
        let urls = await resolver.candidates(for: AvatarIdentity(name: "alice", email: "a@x.com", endpoint: gitea))
        #expect(urls.count == 2)
        #expect(fake.callCount == 0)
    }

    @Test("github.com：账号头像 + 邮箱头像；未知端点按 github.com")
    func gitHubDotCom() async {
        let account = HostingAccount(endpoint: .gitHubDotCom, login: "octocat", id: 583231, avatarURL: URL(string: "https://avatars.githubusercontent.com/u/583231?v=4"), token: "t")
        let resolver = AvatarResolver(accounts: [account], lookupUser: FakeLookup().lookup)
        let own = await resolver.candidates(for: AvatarIdentity(name: "x", email: "583231+octocat@users.noreply.github.com", endpoint: nil), size: 32)
        #expect(own.map(\.absoluteString) == [
            "https://avatars.githubusercontent.com/u/583231?v=4&s=32",
            "https://avatars.githubusercontent.com/u/583231?s=32",
            "https://avatars.githubusercontent.com/u/e?email=583231%2Boctocat@users.noreply.github.com&s=32",
        ])
        let other = await resolver.candidates(for: AvatarIdentity(name: "x", email: "x@y.com", endpoint: .gitHubDotCom), size: 32)
        #expect(other.map(\.absoluteString) == ["https://avatars.githubusercontent.com/u/e?email=x@y.com&s=32"])
    }

    @Test("GitHub 隐私邮箱（含 bot）按 id 取头像，排在邮箱查询前；Gitea 仓库里的这类作者也一样")
    func noreplyByID() async {
        let resolver = AvatarResolver(accounts: [], lookupUser: FakeLookup().lookup)
        let bot = AvatarIdentity(name: "renovate[bot]", email: "29139614+renovate[bot]@users.noreply.github.com", endpoint: .gitHubDotCom)
        let urls = await resolver.candidates(for: bot, size: 40)
        #expect(urls.first?.absoluteString == "https://avatars.githubusercontent.com/u/29139614?s=40")
        #expect(AvatarResolver.noreplyAvatarURL(email: "octocat@users.noreply.github.com", size: 40) == nil, "旧式无 id 的隐私邮箱")
        #expect(AvatarResolver.noreplyAvatarURL(email: "x@y.com", size: 40) == nil)
        let gitea = TestEndpoints.gitea
        let mirrored = await resolver.candidates(for: AvatarIdentity(name: "renovate[bot]", email: bot.email, endpoint: gitea), size: 40)
        #expect(mirrored.first?.absoluteString == "https://avatars.githubusercontent.com/u/29139614?s=40")
    }

    @Test("Enterprise Server：跳过 private mode 后的账号头像，用 enterprise 邮箱头像")
    func enterprise() async {
        let account = HostingAccount(endpoint: TestEndpoints.ghes, login: "me", id: 1, avatarURL: URL(string: "https://github.corp.example.com/avatars/u/1"), emails: [HostingEmail(email: "me@corp.com")], token: "t")
        let resolver = AvatarResolver(accounts: [account], lookupUser: FakeLookup().lookup)
        let urls = await resolver.candidates(for: AvatarIdentity(name: "me", email: "me@corp.com", endpoint: TestEndpoints.ghes), size: 20)
        #expect(urls.map(\.absoluteString) == ["https://github.corp.example.com/api/v3/enterprise/avatars/u/e?email=me@corp.com&s=20"])
    }

    @Test("Gravatar 使用小写去空白邮箱的 SHA-256")
    func gravatar() throws {
        let url = try #require(AvatarResolver.gravatarURL(email: "  MyEmailAddress@example.com ", size: 80))
        #expect(url.absoluteString == "https://www.gravatar.com/avatar/84059b07d4be67b806386c0aad8070a23f18836bbaae342275dc0a83414c32ee?s=80&d=404")
        #expect(AvatarResolver.gravatarURL(email: " ", size: 80) == nil)
    }
}
#endif
