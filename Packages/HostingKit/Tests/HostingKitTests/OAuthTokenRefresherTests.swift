import Foundation
import Synchronization
import Testing
@testable import HostingKit

@Suite("OAuth token 续期")
struct OAuthTokenRefresherTests {
    private let start = Date(timeIntervalSince1970: 1_717_200_000)

    /// 一个可控的续期函数：记录调用，等 `release` 才返回（用来制造并发）。
    private final class RefreshProbe: Sendable {
        let calls = Mutex<[String]>([])
        let gate = Mutex<CheckedContinuation<Void, Never>?>(nil)
        let holds: Bool
        let result: @Sendable (String, Int) throws -> OAuthTokenSet

        init(holds: Bool = false, result: @escaping @Sendable (String, Int) throws -> OAuthTokenSet) {
            self.holds = holds
            self.result = result
        }

        var refresh: OAuthTokenRefresher.Refresh {
            { [self] token in
                let index = calls.withLock { $0.append(token); return $0.count }
                if holds {
                    await withCheckedContinuation { continuation in gate.withLock { $0 = continuation } }
                }
                return try result(token, index)
            }
        }

        func release() async {
            while true {
                if let continuation = gate.withLock({ $0.take() }) {
                    continuation.resume()
                    return
                }
                await Task.yield()
            }
        }
    }

    @Test("未临近过期直接给当前 token；进入提前量后续期并回调保存")
    func refreshNearExpiry() async throws {
        let clock = ManualClock(start)
        let saved = Mutex<[OAuthTokenSet]>([])
        let probe = RefreshProbe { token, index in
            OAuthTokenSet(accessToken: "at-\(index + 1)", refreshToken: "rt-\(index + 1)", expiresAt: clock.now.addingTimeInterval(3600))
        }
        let refresher = OAuthTokenRefresher(
            tokens: OAuthTokenSet(accessToken: "at-1", refreshToken: "rt-1", expiresAt: start.addingTimeInterval(3600)),
            leeway: 120,
            now: { clock.now },
            refresh: probe.refresh,
            didRefresh: { set in saved.withLock { $0.append(set) } }
        )
        #expect(try await refresher.currentToken() == "at-1")
        clock.advance(by: 3500)
        #expect(try await refresher.currentToken() == "at-2")
        #expect(probe.calls.withLock { $0 } == ["rt-1"])
        #expect(saved.withLock { $0.map(\.accessToken) } == ["at-2"])
        #expect(try await refresher.currentToken() == "at-2")
        #expect(await refresher.refreshCount == 1)
    }

    @Test("不过期或没有 refresh token：从不续期")
    func noRefresh() async throws {
        let probe = RefreshProbe { _, _ in OAuthTokenSet(accessToken: "x") }
        let permanent = OAuthTokenRefresher(tokens: OAuthTokenSet(accessToken: "pat"), refresh: probe.refresh)
        #expect(try await permanent.currentToken() == "pat")
        let stale = OAuthTokenRefresher(
            tokens: OAuthTokenSet(accessToken: "old", refreshToken: nil, expiresAt: .distantPast),
            refresh: probe.refresh
        )
        #expect(try await stale.currentToken() == "old")
        #expect(try await stale.tokenAfterRejection("old") == nil)
        #expect(probe.calls.withLock { $0 }.isEmpty)
    }

    @Test("单飞：并发的多个调用只发一次续期，全部拿到新 token")
    func singleFlight() async throws {
        let probe = RefreshProbe(holds: true) { _, _ in OAuthTokenSet(accessToken: "fresh", refreshToken: "rt-2", expiresAt: .distantFuture) }
        let refresher = OAuthTokenRefresher(
            tokens: OAuthTokenSet(accessToken: "old", refreshToken: "rt-1", expiresAt: .distantPast),
            refresh: probe.refresh
        )
        let results = Task {
            try await withThrowingTaskGroup(of: String.self) { group in
                for index in 0..<8 {
                    group.addTask {
                        index.isMultiple(of: 2) ? try await refresher.currentToken() : (try await refresher.tokenAfterRejection("old") ?? "nil")
                    }
                }
                return try await group.reduce(into: []) { $0.append($1) }
            }
        }
        await probe.release()
        let tokens = try await results.value
        #expect(tokens == Array(repeating: "fresh", count: 8))
        #expect(probe.calls.withLock { $0 } == ["rt-1"])
        #expect(await refresher.refreshCount == 1)
    }

    @Test("401 后：被拒的是当前 token 才续期；已经换过就直接给新的")
    func afterRejection() async throws {
        let probe = RefreshProbe { _, index in OAuthTokenSet(accessToken: "at-\(index + 1)", refreshToken: "rt", expiresAt: .distantFuture) }
        let refresher = OAuthTokenRefresher(
            tokens: OAuthTokenSet(accessToken: "at-1", refreshToken: "rt", expiresAt: .distantFuture),
            refresh: probe.refresh
        )
        #expect(try await refresher.tokenAfterRejection("at-1") == "at-2")
        #expect(try await refresher.tokenAfterRejection("at-1") == "at-2")
        #expect(probe.calls.withLock { $0.count } == 1)
    }

    @Test("refresh token 被拒（invalid_grant）视为登录失效；没回新 refresh token 时沿用旧的")
    func refreshRejected() async throws {
        let rejecting = RefreshProbe { _, _ in throw HostingError.oauth(.exchangeFailed(error: "invalid_grant", description: "grant does not exist")) }
        let refresher = OAuthTokenRefresher(
            tokens: OAuthTokenSet(accessToken: "old", refreshToken: "rt", expiresAt: .distantPast),
            refresh: rejecting.refresh
        )
        await #expect(throws: HostingError.unauthorized(message: "grant does not exist")) { _ = try await refresher.currentToken() }

        let keeping = RefreshProbe { _, _ in OAuthTokenSet(accessToken: "new", refreshToken: nil, expiresAt: .distantFuture) }
        let second = OAuthTokenRefresher(tokens: OAuthTokenSet(accessToken: "old", refreshToken: "rt-keep", expiresAt: .distantPast), refresh: keeping.refresh)
        _ = try await second.currentToken()
        #expect(await second.tokens.refreshToken == "rt-keep")

        let offline = RefreshProbe { _, _ in throw HostingError.network("offline") }
        let third = OAuthTokenRefresher(tokens: OAuthTokenSet(accessToken: "old", refreshToken: "rt", expiresAt: .distantPast), refresh: offline.refresh)
        await #expect(throws: HostingError.network("offline")) { _ = try await third.currentToken() }
    }
}

@Suite("客户端接续期器")
struct TokenSourceClientTests {
    @Test("Gitea 客户端：请求前向续期器取 token；401 后续期重试一次")
    func retryAfterUnauthorized() async throws {
        let transport = ScriptedTransport([
            .json(status: 401, #"{"message":"token is expired"}"#),
            .json(status: 200, #"{"id":7,"login":"jacky","full_name":"Jacky"}"#),
            .json(status: 200, "[]"),
        ])
        let clock = ManualClock()
        let refresher = OAuthTokenRefresher(
            tokens: OAuthTokenSet(accessToken: "at-old", refreshToken: "rt", expiresAt: clock.now.addingTimeInterval(3600)),
            now: { clock.now },
            refresh: { _ in OAuthTokenSet(accessToken: "at-new", refreshToken: "rt2", expiresAt: .distantFuture) }
        )
        let client = GiteaClient(endpoint: TestEndpoints.gitea, token: "at-old", configuration: transport.configuration(clock: clock), tokenSource: refresher)
        let account = try await client.authenticatedAccount()
        #expect(account.login == "jacky")
        #expect(transport.requests.map { $0.header("Authorization") } == ["token at-old", "token at-new", "token at-new"])
    }

    @Test("续期也换不来新 token：照常抛 401，不无限重试")
    func noLoop() async throws {
        let transport = ScriptedTransport([.json(status: 401, #"{"message":"bad"}"#)])
        let refresher = OAuthTokenRefresher(tokens: OAuthTokenSet(accessToken: "pat"), refresh: { _ in OAuthTokenSet(accessToken: "x") })
        let client = GiteaClient(endpoint: TestEndpoints.gitea, token: "pat", configuration: transport.configuration(clock: ManualClock()), tokenSource: refresher)
        await #expect(throws: HostingError.unauthorized(message: "bad")) { _ = try await client.repository(owner: "o", name: "r") }
        #expect(transport.requests.count == 1)
    }

    @Test("HostingClients 按账号向配置要续期器")
    func configurationLookup() async throws {
        let transport = ScriptedTransport([.json(status: 200, #"{"id":1,"login":"a"}"#), .json(status: 200, "[]")])
        let refresher = OAuthTokenRefresher(tokens: OAuthTokenSet(accessToken: "from-refresher"), refresh: { _ in OAuthTokenSet(accessToken: "x") })
        var configuration = transport.configuration(clock: ManualClock())
        configuration.tokenSource = { account in account.tokenKind == .oauth ? refresher : nil }
        let oauth = HostingAccount(endpoint: TestEndpoints.gitea, login: "a", id: 1, token: "stale", tokenKind: .oauth)
        _ = try await HostingClients.client(for: oauth, configuration: configuration).authenticatedAccount()
        #expect(transport.requests.first?.header("Authorization") == "token from-refresher")
    }
}
