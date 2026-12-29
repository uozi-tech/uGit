import Foundation
import Observation
import OSLog
import GitKit

/// 弹给用户的凭据问题。由 `CredentialBroker.prompts` 排队，窗口按 `ownerWindowID` 认领并展示。
struct CredentialPrompt: Identifiable, Equatable {
    enum Kind: Equatable {
        /// HTTPS 登录：用户名 + 密码 / token，可选保存到钥匙串。`username` 是预填值；`usernameLocked`
        /// 为真时 URL 里已经写死了用户名，不让改。
        case login(host: GitCredentialHost, username: String?, usernameLocked: Bool)
        /// 单个保密输入（ssh 密钥口令、ssh 密码）。
        case secret(title: String, detail: String)
        /// 是 / 否确认（ssh 首次连接的主机指纹）。
        case confirmation(String)
        /// 认不出的提示：原样展示、普通输入框。
        case text(String)
    }

    let id = UUID()
    let sessionID: String
    let ownerWindowID: UUID?
    let kind: Kind

    static func == (lhs: CredentialPrompt, rhs: CredentialPrompt) -> Bool { lhs.id == rhs.id }
}

/// 用户对 `CredentialPrompt` 的回答。
enum CredentialPromptResponse: Equatable {
    case login(username: String, password: String, save: Bool)
    case text(String)
    case confirmed(Bool)
    case cancelled
}

/// 一次需要凭据的 git 操作（fetch / pull / push / clone / 删除远端分支）。
struct AskpassSession: Sendable {
    let id: String
    /// 传给这次 git 调用的环境变量（`GIT_ASKPASS` 等）。没有打包 ugit-askpass 时为空。
    let environment: [String: String]
    /// 这次的 remote 都由 provider（uGit 账号）负责：跳过用户的 credential helper。
    var skipsCredentialHelpers = false

    /// 交给 GitKit 网络命令的选项（进度回调由调用方补）。
    var networkOptions: GitNetworkOptions {
        GitNetworkOptions(environment: environment, skipsCredentialHelpers: skipsCredentialHelpers)
    }
}

/// 凭据代理：askpass 服务端 + provider 链 + 交互弹窗队列。全 App 一个（`AppServices.credentials`）。
///
/// 流程：网络操作前 `beginSession` 拿到环境变量 → git 需要凭据时运行 `ugit-askpass` →
/// `AskpassServer` 收到请求 → `handle(_:)`：
/// - `Username for '<url>'`：本会话已有缓存就用；否则依次问 `providers`；都没有且允许交互时弹登录框
///   （一次问齐用户名和密码，缓存起来，紧接着的 `Password for` 直接回答）；
/// - `Password for '<url>'`：同上；
/// - ssh 口令 / 密码 / 主机确认 / 其他：只能交互，非交互会话直接拒绝。
///
/// 操作结束 `endSession`：成功时把用户勾了「保存」的凭据写进钥匙串、通知 provider 成功；
/// 认证失败时通知 provider（钥匙串里那份会被删掉）。
@Observable
final class CredentialBroker {
    /// 排队中的弹窗（最前面的那个在展示）。
    private(set) var prompts: [CredentialPrompt] = []

    @ObservationIgnored private(set) var providers: [any CredentialProvider] = []
    @ObservationIgnored let store: any CredentialStore
    @ObservationIgnored private var server: AskpassServer?
    @ObservationIgnored private var sessions: [String: SessionState] = [:]
    @ObservationIgnored private var waiting: [UUID: CheckedContinuation<CredentialPromptResponse, Never>] = [:]
    @ObservationIgnored let token = UUID().uuidString
    @ObservationIgnored let helperPath: String?

    private static let log = Logger(subsystem: "com.uozi.uGit", category: "credentials")

    private struct SessionState {
        var repository: URL?
        var ownerWindowID: UUID?
        var allowsInteraction: Bool
        /// 本会话已经拿到的凭据（按去掉用户名的主机）。
        var cached: [GitCredentialHost: GitCredential] = [:]
        /// 用户勾了「保存」、等成功后写钥匙串的。
        var pendingSave: [GitCredentialHost: GitCredential] = [:]
        /// 谁给过凭据（结束时回调 accepted / rejected）。
        var answered: [(request: CredentialRequest, credential: GitCredential)] = []
    }

    /// - Parameters:
    ///   - store: 凭据持久化（默认钥匙串）。
    ///   - helperPath: ugit-askpass 的路径；默认取 App 包里 `Contents/MacOS/ugit-askpass`。
    init(store: any CredentialStore = KeychainCredentialStore(), helperPath: String? = CredentialBroker.bundledHelperPath) {
        self.store = store
        self.helperPath = helperPath
        providers = [StoredCredentialProvider(store: store)]
    }

    static var bundledHelperPath: String? {
        guard let directory = Bundle.main.executableURL?.deletingLastPathComponent() else { return nil }
        let path = directory.appendingPathComponent("ugit-askpass").path
        return FileManager.default.isExecutableFile(atPath: path) ? path : nil
    }

    /// 注册一个 provider（M3 的托管账号）。排在已有 provider 之前（钥匙串兜底）。
    func register(_ provider: any CredentialProvider) {
        providers.removeAll { $0.identifier == provider.identifier }
        providers.insert(provider, at: 0)
    }

    // MARK: - 服务端

    /// 启动 askpass 服务端（幂等）。失败时网络操作照常跑，只是需要凭据时直接失败。
    func startServer() {
        guard server == nil, helperPath != nil else { return }
        // 每个 broker 一个 socket（同一进程里可能有多个：测试宿主），停一个不会删掉别人的。
        // sun_path 最长 104 字节：临时目录约 50 字节，后缀保持短。
        let path = FileManager.default.temporaryDirectory
            .appendingPathComponent("ugit-askpass-\(getpid())-\(token.prefix(8)).sock").path
        do {
            let server = try AskpassServer(socketPath: path) { [weak self] request in
                await self?.handle(request)
            }
            server.start()
            self.server = server
        } catch {
            Self.log.error("askpass server failed to start: \(String(describing: error), privacy: .public)")
        }
    }

    func stopServer() {
        server?.stop()
        server = nil
    }

    // MARK: - 会话

    /// 开始一次可能要凭据的 git 操作。
    /// - Parameters:
    ///   - remoteURLs: 这次命令会连的 remote 地址（fetch --all 时是全部 remote）。都由 provider 负责时
    ///     跳过用户的 credential helper（见 `skipsCredentialHelpers(forRemoteURLs:)`）。
    ///   - ownerWindowID: 弹窗出现在哪个窗口；`nil` 时任一窗口都可以认领。
    ///   - allowsInteraction: `false`（后台定时 fetch）时只问 provider，不弹窗。
    func beginSession(repository: URL?, remoteURLs: [String] = [], ownerWindowID: UUID?, allowsInteraction: Bool) -> AskpassSession {
        startServer()
        let id = UUID().uuidString
        sessions[id] = SessionState(repository: repository, ownerWindowID: ownerWindowID, allowsInteraction: allowsInteraction)
        var environment: [String: String] = [:]
        if let helperPath, let server {
            environment = [
                "GIT_ASKPASS": helperPath,
                "SSH_ASKPASS": helperPath,
                // OpenSSH 8.4+：有没有终端都走 SSH_ASKPASS。
                "SSH_ASKPASS_REQUIRE": "force",
                "UGIT_ASKPASS_SOCKET": server.socketPath,
                "UGIT_ASKPASS_TOKEN": token,
                "UGIT_ASKPASS_SESSION": id,
            ]
        }
        // 没有 askpass（helper 没打包 / 服务端起不来）时不能清空 helper，否则这次就没有任何凭据来源了。
        let skips = !environment.isEmpty && skipsCredentialHelpers(forRemoteURLs: remoteURLs)
        if skips {
            Self.log.info("network command skips user credential helpers (remotes owned by uGit accounts)")
        }
        return AskpassSession(id: id, environment: environment, skipsCredentialHelpers: skips)
    }

    /// 账号优先规则：涉及的 http(s) remote **全部**能被某个 provider 负责（主机含端口匹配到 uGit 账号）时为真。
    /// 没有 http(s) remote（ssh / 本地路径不经 credential helper）、或有任一 http(s) remote 匹配不到账号时为假，
    /// 不动用户的 helper（混合的 `fetch --all` 里另一个 remote 可能正靠 helper 认证）。
    func skipsCredentialHelpers(forRemoteURLs urls: [String]) -> Bool {
        let hosts = urls.compactMap { url -> GitCredentialHost? in
            guard let host = GitCredentialHost(url: url.trimmingCharacters(in: .whitespacesAndNewlines)),
                  host.scheme == "https" || host.scheme == "http" else { return nil }
            return host
        }
        guard !hosts.isEmpty else { return false }
        return hosts.allSatisfy { host in providers.contains { $0.providesCredentials(for: host) } }
    }

    enum SessionOutcome {
        case succeeded
        case authenticationFailed
        case failed
    }

    func endSession(_ session: AskpassSession, outcome: SessionOutcome) {
        guard let state = sessions.removeValue(forKey: session.id) else { return }
        // 还挂着的弹窗（git 已经结束）一并取消。
        for prompt in prompts where prompt.sessionID == session.id {
            resolve(prompt, with: .cancelled)
        }
        switch outcome {
        case .succeeded:
            for (host, credential) in state.pendingSave {
                store.save(username: credential.username, password: credential.password, for: host)
            }
            for answer in state.answered {
                provider(answer.credential.providerID)?.credentialAccepted(answer.credential, for: answer.request)
            }
        case .authenticationFailed:
            for answer in state.answered {
                provider(answer.credential.providerID)?.credentialRejected(answer.credential, for: answer.request)
            }
        case .failed:
            break
        }
    }

    private func provider(_ id: String) -> (any CredentialProvider)? {
        providers.first { $0.identifier == id }
    }

    // MARK: - 处理 askpass 请求

    func handle(_ request: AskpassServer.Request) async -> String? {
        guard request.token == token, sessions[request.session] != nil else { return nil }
        let sessionID = request.session
        switch GitAskpassPrompt(parsing: request.prompt) {
        case .username(let host):
            return await credential(for: host, sessionID: sessionID)?.username
        case .password(let host):
            return await credential(for: host, sessionID: sessionID)?.password
        case .sshKeyPassphrase(let keyPath):
            return await askText(.secret(title: String(localized: "输入 SSH 密钥口令"), detail: keyPath), sessionID: sessionID)
        case .sshPassword(let user, let host):
            return await askText(.secret(title: String(localized: "输入 SSH 密码"), detail: "\(user)@\(host)"), sessionID: sessionID)
        case .sshHostConfirmation(let text):
            guard let response = await ask(.confirmation(text), sessionID: sessionID) else { return nil }
            if case .confirmed(let yes) = response { return yes ? "yes" : "no" }
            return nil
        case .other(let text):
            return await askText(.text(text), sessionID: sessionID)
        }
    }

    /// 本会话缓存 → provider 链 → 交互登录。
    private func credential(for host: GitCredentialHost, sessionID: String) async -> GitCredential? {
        guard let state = sessions[sessionID] else { return nil }
        let key = host.withoutUsername
        if let cached = state.cached[key], host.username == nil || host.username == cached.username {
            return cached
        }
        let request = CredentialRequest(host: host, username: host.username, repository: state.repository)
        for provider in providers {
            if let credential = await provider.credential(for: request) {
                sessions[sessionID]?.cached[key] = credential
                sessions[sessionID]?.answered.append((request, credential))
                return credential
            }
        }
        guard let response = await ask(.login(host: key, username: host.username, usernameLocked: host.username != nil), sessionID: sessionID),
              case .login(let username, let password, let save) = response
        else { return nil }
        let credential = GitCredential(username: username, password: password, providerID: "interactive")
        sessions[sessionID]?.cached[key] = credential
        if save { sessions[sessionID]?.pendingSave[key] = credential }
        return credential
    }

    private func askText(_ kind: CredentialPrompt.Kind, sessionID: String) async -> String? {
        guard let response = await ask(kind, sessionID: sessionID) else { return nil }
        if case .text(let value) = response { return value }
        return nil
    }

    /// 排队弹窗并等用户回答。非交互会话直接返回 `nil`。
    private func ask(_ kind: CredentialPrompt.Kind, sessionID: String) async -> CredentialPromptResponse? {
        guard let state = sessions[sessionID], state.allowsInteraction else { return nil }
        let prompt = CredentialPrompt(sessionID: sessionID, ownerWindowID: state.ownerWindowID, kind: kind)
        let response = await withCheckedContinuation { continuation in
            waiting[prompt.id] = continuation
            prompts.append(prompt)
        }
        return response == .cancelled ? nil : response
    }

    /// 界面回答弹窗。
    func resolve(_ prompt: CredentialPrompt, with response: CredentialPromptResponse) {
        prompts.removeAll { $0.id == prompt.id }
        waiting.removeValue(forKey: prompt.id)?.resume(returning: response)
    }

    /// 某个窗口当前该展示的弹窗：属于它的，或不指定窗口的。
    func prompt(for windowID: UUID) -> CredentialPrompt? {
        prompts.first { $0.ownerWindowID == nil || $0.ownerWindowID == windowID }
    }

    /// 窗口关闭时取消它名下的弹窗。
    func cancelPrompts(for windowID: UUID) {
        for prompt in prompts where prompt.ownerWindowID == windowID {
            resolve(prompt, with: .cancelled)
        }
    }
}
