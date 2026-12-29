import Foundation
import GitKit
import HostingKit
import Testing
@testable import uGit

/// M3 账号接进 M2 askpass：`AccountCredentialProvider` + 「账号优先」（有账号的主机跳过用户的 credential helper）。
@Suite("账号凭据 provider 与账号优先")
@MainActor
struct AccountCredentialProviderTests {
    private let gitea = HostingEndpoint.gitea("https://git.example.com:3000")!

    private func request(_ url: String) -> CredentialRequest {
        let host = GitCredentialHost(url: url)!
        return CredentialRequest(host: host, username: host.username, repository: nil)
    }

    private func store(_ accounts: [HostingAccount]) throws -> AccountStore {
        let defaults = UserDefaults(suiteName: "uGitTests.accountProvider.\(UUID().uuidString)")!
        let store = AccountStore(defaults: defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        for account in accounts { try store.upsert(account) }
        return store
    }

    @Test("按主机 + 端口回答 login + token；URL 写明了别的用户名时不给")
    func answersByHost() async throws {
        let store = try store([HostingAccount(endpoint: gitea, login: "jacky", id: 1, token: "pat")])
        let provider = AccountCredentialProvider(store: store)
        let hit = await provider.credential(for: request("https://git.example.com:3000"))
        #expect(hit == GitCredential(username: "jacky", password: "pat", providerID: "account"))
        #expect(await provider.credential(for: request("https://Jacky@git.example.com:3000"))?.password == "pat")
        #expect(await provider.credential(for: request("https://bob@git.example.com:3000")) == nil)
        #expect(await provider.credential(for: request("https://git.example.com")) == nil)
        #expect(provider.providesCredentials(for: GitCredentialHost(url: "https://git.example.com:3000")!))
        #expect(!provider.providesCredentials(for: GitCredentialHost(url: "https://bob@git.example.com:3000")!))
        #expect(!provider.providesCredentials(for: GitCredentialHost(url: "ssh://git.example.com:3000")!))
    }

    @Test("认证失败不删 token，只在本次运行内标记失效；重新登录换了 token 后恢复")
    func rejectionIsSessionScoped() async throws {
        let store = try store([HostingAccount(endpoint: gitea, login: "jacky", id: 1, token: "old")])
        let provider = AccountCredentialProvider(store: store)
        let host = GitCredentialHost(url: "https://git.example.com:3000")!
        let credential = try #require(await provider.credential(for: request("https://git.example.com:3000")))
        provider.credentialRejected(credential, for: request("https://git.example.com:3000"))

        #expect(store.accounts.first?.token == "old")
        #expect(provider.isMarkedRejected(store.accounts[0]))
        #expect(await provider.credential(for: request("https://git.example.com:3000")) == nil)
        #expect(!provider.providesCredentials(for: host))

        try store.upsert(HostingAccount(endpoint: gitea, login: "jacky", id: 1, token: "new"))
        #expect(!provider.isMarkedRejected(store.accounts[0]))
        #expect(await provider.credential(for: request("https://git.example.com:3000"))?.password == "new")
        #expect(provider.providesCredentials(for: host))
    }

    @Test("OAuth 账号的 token 临近过期：交给 git 前先续期，交出新 token 并写回账号与钥匙串")
    func refreshesBeforeHandingOut() async throws {
        let defaults = UserDefaults(suiteName: "uGitTests.accountProvider.\(UUID().uuidString)")!
        let tokens = InMemoryTokenStore()
        let store = AccountStore(defaults: defaults, tokens: tokens, isDevelopmentBuild: true)
        store.enableTokenRefresh { _, refreshToken in
            #expect(refreshToken == "rt-1")
            return OAuthTokenSet(accessToken: "at-2", refreshToken: "rt-2", expiresAt: Date().addingTimeInterval(3600))
        }
        try store.upsert(HostingAccount(endpoint: gitea, login: "jacky", id: 1, token: "at-1",
                                        tokenKind: .oauth, tokenExpiresAt: Date().addingTimeInterval(30)),
                         refreshToken: "rt-1")
        let provider = AccountCredentialProvider(store: store)
        let credential = await provider.credential(for: request("https://git.example.com:3000"))
        #expect(credential == GitCredential(username: "jacky", password: "at-2", providerID: "account"))
        #expect(store.accounts.first?.token == "at-2")
        #expect(tokens.token(service: "uGit Dev - https://git.example.com:3000/api/v1", account: "jacky") == "at-2")
        #expect(tokens.token(service: "uGit Dev - https://git.example.com:3000/api/v1", account: "jacky (refresh token)") == "rt-2")
        // 刚续期的 token 被拒，只标记这一份。
        provider.credentialRejected(try #require(credential), for: request("https://git.example.com:3000"))
        #expect(provider.isMarkedRejected(store.accounts[0]))
    }

    @Test("续期失败（例如离线）时照旧交出现有 token")
    func refreshFailureKeepsToken() async throws {
        let defaults = UserDefaults(suiteName: "uGitTests.accountProvider.\(UUID().uuidString)")!
        let store = AccountStore(defaults: defaults, tokens: InMemoryTokenStore(), isDevelopmentBuild: true)
        store.enableTokenRefresh { _, _ in throw HostingError.network("offline") }
        try store.upsert(HostingAccount(endpoint: gitea, login: "jacky", id: 1, token: "at-1",
                                        tokenKind: .oauth, tokenExpiresAt: Date().addingTimeInterval(-10)),
                         refreshToken: "rt-1")
        let provider = AccountCredentialProvider(store: store)
        #expect(await provider.credential(for: request("https://git.example.com:3000"))?.password == "at-1")
    }

    @Test("账号优先规则：涉及的 http(s) remote 全部有账号才跳过 helper；ssh / 本地路径不算；没有 askpass 时不跳过")
    func skipRule() throws {
        let provider = AccountCredentialProvider { [HostingAccount(endpoint: self.gitea, login: "jacky", id: 1, token: "pat")] }
        let broker = CredentialBroker(store: InMemoryCredentialStore(), helperPath: "/usr/bin/true")
        broker.register(provider)
        defer { broker.stopServer() }
        let owned = "https://git.example.com:3000/team/app.git"
        #expect(broker.skipsCredentialHelpers(forRemoteURLs: [owned]))
        #expect(broker.skipsCredentialHelpers(forRemoteURLs: [owned, "git@github.com:team/app.git", "/tmp/local.git"]))
        #expect(!broker.skipsCredentialHelpers(forRemoteURLs: [owned, "https://github.com/team/app.git"]))
        #expect(!broker.skipsCredentialHelpers(forRemoteURLs: ["https://git.example.com/team/app.git"]))
        #expect(!broker.skipsCredentialHelpers(forRemoteURLs: ["git@git.example.com:team/app.git"]))
        #expect(!broker.skipsCredentialHelpers(forRemoteURLs: []))

        let session = broker.beginSession(repository: nil, remoteURLs: [owned], ownerWindowID: nil, allowsInteraction: false)
        #expect(session.skipsCredentialHelpers)
        #expect(session.networkOptions.globalArguments == ["-c", "credential.helper="])
        broker.endSession(session, outcome: .failed)

        let withoutAskpass = CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil)
        withoutAskpass.register(provider)
        let fallback = withoutAskpass.beginSession(repository: nil, remoteURLs: [owned], ownerWindowID: nil, allowsInteraction: false)
        #expect(!fallback.skipsCredentialHelpers)
        withoutAskpass.endSession(fallback, outcome: .failed)
    }

    @Test("RepositoryModel.withCredentials 按仓库的 remote 决定是否跳过 helper（真实 git 读 remote）")
    func repositoryModelUsesRemotes() async throws {
        let sandbox = try RepositoryWriteIntegrationTests.Sandbox()
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try await sandbox.git("remote", "add", "origin", "https://git.example.com:3000/team/app.git")
        try await sandbox.git("remote", "add", "mirror", "https://other.example.com/team/app.git")

        let environment = GitEnvironment(defaults: UserDefaults(suiteName: "uGitTests-\(UUID().uuidString)")!)
        environment.additionalEnvironment = sandbox.environment
        let broker = CredentialBroker(store: InMemoryCredentialStore(), helperPath: "/usr/bin/true")
        defer { broker.stopServer() }
        broker.register(AccountCredentialProvider { [HostingAccount(endpoint: self.gitea, login: "jacky", id: 1, token: "pat")] })
        let model = RepositoryModel(root: sandbox.repo, environment: environment, credentials: broker)
        await model.start()
        defer { model.stop() }
        let deadline = ContinuousClock.now + .seconds(10)
        while model.remotes.count < 2, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        #expect(model.remotes.count == 2)

        let origin = try await model.withCredentials(remoteURLs: model.remoteURLs(named: "origin")) { $0.skipsCredentialHelpers }
        let mirror = try await model.withCredentials(remoteURLs: model.remoteURLs(named: "mirror")) { $0.skipsCredentialHelpers }
        let all = try await model.withCredentials { $0.skipsCredentialHelpers }
        #expect(origin)
        #expect(!mirror)
        // fetch --all 涉及 mirror（没有账号），不跳过。
        #expect(!all)
    }
}
