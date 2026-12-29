import Foundation
import Synchronization
@testable import HostingKit

/// 读取 `Fixtures/` 下的录制样本。
enum Fixture {
    static func data(_ name: String) -> Data {
        let url = Bundle.module.resourceURL!.appending(path: "Fixtures/\(name)")
        guard let data = try? Data(contentsOf: url) else {
            fatalError("缺少 fixture：\(name)")
        }
        return data
    }
}

/// 测试用的假服务端：按「方法 + 路径 + query 子集」匹配预设响应，并记录收到的请求。
///
/// 请求真正经过 `URLSessionTransport` → `URLSession` → `StubURLProtocol`，不发真实网络请求。
/// Swift Testing 默认并行跑测试，所以每个 server 有自己的 id，由 `TaggedTransport` 写进请求头，
/// `StubURLProtocol` 据此找回对应的 server，互不串扰。
final class StubServer: Sendable {
    struct Recorded: Sendable {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: Data?

        func header(_ name: String) -> String? {
            headers.first { $0.key.lowercased() == name.lowercased() }?.value
        }

        var query: [String: String] {
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return Dictionary(items.map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
        }

        var jsonBody: [String: Any]? {
            body.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
    }

    enum Reply: Sendable {
        case response(status: Int, headers: [String: String], body: Data)
        case failure(URLError.Code)
    }

    private struct Route: Sendable {
        var method: String
        var path: String
        var query: [String: String]
        var reply: Reply
    }

    private struct State {
        var routes: [Route] = []
        var requests: [Recorded] = []
    }

    static let headerName = "X-Stub-Server"
    static let registry = Mutex<[String: StubServer]>([:])

    let id = UUID().uuidString
    private let state = Mutex(State())
    let now: Date

    init(now: Date = Date(timeIntervalSince1970: 1_717_200_000)) {
        self.now = now
        Self.registry.withLock { $0[id] = self }
    }

    /// 注册一条路由。`path` 是百分号编码后的路径（例如 `/api/v1/repos/o/r/commits/feature%2Fx/statuses`）；
    /// `query` 只要求是请求 query 的子集。后注册的同路由优先，便于覆盖。
    func on(
        _ method: String = "GET",
        _ path: String,
        query: [String: String] = [:],
        status: Int = 200,
        headers: [String: String] = ["Content-Type": "application/json"],
        fixture: String? = nil,
        body: String? = nil
    ) {
        let data = fixture.map(Fixture.data) ?? Data((body ?? "").utf8)
        state.withLock {
            $0.routes.insert(Route(method: method, path: path, query: query, reply: .response(status: status, headers: headers, body: data)), at: 0)
        }
    }

    func fail(_ method: String = "GET", _ path: String, with code: URLError.Code) {
        state.withLock {
            $0.routes.insert(Route(method: method, path: path, query: [:], reply: .failure(code)), at: 0)
        }
    }

    var requests: [Recorded] { state.withLock { $0.requests } }

    func requests(to path: String) -> [Recorded] {
        requests.filter { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.percentEncodedPath == path }
    }

    func handle(_ request: Recorded) -> Reply {
        state.withLock { state in
            state.requests.append(request)
            let path = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
            let query = request.query
            let route = state.routes.first { route in
                route.method == request.method
                    && route.path == path
                    && route.query.allSatisfy { query[$0.key] == $0.value }
            }
            return route?.reply ?? .response(
                status: 599,
                headers: [:],
                body: Data("{\"message\":\"no stub for \(request.method) \(request.url.absoluteString)\"}".utf8)
            )
        }
    }

    // MARK: 客户端

    var transport: any HTTPTransport { TaggedTransport(serverID: id) }

    var configuration: HostingClientConfiguration {
        let now = self.now
        return HostingClientConfiguration(transport: transport, appVersion: "4.0.0-test", now: { now })
    }

    #if canImport(Darwin)
    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [StubURLProtocol.self]
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()
    #endif
}

#if canImport(Darwin)
/// 给请求打上 server id，再交给真正的 `URLSessionTransport`（会话里只注册了 `StubURLProtocol`）。
struct TaggedTransport: HTTPTransport {
    let serverID: String

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        var tagged = request
        tagged.headers[StubServer.headerName] = serverID
        return try await URLSessionTransport(session: StubServer.session).send(tagged)
    }
}

final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let id = request.value(forHTTPHeaderField: StubServer.headerName),
              let server = StubServer.registry.withLock({ $0[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        var headers = request.allHTTPHeaderFields ?? [:]
        headers[StubServer.headerName] = nil
        let recorded = StubServer.Recorded(
            method: request.httpMethod ?? "GET",
            url: url,
            headers: headers,
            body: request.httpBody ?? Self.read(request.httpBodyStream)
        )
        switch server.handle(recorded) {
        case let .failure(code):
            client?.urlProtocol(self, didFailWithError: URLError(code))
        case let .response(status, headers, body):
            let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        }
    }

    override func stopLoading() {}

    private static func read(_ stream: InputStream?) -> Data? {
        guard let stream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            guard count > 0 else { break }
            data.append(buffer, count: count)
        }
        return data
    }
}
#else
/// Linux 上没有 `URLSessionTransport`，直接把请求交给对应的 server。
struct TaggedTransport: HTTPTransport {
    let serverID: String

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        guard let server = StubServer.registry.withLock({ $0[serverID] }) else { throw URLError(.unsupportedURL) }
        switch server.handle(StubServer.Recorded(method: request.method, url: request.url, headers: request.headers, body: request.body)) {
        case let .failure(code): throw URLError(code)
        case let .response(status, headers, body): return HTTPResponse(statusCode: status, headers: headers, body: body)
        }
    }
}
#endif

// MARK: - 常用测试数据

enum TestEndpoints {
    static let gitea = HostingEndpoint.gitea("https://git.example.com:3000")!
    static let ghes = HostingEndpoint.gitHubEnterprise("https://github.corp.example.com")!

    static func giteaClient(_ server: StubServer, token: String = "gitea-pat") -> GiteaClient {
        GiteaClient(endpoint: gitea, token: token, configuration: server.configuration)
    }

    static func gitHubClient(_ server: StubServer, endpoint: HostingEndpoint = .gitHubDotCom, token: String = "gho_test") -> GitHubClient {
        GitHubClient(endpoint: endpoint, token: token, configuration: server.configuration)
    }
}

extension Date {
    static func iso(_ text: String) -> Date {
        try! Date(text, strategy: .iso8601)
    }
}
