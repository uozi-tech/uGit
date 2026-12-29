#if canImport(CryptoKit)
import Foundation
import Synchronization
import Testing
@testable import HostingKit

@Suite("OAuth 工具：PKCE、state、表单编码")
struct OAuthSupportTests {
    @Test("PKCE challenge 与 RFC 7636 附录 B 的示例一致")
    func rfc7636Vector() {
        #expect(OAuthSupport.codeChallenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk") == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    @Test("verifier：43 个 unreserved 字符、每次不同；challenge 是 43 位 base64url 无填充")
    func verifierShape() {
        let a = OAuthSupport.makeCodeVerifier()
        let b = OAuthSupport.makeCodeVerifier()
        #expect(a != b)
        #expect((43...128).contains(a.count))
        let unreserved = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        let isUnreserved = a.allSatisfy { unreserved.contains($0) }
        #expect(isUnreserved)
        let challenge = OAuthSupport.codeChallenge(for: a)
        #expect(challenge.count == 43)
        #expect(!challenge.contains("=") && !challenge.contains("+") && !challenge.contains("/"))
    }

    @Test("state：64 位十六进制、随机；常量时间比较")
    func state() {
        let a = OAuthSupport.makeState()
        #expect(a.count == 64)
        let isHex = a.allSatisfy { $0.isHexDigit }
        #expect(isHex)
        #expect(a != OAuthSupport.makeState())
        #expect(OAuthSupport.constantTimeEquals(a, a))
        #expect(!OAuthSupport.constantTimeEquals(a, String(a.dropLast()) + "x"))
        #expect(!OAuthSupport.constantTimeEquals(a, String(a.dropLast())))
    }

    @Test("表单编码：空格、+、/、: 都百分号编码")
    func formEncoding() {
        let data = OAuthSupport.formEncode([("scope", "repo user"), ("redirect_uri", "http://127.0.0.1:5/"), ("x", "a+b")])
        #expect(String(decoding: data, as: UTF8.self) == "scope=repo%20user&redirect_uri=http%3A%2F%2F127.0.0.1%3A5%2F&x=a%2Bb")
    }

    @Test("过期判断：留出提前量；不过期的 token 永不过期")
    func expiry() {
        let now = Date(timeIntervalSince1970: 1000)
        let set = OAuthTokenSet(accessToken: "a", refreshToken: "r", expiresAt: now.addingTimeInterval(300))
        #expect(!set.isExpiring(now: now, leeway: 120))
        #expect(set.isExpiring(now: now.addingTimeInterval(180), leeway: 120))
        #expect(set.isExpiring(now: now.addingTimeInterval(400), leeway: 0))
        #expect(!OAuthTokenSet(accessToken: "a").isExpiring(now: .distantFuture, leeway: 120))
        #expect(set.isRefreshable)
        #expect(!OAuthTokenSet(accessToken: "a", refreshToken: "").isRefreshable)
    }
}

@Suite("Gitea OAuth：授权码 + PKCE")
struct GiteaOAuthTests {
    private let endpoint = TestEndpoints.gitea
    private let redirect = URL(string: "http://127.0.0.1:49152/")!

    private func query(_ url: URL) -> [String: String] {
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        return Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
    }

    @Test("内置客户端 git-credential-oauth 的 client id")
    func builtinClient() {
        #expect(GiteaOAuthConfiguration.builtin.clientID == "a4792ccc-144e-407e-86c9-5e7d8d9c3269")
    }

    @Test("授权地址：实例网页域名（保留端口）、PKCE S256、回环 redirect_uri")
    func authorizationURL() {
        let flow = GiteaOAuthFlow(clientConfiguration: StubServer().configuration)
        let verifier = "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"
        let authorization = flow.beginAuthorization(endpoint: endpoint, redirectURI: redirect, state: "st", codeVerifier: verifier)
        let url = authorization.authorizationURL
        #expect(url.absoluteString.hasPrefix("https://git.example.com:3000/login/oauth/authorize?"))
        #expect(query(url) == [
            "client_id": "a4792ccc-144e-407e-86c9-5e7d8d9c3269",
            "redirect_uri": "http://127.0.0.1:49152/",
            "response_type": "code",
            "state": "st",
            "code_challenge": "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM",
            "code_challenge_method": "S256",
        ])
        #expect(authorization.redirectURI == "http://127.0.0.1:49152/")
        #expect(authorization.codeVerifier == verifier)
    }

    private func authorization() -> GiteaAuthorization {
        GiteaOAuthFlow(clientConfiguration: StubServer().configuration)
            .beginAuthorization(endpoint: endpoint, redirectURI: redirect, state: "expected", codeVerifier: "v")
    }

    @Test("回调：state 相符取 code；state 不符或缺失一律拒绝（即使带 code / error）")
    func callbackState() throws {
        let auth = authorization()
        #expect(try GiteaOAuthFlow.authorizationCode(from: [.init(name: "code", value: "c1"), .init(name: "state", value: "expected")], for: auth) == "c1")
        for items in [
            [URLQueryItem(name: "code", value: "c"), URLQueryItem(name: "state", value: "forged")],
            [URLQueryItem(name: "code", value: "c")],
            [URLQueryItem(name: "error", value: "access_denied"), URLQueryItem(name: "state", value: "nope")],
        ] {
            #expect(throws: HostingError.oauth(.stateMismatch)) { _ = try GiteaOAuthFlow.authorizationCode(from: items, for: auth) }
        }
    }

    @Test("回调带 error：拒绝授权；缺 code：无效回调")
    func callbackErrors() {
        let auth = authorization()
        #expect(throws: HostingError.oauth(.denied(error: "access_denied", description: "the user denied"))) {
            _ = try GiteaOAuthFlow.authorizationCode(from: [
                .init(name: "error", value: "access_denied"),
                .init(name: "error_description", value: "the user denied"),
                .init(name: "state", value: "expected"),
            ], for: auth)
        }
        #expect(throws: HostingError.oauth(.invalidCallback)) {
            _ = try GiteaOAuthFlow.authorizationCode(from: [.init(name: "state", value: "expected")], for: auth)
        }
    }

    @Test("换 token：表单 POST，带 verifier 与同一个 redirect_uri，不带 secret；算出过期时间")
    func exchange() async throws {
        let transport = ScriptedTransport([.json(status: 200, #"{"access_token":"at-1","token_type":"bearer","expires_in":3600,"refresh_token":"rt-1"}"#)])
        let clock = ManualClock()
        let flow = GiteaOAuthFlow(clientConfiguration: transport.configuration(clock: clock))
        let auth = flow.beginAuthorization(endpoint: endpoint, redirectURI: redirect, state: "s", codeVerifier: "verifier-123")
        let tokens = try await flow.exchangeCode("the-code", for: auth)
        #expect(tokens == OAuthTokenSet(accessToken: "at-1", refreshToken: "rt-1", expiresAt: clock.now.addingTimeInterval(3600)))

        let request = try #require(transport.requests.first)
        #expect(request.method == "POST")
        #expect(request.url.absoluteString == "https://git.example.com:3000/login/oauth/access_token")
        #expect(request.header("Content-Type") == "application/x-www-form-urlencoded")
        #expect(request.header("Authorization") == nil)
        #expect(request.formFields == [
            "grant_type": "authorization_code",
            "client_id": "a4792ccc-144e-407e-86c9-5e7d8d9c3269",
            "code": "the-code",
            "redirect_uri": "http://127.0.0.1:49152/",
            "code_verifier": "verifier-123",
        ])
    }

    @Test("换 token 失败：Gitea 回 400 + error")
    func exchangeFailure() async throws {
        let transport = ScriptedTransport([.json(status: 400, #"{"error":"unauthorized_client","error_description":"failed PKCE code challenge"}"#)])
        let flow = GiteaOAuthFlow(clientConfiguration: transport.configuration(clock: ManualClock()))
        let auth = flow.beginAuthorization(endpoint: endpoint, redirectURI: redirect)
        await #expect(throws: HostingError.oauth(.exchangeFailed(error: "unauthorized_client", description: "failed PKCE code challenge"))) {
            _ = try await flow.exchangeCode("c", for: auth)
        }
    }

    @Test("续期：grant_type=refresh_token；没回新 refresh token 时沿用旧的")
    func refresh() async throws {
        let transport = ScriptedTransport([
            .json(status: 200, #"{"access_token":"at-2","expires_in":3600,"refresh_token":"rt-2"}"#),
            .json(status: 200, #"{"access_token":"at-3","expires_in":3600}"#),
        ])
        let clock = ManualClock()
        let flow = GiteaOAuthFlow(clientConfiguration: transport.configuration(clock: clock))
        let first = try await flow.refresh(endpoint: endpoint, refreshToken: "rt-1")
        #expect(first.refreshToken == "rt-2")
        #expect(transport.requests[0].formFields == ["grant_type": "refresh_token", "client_id": GiteaOAuthConfiguration.gitCredentialOAuthClientID, "refresh_token": "rt-1"])
        let second = try await flow.refresh(endpoint: endpoint, refreshToken: "rt-2")
        #expect(second == OAuthTokenSet(accessToken: "at-3", refreshToken: "rt-2", expiresAt: clock.now.addingTimeInterval(3600)))
    }

    // MARK: - 整体编排

    private final class FakeReceiver: OAuthRedirectReceiver, Sendable {
        let redirectURI = URL(string: "http://127.0.0.1:50000/")!
        let reply: @Sendable (String) -> [URLQueryItem]
        let expectedState: String
        let cancelled = Mutex(false)

        init(expectedState: String, reply: @escaping @Sendable (String) -> [URLQueryItem]) {
            self.expectedState = expectedState
            self.reply = reply
        }

        func waitForCallback() async throws -> [URLQueryItem] { reply(expectedState) }
        func cancel() { cancelled.withLock { $0 = true } }
    }

    @Test("编排：起监听 → 打开浏览器（授权地址带监听的端口）→ 回调 → 换 token → 停监听")
    func orchestration() async throws {
        let transport = ScriptedTransport([.json(status: 200, #"{"access_token":"at","expires_in":3600,"refresh_token":"rt"}"#)])
        let flow = GiteaOAuthFlow(clientConfiguration: transport.configuration(clock: ManualClock()))
        let opened = Mutex<URL?>(nil)
        let receiver = Mutex<FakeReceiver?>(nil)
        let signIn = GiteaBrowserSignIn(
            flow: flow,
            startReceiver: { state in
                let fake = FakeReceiver(expectedState: state) { [.init(name: "code", value: "c"), .init(name: "state", value: $0)] }
                receiver.withLock { $0 = fake }
                return fake
            },
            openBrowser: { url in opened.withLock { $0 = url }; return true },
            makeState: { "fixed-state" },
            makeVerifier: { "fixed-verifier" }
        )
        let tokens = try await signIn.run(endpoint: endpoint)
        #expect(tokens.accessToken == "at")
        let url = try #require(opened.withLock { $0 })
        #expect(query(url)["redirect_uri"] == "http://127.0.0.1:50000/")
        #expect(query(url)["state"] == "fixed-state")
        #expect(transport.requests.first?.formFields["code_verifier"] == "fixed-verifier")
        #expect(receiver.withLock { $0?.cancelled.withLock { $0 } } == true)
    }

    @Test("编排：浏览器打不开、回调带 error 都不换 token")
    func orchestrationFailures() async throws {
        let transport = ScriptedTransport()
        let flow = GiteaOAuthFlow(clientConfiguration: transport.configuration(clock: ManualClock()))
        let noBrowser = GiteaBrowserSignIn(
            flow: flow,
            startReceiver: { state in FakeReceiver(expectedState: state) { _ in [] } },
            openBrowser: { _ in false }
        )
        await #expect(throws: GiteaBrowserSignIn.BrowserUnavailable()) { _ = try await noBrowser.run(endpoint: endpoint) }

        let denied = GiteaBrowserSignIn(
            flow: flow,
            startReceiver: { state in FakeReceiver(expectedState: state) { [.init(name: "error", value: "access_denied"), .init(name: "state", value: $0)] } },
            openBrowser: { _ in true }
        )
        await #expect(throws: HostingError.oauth(.denied(error: "access_denied", description: nil))) { _ = try await denied.run(endpoint: endpoint) }
        #expect(transport.requests.isEmpty)
    }
}
#endif
