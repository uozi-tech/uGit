import Foundation
import Testing
import GitKit
@testable import uGit

/// 测试用 provider：固定给某个主机返回凭据，记录回调。
@MainActor
private final class StubProvider: CredentialProvider {
    let identifier: String
    let host: GitCredentialHost
    let credential: GitCredential
    private(set) var asked = 0
    private(set) var accepted = 0
    private(set) var rejected = 0

    init(identifier: String = "stub", host: String, username: String = "token-user", password: String = "s3cret") {
        self.identifier = identifier
        self.host = GitCredentialHost(url: host)!
        credential = GitCredential(username: username, password: password, providerID: identifier)
    }

    func credential(for request: CredentialRequest) async -> GitCredential? {
        asked += 1
        return request.host.matches(host) ? credential : nil
    }

    func credentialAccepted(_ credential: GitCredential, for request: CredentialRequest) { accepted += 1 }
    func credentialRejected(_ credential: GitCredential, for request: CredentialRequest) { rejected += 1 }
}

@Suite("凭据代理")
@MainActor
struct CredentialBrokerTests {
    private func request(_ broker: CredentialBroker, _ session: AskpassSession, _ prompt: String, token: String? = nil) -> AskpassServer.Request {
        AskpassServer.Request(token: token ?? broker.token, session: session.id, prompt: prompt)
    }

    @Test("provider 按主机 + 端口匹配；一次会话里只问一次；成功后回调 accepted")
    func providerChain() async throws {
        let broker = CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil)
        let provider = StubProvider(host: "https://git.example.com:3000")
        broker.register(provider)
        let session = broker.beginSession(repository: nil, ownerWindowID: nil, allowsInteraction: false)
        #expect(session.environment.isEmpty)  // 没有 helper 时不注入环境

        #expect(await broker.handle(request(broker, session, "Username for 'https://git.example.com:3000': ")) == "token-user")
        #expect(await broker.handle(request(broker, session, "Password for 'https://token-user@git.example.com:3000': ")) == "s3cret")
        #expect(provider.asked == 1)
        // 端口不同：不匹配，非交互会话也不弹窗。
        #expect(await broker.handle(request(broker, session, "Username for 'https://git.example.com': ")) == nil)
        #expect(broker.prompts.isEmpty)

        broker.endSession(session, outcome: .succeeded)
        #expect(provider.accepted == 1)
    }

    @Test("口令不对或会话不存在时拒绝")
    func rejectsUnknownCallers() async {
        let broker = CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil)
        broker.register(StubProvider(host: "https://h.example"))
        let session = broker.beginSession(repository: nil, ownerWindowID: nil, allowsInteraction: true)
        #expect(await broker.handle(request(broker, session, "Username for 'https://h.example': ", token: "wrong")) == nil)
        let stale = AskpassServer.Request(token: broker.token, session: "nope", prompt: "Username for 'https://h.example': ")
        #expect(await broker.handle(stale) == nil)
    }

    @Test("交互登录：一次问齐用户名和密码，勾选保存的在成功后写入存储，认证失败时删除")
    func interactiveLogin() async throws {
        let store = InMemoryCredentialStore()
        let broker = CredentialBroker(store: store, helperPath: nil)
        let window = UUID()
        let session = broker.beginSession(repository: nil, ownerWindowID: window, allowsInteraction: true)

        let username = Task { await broker.handle(request(broker, session, "Username for 'https://gitea.local:3000': ")) }
        while broker.prompts.isEmpty { await Task.yield() }
        let prompt = try #require(broker.prompt(for: window))
        #expect(broker.prompt(for: UUID()) == nil)  // 别的窗口不认领
        guard case .login(let host, nil, false) = prompt.kind else { Issue.record("unexpected \(prompt.kind)"); return }
        #expect(host.hostWithPort == "gitea.local:3000")
        broker.resolve(prompt, with: .login(username: "alice", password: "pat", save: true))
        #expect(await username.value == "alice")

        // 密码直接来自本会话缓存，不再弹窗。
        #expect(await broker.handle(request(broker, session, "Password for 'https://alice@gitea.local:3000': ")) == "pat")
        #expect(broker.prompts.isEmpty)
        #expect(store.items.isEmpty)  // 成功之前不保存

        broker.endSession(session, outcome: .succeeded)
        let key = try #require(GitCredentialHost(url: "https://gitea.local:3000"))
        #expect(store.load(for: key)?.username == "alice")

        // 下一次会话：钥匙串 provider 直接给出；认证失败后删掉。
        let second = broker.beginSession(repository: nil, ownerWindowID: window, allowsInteraction: true)
        #expect(await broker.handle(request(broker, second, "Username for 'https://gitea.local:3000': ")) == "alice")
        broker.endSession(second, outcome: .authenticationFailed)
        #expect(store.load(for: key) == nil)
    }

    @Test("取消弹窗 / 会话结束时挂着的弹窗被取消；ssh 主机确认回答 yes / no")
    func cancellationAndConfirmation() async throws {
        let broker = CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil)
        let session = broker.beginSession(repository: nil, ownerWindowID: nil, allowsInteraction: true)

        let confirm = Task { await broker.handle(request(broker, session, "Are you sure you want to continue connecting (yes/no/[fingerprint])? ")) }
        while broker.prompts.isEmpty { await Task.yield() }
        broker.resolve(broker.prompts[0], with: .confirmed(true))
        #expect(await confirm.value == "yes")

        let passphrase = Task { await broker.handle(request(broker, session, "Enter passphrase for key '/k': ")) }
        while broker.prompts.isEmpty { await Task.yield() }
        broker.endSession(session, outcome: .failed)
        #expect(await passphrase.value == nil)
        #expect(broker.prompts.isEmpty)
    }

    @Test("ugit-askpass 端到端：真实 git credential fill 经 helper 和 socket 拿到 provider 的凭据")
    func helperRoundTrip() async throws {
        let helper = try #require(CredentialBroker.bundledHelperPath, "ugit-askpass 没有打包进 App")
        let broker = CredentialBroker(store: InMemoryCredentialStore(), helperPath: helper)
        broker.register(StubProvider(host: "https://git.example.com:8443", username: "bot", password: "tok en"))
        defer { broker.stopServer() }
        let session = broker.beginSession(repository: nil, ownerWindowID: nil, allowsInteraction: false)
        #expect(session.environment["GIT_ASKPASS"] == helper)

        // 隔离用户配置：没有 credential helper，git 只能走 GIT_ASKPASS。
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("askpass-home-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        var environment = [
            "HOME": home.path,
            "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path,
            "GIT_CONFIG_GLOBAL": "/dev/null",
            "GIT_CONFIG_NOSYSTEM": "1",
        ]
        environment.merge(session.environment) { $1 }
        let runner = GitRunner(environment: environment)
        let output = try await runner.run(
            ["credential", "fill"],
            in: home,
            options: GitRunOptions(standardInput: Data("protocol=https\nhost=git.example.com:8443\n\n".utf8), timeout: .seconds(20))
        )
        let lines = output.stdoutString.split(separator: "\n").map(String.init)
        #expect(lines.contains("username=bot"))
        #expect(lines.contains("password=tok en"))
        broker.endSession(session, outcome: .succeeded)
    }

    @Test("askpass 协议编解码")
    func protocolCoding() throws {
        let data = Data(#"{"version":1,"token":"t","session":"s","prompt":"Username for 'https://x': "}"#.utf8) + Data([0x0A])
        let request = try #require(AskpassServer.decode(data))
        #expect(request == AskpassServer.Request(token: "t", session: "s", prompt: "Username for 'https://x': "))
        let ok = try #require(try JSONSerialization.jsonObject(with: AskpassServer.encode(answer: "a\"b")) as? [String: Any])
        #expect(ok["ok"] as? Bool == true)
        #expect(ok["answer"] as? String == "a\"b")
        let denied = try #require(try JSONSerialization.jsonObject(with: AskpassServer.encode(answer: nil)) as? [String: Any])
        #expect(denied["ok"] as? Bool == false)
        #expect(AskpassServer.decode(Data("garbage".utf8)) == nil)
    }
}
