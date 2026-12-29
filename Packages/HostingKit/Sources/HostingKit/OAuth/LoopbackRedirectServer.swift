#if canImport(CryptoKit) // 登录和头像只有 App 用，见 Package.swift
import Foundation
import Network
import Synchronization

/// 本机回环 HTTP 监听，收一次 OAuth 回调（RFC 8252 §7.3 的 loopback redirect）。
///
/// - 只绑 `127.0.0.1` 的系统随机端口（`acceptLocalOnly`），redirect_uri 是 `http://127.0.0.1:<port>/`；
/// - 只处理 `GET /?…`：state 不符（或缺 state）的请求回 400 后继续等，不让伪造请求打断授权；
///   state 相符的那一次回 `pages` 里的页面（有 `code` 用 success，否则 failure），然后停止监听；
/// - 超时（默认 5 分钟）抛 `.oauth(.timedOut)`；`cancel()` 让等待方收到 `CancellationError`。
///
/// 页面 HTML 由 App 提供（HostingKit 不放面向用户的文案）。
public final class LoopbackRedirectServer: OAuthRedirectReceiver, Sendable {
    public struct Pages: Sendable {
        public var success: String
        public var failure: String

        public init(success: String, failure: String) {
            self.success = success
            self.failure = failure
        }
    }

    private enum Outcome {
        case callback([URLQueryItem])
        case failure(any Error)
    }

    private struct State {
        var outcome: Outcome?
        var waiter: CheckedContinuation<[URLQueryItem], any Error>?
        var finished = false
    }

    /// 请求头最多读这么多字节；回调请求只有一行请求行和几个头，超出视为异常请求。
    static let maxRequestBytes = 16 * 1024

    public let redirectURI: URL
    public let port: UInt16
    private let expectedState: String
    private let pages: Pages
    private let queue: DispatchQueue
    private let listener: NWListener
    private let state = Mutex(State())

    private init(listener: NWListener, port: UInt16, queue: DispatchQueue, expectedState: String, pages: Pages) {
        self.listener = listener
        self.port = port
        self.queue = queue
        self.expectedState = expectedState
        self.pages = pages
        self.redirectURI = URL(string: "http://127.0.0.1:\(port)/")!
    }

    /// 起监听，等它就绪（拿到端口）后返回。
    public static func start(
        expectedState: String,
        pages: Pages,
        timeout: Duration = .seconds(300)
    ) async throws -> LoopbackRedirectServer {
        let parameters = NWParameters.tcp
        parameters.acceptLocalOnly = true
        parameters.allowLocalEndpointReuse = false
        parameters.requiredLocalEndpoint = NWEndpoint.hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        let queue = DispatchQueue(label: "com.uozi.uGit.oauth-loopback")

        let port: UInt16 = try await withCheckedThrowingContinuation { continuation in
            let resumed = Mutex(false)
            @Sendable func resume(_ result: Result<UInt16, any Error>) {
                let first = resumed.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(with: result) }
            }
            listener.stateUpdateHandler = { [weak listener] state in
                switch state {
                case .ready:
                    if let port = listener?.port?.rawValue {
                        resume(.success(port))
                    } else {
                        resume(.failure(HostingError.network("loopback listener has no port")))
                    }
                case let .failed(error):
                    resume(.failure(HostingError.network(error.localizedDescription)))
                case .cancelled:
                    resume(.failure(CancellationError()))
                default:
                    break
                }
            }
            // 就绪前来的连接先拒掉（不会有：端口还没告诉任何人）。
            listener.newConnectionHandler = { $0.cancel() }
            listener.start(queue: queue)
        }

        let server = LoopbackRedirectServer(listener: listener, port: port, queue: queue, expectedState: expectedState, pages: pages)
        listener.stateUpdateHandler = { [weak server] state in
            switch state {
            case let .failed(error): server?.finish(.failure(HostingError.network(error.localizedDescription)))
            case .cancelled: server?.finish(.failure(CancellationError()))
            default: break
            }
        }
        listener.newConnectionHandler = { [weak server] connection in
            guard let server else {
                connection.cancel()
                return
            }
            server.accept(connection)
        }
        Task { [weak server] in
            try? await Task.sleep(for: timeout)
            server?.finish(.failure(HostingError.oauth(.timedOut)))
        }
        return server
    }

    public func waitForCallback() async throws -> [URLQueryItem] {
        try await withCheckedThrowingContinuation { continuation in
            let ready: Outcome? = state.withLock { state in
                if let outcome = state.outcome { return outcome }
                state.waiter = continuation
                return nil
            }
            switch ready {
            case let .callback(items)?: continuation.resume(returning: items)
            case let .failure(error)?: continuation.resume(throwing: error)
            case nil: break
            }
        }
    }

    public func cancel() {
        finish(.failure(CancellationError()))
    }

    // MARK: - 内部

    /// 记下结果、唤醒等待方、停止监听。只有第一次生效。
    private func finish(_ outcome: Outcome) {
        let waiter: CheckedContinuation<[URLQueryItem], any Error>?? = state.withLock { state in
            guard !state.finished else { return .none }
            state.finished = true
            state.outcome = outcome
            defer { state.waiter = nil }
            return .some(state.waiter)
        }
        guard case let .some(continuation) = waiter else { return }
        listener.cancel()
        guard let continuation else { return }
        switch outcome {
        case let .callback(items): continuation.resume(returning: items)
        case let .failure(error): continuation.resume(throwing: error)
        }
    }

    private var isFinished: Bool { state.withLock { $0.finished } }

    private func accept(_ connection: NWConnection) {
        guard !isFinished else {
            connection.cancel()
            return
        }
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, isComplete, error in
            guard let self else {
                connection.cancel()
                return
            }
            var buffer = buffer
            if let data { buffer.append(data) }
            if let request = LoopbackHTTP.parseRequestHead(buffer) {
                self.respond(to: request, on: connection)
            } else if error != nil || isComplete || buffer.count > Self.maxRequestBytes {
                self.send(LoopbackHTTP.response(status: 400, html: nil), on: connection)
            } else {
                self.receive(on: connection, buffer: buffer)
            }
        }
    }

    private func respond(to request: LoopbackHTTP.RequestHead, on connection: NWConnection) {
        guard request.method == "GET" else {
            send(LoopbackHTTP.response(status: 405, html: nil), on: connection)
            return
        }
        guard request.path == "/" else {
            send(LoopbackHTTP.response(status: 404, html: nil), on: connection)
            return
        }
        let items = request.queryItems
        guard let received = items.first(where: { $0.name == "state" })?.value,
              OAuthSupport.constantTimeEquals(received, expectedState), !isFinished else {
            send(LoopbackHTTP.response(status: 400, html: nil), on: connection)
            return
        }
        let succeeded = items.contains { $0.name == "code" && !($0.value ?? "").isEmpty }
        let page = succeeded ? pages.success : pages.failure
        send(LoopbackHTTP.response(status: 200, html: page), on: connection) { [weak self] in
            self?.finish(.callback(items))
        }
    }

    private func send(_ data: Data, on connection: NWConnection, then completion: (@Sendable () -> Void)? = nil) {
        connection.send(content: data, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
            connection.cancel()
            completion?()
        })
    }
}

/// 回环回调用到的最小 HTTP/1.1 解析与应答（纯函数，单测覆盖）。
enum LoopbackHTTP {
    struct RequestHead: Equatable {
        var method: String
        /// 请求目标里 `?` 之前的部分（百分号编码原样）。
        var path: String
        /// 解码后的 query。
        var queryItems: [URLQueryItem]
    }

    /// 请求头读完（遇到空行）才解析；还没读完返回 nil。请求行不合法时返回 method 为空的结果，由调用方回 400。
    static func parseRequestHead(_ data: Data) -> RequestHead? {
        let terminator = Data("\r\n\r\n".utf8)
        guard let end = data.range(of: terminator) else { return nil }
        let head = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self)
        let requestLine = head.split(separator: "\r\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        let parts = requestLine.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1."), parts[1].hasPrefix("/") else {
            return RequestHead(method: "", path: "", queryItems: [])
        }
        let target = parts[1]
        let path: String
        let query: String?
        if let mark = target.firstIndex(of: "?") {
            path = String(target[..<mark])
            query = String(target[target.index(after: mark)...])
        } else {
            path = target
            query = nil
        }
        var components = URLComponents()
        // 表单编码里 `+` 表示空格（Gitea 回调的 error_description 用 url.Values.Encode，空格编成 `+`）。
        components.percentEncodedQuery = query?.replacingOccurrences(of: "+", with: "%20")
        return RequestHead(method: parts[0], path: path, queryItems: components.queryItems ?? [])
    }

    static func response(status: Int, html: String?) -> Data {
        let reason: String
        switch status {
        case 200: reason = "OK"
        case 404: reason = "Not Found"
        case 405: reason = "Method Not Allowed"
        default: reason = "Bad Request"
        }
        let body = Data((html ?? "\(status) \(reason)\n").utf8)
        let contentType = html == nil ? "text/plain; charset=utf-8" : "text/html; charset=utf-8"
        let head = [
            "HTTP/1.1 \(status) \(reason)",
            "Content-Type: \(contentType)",
            "Content-Length: \(body.count)",
            "Cache-Control: no-store",
            "Connection: close",
            "",
            "",
        ].joined(separator: "\r\n")
        return Data(head.utf8) + body
    }
}
#endif
