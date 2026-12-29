#if canImport(CryptoKit)
import Foundation
import Network
import Testing
@testable import HostingKit

@Suite("回环回调：HTTP 请求解析")
struct LoopbackHTTPTests {
    private func head(_ text: String) -> LoopbackHTTP.RequestHead? {
        LoopbackHTTP.parseRequestHead(Data(text.utf8))
    }

    @Test("读到空行才解析；解出方法、路径与解码后的 query")
    func parse() throws {
        #expect(head("GET /?code=abc&state=s HTTP/1.1\r\nHost: 127.0.0.1\r\n") == nil)
        let parsed = try #require(head("GET /?code=abc%2Fd&state=s1&error_description=The+user+denied HTTP/1.1\r\nHost: 127.0.0.1:5\r\n\r\n"))
        #expect(parsed.method == "GET")
        #expect(parsed.path == "/")
        #expect(parsed.queryItems == [
            URLQueryItem(name: "code", value: "abc/d"),
            URLQueryItem(name: "state", value: "s1"),
            URLQueryItem(name: "error_description", value: "The user denied"),
        ])
    }

    @Test("其它路径、没有 query、坏请求行")
    func edgeCases() {
        #expect(head("GET /favicon.ico HTTP/1.1\r\n\r\n")?.path == "/favicon.ico")
        #expect(head("GET / HTTP/1.1\r\n\r\n")?.queryItems == [])
        #expect(head("garbage\r\n\r\n")?.method == "")
        #expect(head("GET http://evil/ HTTP/1.1\r\n\r\n")?.method == "")
        #expect(head("GET / SPDY/3\r\n\r\n")?.method == "")
    }

    @Test("应答：状态行、长度、不缓存、关连接")
    func response() {
        let text = String(decoding: LoopbackHTTP.response(status: 200, html: "<p>好</p>"), as: UTF8.self)
        #expect(text.hasPrefix("HTTP/1.1 200 OK\r\n"))
        #expect(text.contains("Content-Type: text/html; charset=utf-8\r\n"))
        #expect(text.contains("Content-Length: \(Data("<p>好</p>".utf8).count)\r\n"))
        #expect(text.contains("Cache-Control: no-store\r\n"))
        #expect(text.contains("Connection: close\r\n"))
        #expect(text.hasSuffix("\r\n\r\n<p>好</p>"))
        #expect(String(decoding: LoopbackHTTP.response(status: 404, html: nil), as: UTF8.self).hasPrefix("HTTP/1.1 404 Not Found"))
    }
}

/// 真起监听（只绑 127.0.0.1），用原始 TCP 连过去发请求。不连任何外部地址。
@Suite("回环回调：真实监听", .serialized)
struct LoopbackRedirectServerTests {
    private static let pages = LoopbackRedirectServer.Pages(success: "<p>SUCCESS</p>", failure: "<p>FAILURE</p>")

    /// 发一段原始请求，读完整个回复（服务端回完就关连接）。
    private func exchange(port: UInt16, _ request: String) async throws -> String {
        let connection = NWConnection(host: .ipv4(.loopback), port: NWEndpoint.Port(rawValue: port)!, using: .tcp)
        let queue = DispatchQueue(label: "loopback-test-client")
        defer { connection.cancel() }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            let once = OnceFlag()
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: if once.take() { continuation.resume() }
                case let .failed(error): if once.take() { continuation.resume(throwing: error) }
                default: break
                }
            }
            connection.start(queue: queue)
        }
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
            connection.send(content: Data(request.utf8), completion: .contentProcessed { error in
                if let error { continuation.resume(throwing: error) } else { continuation.resume() }
            })
        }
        var received = Data()
        while true {
            let (chunk, done): (Data?, Bool) = try await withCheckedThrowingContinuation { continuation in
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let error, data == nil { continuation.resume(throwing: error) } else { continuation.resume(returning: (data, isComplete)) }
                }
            }
            if let chunk { received.append(chunk) }
            if done || chunk == nil { break }
        }
        return String(decoding: received, as: UTF8.self)
    }

    @Test("redirect_uri 是 127.0.0.1 的随机端口")
    func redirectURI() async throws {
        let server = try await LoopbackRedirectServer.start(expectedState: "s", pages: Self.pages)
        defer { server.cancel() }
        #expect(server.port > 0)
        #expect(server.redirectURI.absoluteString == "http://127.0.0.1:\(server.port)/")
    }

    @Test("state 不符 / 其它路径 / 非 GET 不结束等待；state 相符的那次回成功页并交出 query")
    func acceptsMatchingStateOnce() async throws {
        let server = try await LoopbackRedirectServer.start(expectedState: "good-state", pages: Self.pages)
        defer { server.cancel() }
        let waiting = Task { try await server.waitForCallback() }

        let forged = try await exchange(port: server.port, "GET /?code=evil&state=bad HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(forged.hasPrefix("HTTP/1.1 400"))
        let favicon = try await exchange(port: server.port, "GET /favicon.ico HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(favicon.hasPrefix("HTTP/1.1 404"))
        let post = try await exchange(port: server.port, "POST /?code=x&state=good-state HTTP/1.1\r\nContent-Length: 0\r\n\r\n")
        #expect(post.hasPrefix("HTTP/1.1 405"))

        let real = try await exchange(port: server.port, "GET /?code=the-code&state=good-state HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
        #expect(real.hasPrefix("HTTP/1.1 200"))
        #expect(real.hasSuffix("<p>SUCCESS</p>"))

        let items = try await waiting.value
        #expect(items.first { $0.name == "code" }?.value == "the-code")
        // 只接受一次：结束后再等拿到的仍是这一次的结果。
        #expect(try await server.waitForCallback() == items)
    }

    @Test("回调带 error：回失败页，同样交出 query 由调用方判断")
    func errorCallback() async throws {
        let server = try await LoopbackRedirectServer.start(expectedState: "s", pages: Self.pages)
        defer { server.cancel() }
        async let items = server.waitForCallback()
        let reply = try await exchange(port: server.port, "GET /?error=access_denied&state=s HTTP/1.1\r\n\r\n")
        #expect(reply.hasSuffix("<p>FAILURE</p>"))
        #expect(try await items.contains { $0.name == "error" && $0.value == "access_denied" })
    }

    @Test("超时抛 .timedOut；取消抛 CancellationError")
    func timeoutAndCancel() async throws {
        let slow = try await LoopbackRedirectServer.start(expectedState: "s", pages: Self.pages, timeout: .milliseconds(100))
        await #expect(throws: HostingError.oauth(.timedOut)) { _ = try await slow.waitForCallback() }

        let cancelled = try await LoopbackRedirectServer.start(expectedState: "s", pages: Self.pages)
        let waiting = Task { try await cancelled.waitForCallback() }
        try await Task.sleep(for: .milliseconds(20))
        cancelled.cancel()
        await #expect(throws: CancellationError.self) { _ = try await waiting.value }
        // 结束后再等也立即得到同一结果。
        await #expect(throws: CancellationError.self) { _ = try await cancelled.waitForCallback() }
    }
}

/// 只放行第一次的标记（continuation 只能 resume 一次）。
private final class OnceFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var taken = false

    func take() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if taken { return false }
        taken = true
        return true
    }
}
#endif
