import Foundation
import HostingKit
import Synchronization

/// App 层托管测试用的假服务端：请求经 `URLSessionTransport` → `URLSession` → `HostingStubProtocol`（`URLProtocol` 桩），
/// 不发真实网络请求。Swift Testing 并行跑测试，每个桩有自己的 id，写进请求头找回（同 HostingKit 的 `StubServer`）。
nonisolated final class HostingStub: Sendable {
    struct Request: Sendable {
        var method: String
        var url: URL
        var headers: [String: String]
        var body: Data?

        var path: String { URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? "" }

        func header(_ name: String) -> String? {
            headers.first { $0.key.lowercased() == name.lowercased() }?.value
        }
    }

    private struct Route: Sendable {
        var method: String
        var url: String
        var status: Int
        var body: Data
        /// 非空时按请求的 `page` / `limit`（`per_page`）切页返回，`body` 不用。
        var pagedItems: [String]?

        func responseBody(for request: Request) -> Data {
            guard let pagedItems else { return body }
            let query = URLComponents(url: request.url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            func number(_ names: String...) -> Int? {
                query.first { names.contains($0.name) }?.value.flatMap(Int.init)
            }
            let size = min(max(number("limit", "per_page") ?? 50, 1), 100)
            let start = (max(number("page") ?? 1, 1) - 1) * size
            return Data("[\(pagedItems.dropFirst(start).prefix(size).joined(separator: ","))]".utf8)
        }
    }

    private struct State {
        var routes: [Route] = []
        var requests: [Request] = []
        var fallback: (@Sendable (Request) -> (Int, Data)?)?
    }

    static let headerName = "X-Hosting-Stub"
    static let registry = Mutex<[String: HostingStub]>([:])

    let id = UUID().uuidString
    private let state = Mutex(State())

    init() {
        Self.registry.withLock { $0[id] = self }
    }

    /// `url` 是不带 query 的完整地址（`https://git.example.com:3000/api/v1/user`）。
    func on(_ url: String, method: String = "GET", status: Int = 200, json: String) {
        state.withLock { $0.routes.insert(Route(method: method, url: url, status: status, body: Data(json.utf8)), at: 0) }
    }

    /// 列表接口：按请求的页码切页，翻过最后一页返回空数组。固定返回同一页的桩会让「翻到空页为止」的客户端一直翻下去，
    /// 条数到一页大小的列表必须用这个。
    func on(_ url: String, pagedItems: [String]) {
        state.withLock { $0.routes.insert(Route(method: "GET", url: url, status: 200, body: Data(), pagedItems: pagedItems), at: 0) }
    }

    /// 没有精确路由时再问这里（按路径前缀批量应答，比如每个提交的 CI 状态）；返回 nil 照旧 599。
    func fallback(_ handler: @escaping @Sendable (Request) -> (Int, Data)?) {
        state.withLock { $0.fallback = handler }
    }

    var requests: [Request] { state.withLock { $0.requests } }

    fileprivate func handle(_ request: Request) -> (Int, Data) {
        state.withLock { state in
            state.requests.append(request)
            var components = URLComponents(url: request.url, resolvingAgainstBaseURL: false)
            components?.query = nil
            let bare = components?.url?.absoluteString ?? ""
            guard let route = state.routes.first(where: { $0.method == request.method && $0.url == bare }) else {
                if let answer = state.fallback?(request) { return answer }
                return (599, Data("{\"message\":\"no stub for \(request.method) \(bare)\"}".utf8))
            }
            return (route.status, route.responseBody(for: request))
        }
    }

    var configuration: HostingClientConfiguration {
        HostingClientConfiguration(transport: TaggedTransport(stubID: id), appVersion: "4.0.0-test")
    }

    static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [HostingStubProtocol.self]
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private struct TaggedTransport: HTTPTransport {
        let stubID: String

        func send(_ request: HTTPRequest) async throws -> HTTPResponse {
            var tagged = request
            tagged.headers[HostingStub.headerName] = stubID
            return try await URLSessionTransport(session: HostingStub.session).send(tagged)
        }
    }
}

nonisolated final class HostingStubProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url,
              let id = request.value(forHTTPHeaderField: HostingStub.headerName),
              let stub = HostingStub.registry.withLock({ $0[id] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        var headers = request.allHTTPHeaderFields ?? [:]
        headers[HostingStub.headerName] = nil
        let (status, body) = stub.handle(HostingStub.Request(method: request.httpMethod ?? "GET", url: url, headers: headers, body: request.httpBody ?? Self.read(request.httpBodyStream)))
        let response = HTTPURLResponse(url: url, statusCode: status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": "application/json"])!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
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
