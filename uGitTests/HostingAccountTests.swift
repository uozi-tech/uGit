import Foundation
import GitKit
import HostingKit
import Testing
@testable import uGit

private func account(_ endpoint: HostingEndpoint, _ login: String, token: String = "tok", id: Int64 = 1) -> HostingAccount {
    HostingAccount(endpoint: endpoint, login: login, id: id, token: token)
}

private let giteaPort = HostingEndpoint.gitea("https://git.example.com:3000")!
private let giteaDefault = HostingEndpoint.gitea("git.example.com")!

@Suite("账号凭据：按主机（含端口）匹配")
struct AccountCredentialTests {
    @Test("非标准端口的 Gitea：端口相同才匹配（修 §4.3-2）")
    func portMustMatch() {
        let accounts = [account(giteaPort, "jacky", token: "pat-3000")]
        let hit = AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "git.example.com", port: 3000), in: accounts)
        #expect(hit == AccountCredential(username: "jacky", password: "pat-3000", accountIdentifier: accounts[0].identifier))
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "git.example.com"), in: accounts) == nil)
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "git.example.com", port: 3001), in: accounts) == nil)
    }

    @Test("同主机不同端口的两个实例各取各的账号")
    func twoInstancesOnSameHost() {
        let accounts = [account(giteaDefault, "a", token: "t443"), account(giteaPort, "b", token: "t3000")]
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "GIT.example.com", port: 443), in: accounts)?.password == "t443")
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "git.example.com", port: 3000), in: accounts)?.password == "t3000")
    }

    @Test("协议不同不给 token；没有 token 的账号不参与")
    func schemeAndEmptyToken() {
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "http", host: "git.example.com"), in: [account(giteaDefault, "a")]) == nil)
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "git.example.com"), in: [account(giteaDefault, "a", token: "")]) == nil)
        let http = HostingEndpoint.gitea("http://intranet:8080")!
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "http", host: "intranet", port: 8080), in: [account(http, "a")])?.username == "a")
    }

    @Test("同端点多个账号时优先 URL 里的用户名")
    func prefersUsername() {
        let accounts = [account(.gitHubDotCom, "alice", token: "ta"), account(.gitHubDotCom, "bob", token: "tb")]
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "github.com", username: "Bob"), in: accounts)?.password == "tb")
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "github.com", username: "git"), in: accounts)?.password == "ta")
        #expect(AccountCredentialResolver.credential(for: CredentialTarget(scheme: "https", host: "www.github.com"), in: accounts)?.password == "ta")
    }

    @Test("从 remote URL 与 askpass 提示解析目标")
    func parsing() {
        #expect(CredentialTarget(url: "https://alice@git.example.com:3000/o/r.git") == CredentialTarget(scheme: "https", host: "git.example.com", port: 3000, username: "alice"))
        #expect(CredentialTarget(url: "https://github.com:443/o/r") == CredentialTarget(scheme: "https", host: "github.com"))
        #expect(CredentialTarget(url: "git@github.com:o/r.git") == nil)
        #expect(CredentialTarget(askpassPrompt: "Username for 'https://git.example.com:3000': ") == CredentialTarget(scheme: "https", host: "git.example.com", port: 3000))
        #expect(CredentialTarget(askpassPrompt: "Password for 'https://bob@github.com': ")?.username == "bob")
        #expect(CredentialTarget(askpassPrompt: "Enter passphrase for key '/Users/x/.ssh/id_ed25519': ") == nil)
    }

    @Test("给 git 的认证改走 askpass：账号 provider 按 origin（含端口）回答 login + token，环境里不再注入 extraHeader")
    @MainActor func gitEnvironment() async throws {
        let accounts = [account(giteaPort, "jacky", token: "pat")]
        let provider = AccountCredentialProvider { accounts }
        let broker = CredentialBroker(store: InMemoryCredentialStore(), helperPath: "/usr/bin/true")
        broker.register(provider)
        defer { broker.stopServer() }
        let session = broker.beginSession(repository: nil, remoteURLs: ["https://git.example.com:3000/o/r.git"], ownerWindowID: nil, allowsInteraction: false)
        // token 不进子进程环境：没有 GIT_CONFIG_* / extraHeader，只有 askpass 的指引。
        #expect(session.environment.keys.allSatisfy { !$0.hasPrefix("GIT_CONFIG") })
        #expect(!session.environment.values.contains { $0.contains("pat") })
        #expect(session.skipsCredentialHelpers)
        let username = await broker.handle(AskpassServer.Request(token: broker.token, session: session.id, prompt: "Username for 'https://git.example.com:3000': "))
        let password = await broker.handle(AskpassServer.Request(token: broker.token, session: session.id, prompt: "Password for 'https://jacky@git.example.com:3000': "))
        #expect(username == "jacky")
        #expect(password == "pat")
        // 端口不同：不是这个账号的服务。
        let other = broker.beginSession(repository: nil, remoteURLs: ["https://git.example.com/o/r.git"], ownerWindowID: nil, allowsInteraction: false)
        #expect(!other.skipsCredentialHelpers)
        #expect(await broker.handle(AskpassServer.Request(token: broker.token, session: other.id, prompt: "Username for 'https://git.example.com': ")) == nil)
        broker.endSession(session, outcome: .succeeded)
        broker.endSession(other, outcome: .failed)
    }
}

@Suite("账号存储")
struct AccountStoreTests {
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "uGitTests.accounts.\(UUID().uuidString)")!
    }

    @Test("token 只进钥匙串，资料进 UserDefaults；重新读取时补回 token")
    func persistence() throws {
        let defaults = defaults()
        let tokens = InMemoryTokenStore()
        let store = AccountStore(defaults: defaults, tokens: tokens, isDevelopmentBuild: true)
        try store.upsert(HostingAccount(endpoint: giteaPort, login: "jacky", id: 7, name: "Jacky", token: "secret-pat"))

        let raw = try #require(defaults.data(forKey: AccountStore.defaultsKey))
        #expect(!String(decoding: raw, as: UTF8.self).contains("secret-pat"))
        #expect(tokens.token(service: "uGit Dev - https://git.example.com:3000/api/v1", account: "jacky") == "secret-pat")

        let reloaded = AccountStore(defaults: defaults, tokens: tokens, isDevelopmentBuild: true)
        #expect(reloaded.accounts.map(\.token) == ["secret-pat"])
        #expect(reloaded.accounts.first?.name == "Jacky")
    }

    @Test("钥匙串里没有 token 的账号保留，但需要重新登录、不参与凭据匹配")
    func missingToken() throws {
        let defaults = defaults()
        let store = AccountStore(defaults: defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: false)
        try store.upsert(account(.gitHubDotCom, "octocat"))
        let reloaded = AccountStore(defaults: defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: false)
        let only = try #require(reloaded.accounts.first)
        #expect(reloaded.needsReauthentication(only))
        #expect(reloaded.usableAccounts.isEmpty)
    }

    @Test("同端点同 login 覆盖；移除时删掉 token")
    func upsertAndRemove() throws {
        let tokens = InMemoryTokenStore()
        let store = AccountStore(defaults: defaults(), tokens: tokens, isDevelopmentBuild: false)
        var changes = 0
        store.onChange = { changes += 1 }
        try store.upsert(account(.gitHubDotCom, "octocat", token: "a"))
        try store.upsert(account(.gitHubDotCom, "octocat", token: "b"))
        #expect(store.accounts.count == 1)
        #expect(tokens.token(service: "uGit - https://api.github.com", account: "octocat") == "b")
        store.remove(store.accounts[0])
        #expect(store.accounts.isEmpty)
        #expect(tokens.token(service: "uGit - https://api.github.com", account: "octocat") == nil)
        #expect(changes == 3)
    }
}

@Suite("账号存储：OAuth 令牌与续期")
struct AccountStoreOAuthTests {
    private func defaults() -> UserDefaults {
        UserDefaults(suiteName: "uGitTests.accounts.\(UUID().uuidString)")!
    }

    private let service = "uGit Dev - https://git.example.com:3000/api/v1"

    @Test("OAuth 账号：refresh token 进钥匙串另一条，种类与过期时间进资料；重新读取后续期器重建")
    func persistence() throws {
        let defaults = defaults()
        let tokens = InMemoryTokenStore()
        let expires = Date(timeIntervalSince1970: 1_900_000_000)
        let store = AccountStore(defaults: defaults, tokens: tokens, isDevelopmentBuild: true)
        store.enableTokenRefresh { _, _ in OAuthTokenSet(accessToken: "x") }
        let account = HostingAccount(endpoint: giteaPort, login: "jacky", id: 7, token: "at", tokenKind: .oauth, tokenExpiresAt: expires)
        try store.upsert(account, refreshToken: "rt")
        #expect(tokens.token(service: service, account: "jacky") == "at")
        #expect(tokens.token(service: service, account: "jacky (refresh token)") == "rt")
        #expect(store.tokenSources.source(for: account) != nil)
        let raw = String(decoding: try #require(defaults.data(forKey: AccountStore.defaultsKey)), as: UTF8.self)
        #expect(!raw.contains("\"rt\"") && !raw.contains("\"at\""))

        let reloaded = AccountStore(defaults: defaults, tokens: tokens, isDevelopmentBuild: true)
        let only = try #require(reloaded.accounts.first)
        #expect(only.tokenKind == .oauth)
        #expect(only.tokenExpiresAt == expires)
        #expect(reloaded.refreshToken(for: only) == "rt")
        #expect(reloaded.tokenSources.source(for: only) == nil)
        reloaded.enableTokenRefresh { _, _ in OAuthTokenSet(accessToken: "x") }
        #expect(reloaded.tokenSources.source(for: only) != nil)
    }

    @Test("改用 PAT 登录同一账号会清掉 refresh token 与续期器；移除账号删两条钥匙串")
    func patReplacesOAuth() throws {
        let tokens = InMemoryTokenStore()
        let store = AccountStore(defaults: defaults(), tokens: tokens, isDevelopmentBuild: true)
        store.enableTokenRefresh { _, _ in OAuthTokenSet(accessToken: "x") }
        try store.upsert(HostingAccount(endpoint: giteaPort, login: "jacky", id: 7, token: "at", tokenKind: .oauth), refreshToken: "rt")
        try store.upsert(HostingAccount(endpoint: giteaPort, login: "jacky", id: 7, token: "pat"))
        #expect(tokens.token(service: service, account: "jacky (refresh token)") == nil)
        #expect(store.tokenSources.source(for: store.accounts[0]) == nil)
        #expect(store.accounts[0].tokenKind == .personalAccessToken)

        try store.upsert(HostingAccount(endpoint: giteaPort, login: "jacky", id: 7, token: "at", tokenKind: .oauth), refreshToken: "rt")
        store.remove(store.accounts[0])
        #expect(tokens.token(service: service, account: "jacky") == nil)
        #expect(tokens.token(service: service, account: "jacky (refresh token)") == nil)
    }

    @Test("刷新资料不改 token 种类与过期时间")
    func profileKeepsTokenKind() throws {
        let store = AccountStore(defaults: defaults(), tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        let expires = Date(timeIntervalSince1970: 1_900_000_000)
        try store.upsert(HostingAccount(endpoint: giteaPort, login: "jacky", id: 7, token: "at", tokenKind: .oauth, tokenExpiresAt: expires))
        store.updateProfile(HostingAccount(endpoint: giteaPort, login: "jacky", id: 7, name: "Jacky", token: "ignored"))
        #expect(store.accounts[0].name == "Jacky")
        #expect(store.accounts[0].token == "at")
        #expect(store.accounts[0].tokenKind == .oauth)
        #expect(store.accounts[0].tokenExpiresAt == expires)
    }

    @Test("API 客户端经续期器取 token：过期先续期（请求 Gitea 令牌端点），再带新 token 调 API")
    @MainActor func clientRefreshesThroughServices() async throws {
        let stub = HostingStub()
        stub.on("https://git.example.com:3000/login/oauth/access_token", method: "POST",
                json: #"{"access_token":"at-new","token_type":"bearer","expires_in":3600,"refresh_token":"rt-new"}"#)
        stub.on("https://git.example.com:3000/api/v1/user", json: #"{"id":7,"login":"jacky"}"#)
        stub.on("https://git.example.com:3000/api/v1/user/emails", json: "[]")
        let tokens = InMemoryTokenStore()
        let store = AccountStore(defaults: defaults(), tokens: tokens, isDevelopmentBuild: true)
        try store.upsert(HostingAccount(endpoint: giteaPort, login: "jacky", id: 7, token: "at-old", tokenKind: .oauth,
                                        tokenExpiresAt: Date().addingTimeInterval(-60)), refreshToken: "rt-old")
        let services = HostingServices(accounts: store, clientConfiguration: stub.configuration, oauthInfo: nil)
        _ = try await services.client(for: store.accounts[0]).authenticatedAccount()

        let refresh = try #require(stub.requests.first)
        #expect(refresh.path == "/login/oauth/access_token")
        let form = String(decoding: refresh.body ?? Data(), as: UTF8.self)
        #expect(form.contains("grant_type=refresh_token"))
        #expect(form.contains("refresh_token=rt-old"))
        #expect(form.contains("client_id=a4792ccc-144e-407e-86c9-5e7d8d9c3269"))
        #expect(stub.requests.dropFirst().allSatisfy { $0.header("Authorization") == "token at-new" })
        #expect(store.accounts[0].token == "at-new")
        #expect(tokens.token(service: service, account: "jacky (refresh token)") == "rt-new")
    }
}

@Suite("GitHub OAuth 配置")
struct GitHubOAuthSettingsTests {
    @Test("没配置 / 变量未展开 / 示例占位都视为未配置")
    func unconfigured() {
        #expect(GitHubOAuthSettings.configuration(infoDictionary: nil) == nil)
        #expect(GitHubOAuthSettings.configuration(infoDictionary: ["UGitGitHubClientID": ""]) == nil)
        #expect(GitHubOAuthSettings.configuration(infoDictionary: ["UGitGitHubClientID": "$(UGIT_GITHUB_CLIENT_ID)"]) == nil)
        #expect(GitHubOAuthSettings.configuration(infoDictionary: ["UGitGitHubClientID": "your-client-id"]) == nil)
    }

    @Test("设备码流程只要 client id，不读 secret")
    func configured() {
        let configuration = GitHubOAuthSettings.configuration(infoDictionary: ["UGitGitHubClientID": " Ov23liabc "])
        #expect(configuration == GitHubOAuthConfiguration(clientID: "Ov23liabc"))
        #expect(configuration?.scopes == ["repo", "user", "workflow"])
    }

    @Test("Info.plist 不再注入 client secret，也不再注册回调 URL scheme")
    func infoPlist() throws {
        let info = Bundle.main.infoDictionary ?? [:]
        #expect(info["UGitGitHubClientSecret"] == nil)
        #expect(info["UGitOAuthCallbackScheme"] == nil)
        #expect(info["CFBundleURLTypes"] == nil)
        #expect(info["UGitGitHubClientID"] != nil)
    }
}

/// 回调接收方的替身：不起监听，直接交出一个回调（或抛错）。
private final class FakeRedirectReceiver: OAuthRedirectReceiver, Sendable {
    let redirectURI = URL(string: "http://127.0.0.1:50123/")!
    let result: @Sendable (String) throws -> [URLQueryItem]
    let state: String

    init(state: String, result: @escaping @Sendable (String) throws -> [URLQueryItem]) {
        self.state = state
        self.result = result
    }

    func waitForCallback() async throws -> [URLQueryItem] { try result(state) }
    func cancel() {}
}

@Suite("登录流程", .serialized)
struct SignInTests {
    private func makeStore() -> AccountStore {
        AccountStore(defaults: UserDefaults(suiteName: "uGitTests.signin.\(UUID().uuidString)")!, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
    }

    private func waitWhile(_ condition: () -> Bool) async throws {
        for _ in 0..<300 where condition() {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("Gitea：地址归一化到 <origin>/api/v1（保留端口），用 token 认证拉 /user 与 /user/emails")
    func giteaSignIn() async throws {
        let stub = HostingStub()
        stub.on("https://git.example.com:3000/api/v1/user", json: #"{"id":7,"login":"jacky","full_name":"Jacky","avatar_url":"https://git.example.com:3000/avatars/x"}"#)
        stub.on("https://git.example.com:3000/api/v1/user/emails", json: #"[{"email":"jacky@example.com","primary":true}]"#)
        let store = makeStore()
        let coordinator = SignInCoordinator(store: store, clientConfiguration: stub.configuration, gitHubOAuth: nil)

        let signedIn = try await coordinator.signIn(kind: .gitea, address: "https://GIT.example.com:3000/some/repo", token: "  pat-1  ")
        #expect(signedIn.endpoint.endpointString == "https://git.example.com:3000/api/v1")
        #expect(signedIn.login == "jacky")
        #expect(signedIn.tokenKind == .personalAccessToken)
        #expect(store.accounts.map(\.login) == ["jacky"])
        #expect(stub.requests.first?.header("Authorization") == "token pat-1")
        #expect(signedIn.isAttributable(email: "jacky@example.com"))
    }

    @Test("令牌无效时不保存账号；输入不合法给出明确错误")
    func failures() async {
        let stub = HostingStub()
        stub.on("https://git.example.com/api/v1/user", status: 401, json: #"{"message":"token is required"}"#)
        let store = makeStore()
        let coordinator = SignInCoordinator(store: store, clientConfiguration: stub.configuration, gitHubOAuth: nil)
        await #expect(throws: HostingError.unauthorized(message: "token is required")) {
            try await coordinator.signIn(kind: .gitea, address: "git.example.com", token: "bad")
        }
        await #expect(throws: SignInInputError.invalidAddress) {
            try await coordinator.signIn(kind: .gitea, address: "ftp://x", token: "t")
        }
        await #expect(throws: SignInInputError.emptyToken) {
            try await coordinator.signIn(kind: .gitHubEnterprise, address: "ghe.example.com", token: " ")
        }
        #expect(store.accounts.isEmpty)
    }

    @Test("GitHub 设备码：取码 → 复制并打开（先进剪贴板）→ 轮询拿 token → 拉资料 → 存为 OAuth 账号")
    func gitHubDeviceFlow() async throws {
        let stub = HostingStub()
        stub.on("https://github.com/login/device/code", method: "POST",
                json: #"{"device_code":"dc","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#)
        stub.on("https://github.com/login/oauth/access_token", method: "POST", json: #"{"access_token":"gho_x","token_type":"bearer"}"#)
        stub.on("https://api.github.com/user", json: #"{"id":583231,"login":"octocat","name":"The Octocat"}"#)
        stub.on("https://api.github.com/user/emails", json: "[]")
        let store = makeStore()
        let coordinator = SignInCoordinator(store: store, clientConfiguration: stub.configuration, gitHubOAuth: GitHubOAuthConfiguration(clientID: "cid"))
        var opened: [URL] = []
        var copied: [String] = []
        coordinator.openURL = { opened.append($0); return true }
        coordinator.copyToPasteboard = { copied.append($0) }
        // 等到界面拿到码再放行轮询，模拟「用户在浏览器里授权」。
        let gate = AsyncStream<Void>.makeStream()
        coordinator.sleep = { _ in for await _ in gate.stream { return } }

        coordinator.startGitHubDeviceFlow()
        try await waitWhile { coordinator.deviceFlow == .requestingCode }
        guard case let .waitingForUser(code) = coordinator.deviceFlow else {
            Issue.record("expected waitingForUser, got \(coordinator.deviceFlow)")
            return
        }
        #expect(code.userCode == "ABCD-1234")
        coordinator.openGitHubVerificationPage()
        #expect(copied == ["ABCD-1234"])
        #expect(opened == [URL(string: "https://github.com/login/device")!])

        gate.continuation.yield()
        try await waitWhile { coordinator.deviceFlow.isInProgress }
        #expect(coordinator.deviceFlow == .succeeded("octocat"))
        let account = try #require(store.accounts.first)
        #expect(account.token == "gho_x")
        #expect(account.tokenKind == .oauth)
        #expect(account.tokenExpiresAt == nil)
        #expect(store.refreshToken(for: account) == nil)
        let requestCode = try #require(stub.requests.first { $0.path == "/login/device/code" })
        let form = String(decoding: requestCode.body ?? Data(), as: UTF8.self)
        #expect(form == "client_id=cid&scope=repo%20user%20workflow")
    }

    @Test("GitHub 设备码：过期进入可重新获取的状态；取消回到空闲且不再请求")
    func gitHubDeviceFlowExpiryAndCancel() async throws {
        let stub = HostingStub()
        stub.on("https://github.com/login/device/code", method: "POST",
                json: #"{"device_code":"dc","user_code":"ABCD-1234","verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}"#)
        stub.on("https://github.com/login/oauth/access_token", method: "POST", json: #"{"error":"expired_token"}"#)
        let coordinator = SignInCoordinator(store: makeStore(), clientConfiguration: stub.configuration, gitHubOAuth: GitHubOAuthConfiguration(clientID: "cid"))
        coordinator.sleep = { _ in await Task.yield() }
        coordinator.startGitHubDeviceFlow()
        try await waitWhile { coordinator.deviceFlow.isInProgress }
        #expect(coordinator.deviceFlow == .expired)

        stub.on("https://github.com/login/oauth/access_token", method: "POST", json: #"{"error":"authorization_pending"}"#)
        coordinator.sleep = { _ in try await Task.sleep(for: .milliseconds(5)) }
        coordinator.startGitHubDeviceFlow()
        try await waitWhile {
            if case .waitingForUser = coordinator.deviceFlow { return false }
            return true
        }
        coordinator.cancelGitHubDeviceFlow()
        #expect(coordinator.deviceFlow == .idle)
        try await Task.sleep(for: .milliseconds(50))
        let count = stub.requests.count
        try await Task.sleep(for: .milliseconds(50))
        #expect(stub.requests.count == count)
        #expect(coordinator.deviceFlow == .idle)
    }

    @Test("GitHub 设备码：OAuth App 没开设备码流程时给出明确提示")
    func gitHubDeviceFlowDisabled() async throws {
        let stub = HostingStub()
        stub.on("https://github.com/login/device/code", method: "POST", json: #"{"error":"device_flow_disabled","error_description":"Device Flow must be explicitly enabled for this App"}"#)
        let coordinator = SignInCoordinator(store: makeStore(), clientConfiguration: stub.configuration, gitHubOAuth: GitHubOAuthConfiguration(clientID: "cid"))
        coordinator.startGitHubDeviceFlow()
        try await waitWhile { coordinator.deviceFlow.isInProgress }
        guard case let .failed(message) = coordinator.deviceFlow else {
            Issue.record("expected failure, got \(coordinator.deviceFlow)")
            return
        }
        #expect(message.contains("Enable Device Flow"))
    }

    @Test("Gitea 浏览器登录：打开授权页 → 回调 → 换 token → 拉资料 → 存 OAuth 账号与 refresh token")
    func giteaBrowserSignIn() async throws {
        let stub = HostingStub()
        stub.on("https://git.example.com:3000/login/oauth/access_token", method: "POST",
                json: #"{"access_token":"at-1","token_type":"bearer","expires_in":3600,"refresh_token":"rt-1"}"#)
        stub.on("https://git.example.com:3000/api/v1/user", json: #"{"id":7,"login":"jacky"}"#)
        stub.on("https://git.example.com:3000/api/v1/user/emails", json: "[]")
        let store = makeStore()
        let coordinator = SignInCoordinator(store: store, clientConfiguration: stub.configuration, gitHubOAuth: nil)
        var opened: URL?
        coordinator.openURL = { opened = $0; return true }
        coordinator.startRedirectReceiver = { state in
            FakeRedirectReceiver(state: state) { [URLQueryItem(name: "code", value: "the-code"), URLQueryItem(name: "state", value: $0)] }
        }

        coordinator.startGiteaBrowserSignIn(address: "git.example.com:3000")
        try await waitWhile { coordinator.browserFlow.isInProgress }
        #expect(coordinator.browserFlow == .succeeded("jacky"))
        let authorize = try #require(opened)
        #expect(authorize.absoluteString.hasPrefix("https://git.example.com:3000/login/oauth/authorize?"))
        let query = Dictionary(uniqueKeysWithValues: (URLComponents(url: authorize, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(query["client_id"] == "a4792ccc-144e-407e-86c9-5e7d8d9c3269")
        #expect(query["redirect_uri"] == "http://127.0.0.1:50123/")
        #expect(query["code_challenge_method"] == "S256")

        let account = try #require(store.accounts.first)
        #expect(account.token == "at-1")
        #expect(account.tokenKind == .oauth)
        #expect(account.tokenExpiresAt != nil)
        #expect(store.refreshToken(for: account) == "rt-1")
        let exchange = try #require(stub.requests.first { $0.path == "/login/oauth/access_token" })
        let form = String(decoding: exchange.body ?? Data(), as: UTF8.self)
        #expect(form.contains("grant_type=authorization_code"))
        #expect(form.contains("code=the-code"))
        #expect(form.contains("code_verifier="))
        #expect(stub.requests.first { $0.path == "/api/v1/user" }?.header("Authorization") == "token at-1")
    }

    @Test("Gitea 浏览器登录：超时引导改用访问令牌；地址不合法直接失败；取消回到空闲")
    func giteaBrowserFailures() async throws {
        let store = makeStore()
        let coordinator = SignInCoordinator(store: store, clientConfiguration: HostingStub().configuration, gitHubOAuth: nil)
        coordinator.openURL = { _ in true }
        coordinator.startRedirectReceiver = { state in
            FakeRedirectReceiver(state: state) { _ in throw HostingError.oauth(.timedOut) }
        }
        coordinator.startGiteaBrowserSignIn(address: "git.example.com")
        try await waitWhile { coordinator.browserFlow.isInProgress }
        guard case let .failed(message) = coordinator.browserFlow else {
            Issue.record("expected failure, got \(coordinator.browserFlow)")
            return
        }
        #expect(message.contains("Client ID not registered"))
        #expect(message.contains("访问令牌"))

        coordinator.startGiteaBrowserSignIn(address: "ftp://nope")
        #expect(coordinator.browserFlow == .failed(SignInInputError.invalidAddress.message))

        coordinator.openURL = { _ in false }
        coordinator.startGiteaBrowserSignIn(address: "git.example.com")
        try await waitWhile { coordinator.browserFlow.isInProgress }
        #expect(coordinator.browserFlow == .failed(SignInCoordinator.giteaBrowserMessage(for: GiteaBrowserSignIn.BrowserUnavailable())))

        coordinator.cancelGiteaBrowserSignIn()
        #expect(coordinator.browserFlow == .idle)
        #expect(store.accounts.isEmpty)
    }
}

@Suite("Gitea 本机回调页")
struct GiteaCallbackPageTests {
    @Test("成功 / 失败两页：标题与下一步、状态色不同；内容转义；只用内嵌资源（不引用外部网址）；跟随深浅色")
    func pages() throws {
        let pages = GiteaCallbackPages.pages()
        #expect(pages.success.contains("授权完成"))
        #expect(pages.success.contains("现在可以关闭此标签页"))
        #expect(pages.failure.contains("授权未完成"))
        #expect(pages.success.contains("#1f9d55") && pages.failure.contains("#d1453b"))
        for page in [pages.success, pages.failure] {
            #expect(page.contains("prefers-color-scheme: dark"))
            #expect(!page.contains("http://") && !page.contains("https://"), "回调页不能加载外部资源")
        }
        let escaped = GiteaCallbackPages.page(kind: .failure, title: "<b>\"x\"</b>", message: "a & b", hint: "h", icon: nil)
        #expect(escaped.contains("&lt;b&gt;&quot;x&quot;&lt;/b&gt;"))
        #expect(escaped.contains("a &amp; b"))
        #expect(escaped.contains("placeholder"), "没有图标时用占位块")

        if let directory = ProcessInfo.processInfo.environment["UGIT_CALLBACK_PREVIEW"] {
            try pages.success.write(toFile: directory + "/success.html", atomically: true, encoding: .utf8)
            try pages.failure.write(toFile: directory + "/failure.html", atomically: true, encoding: .utf8)
        }
    }
}
