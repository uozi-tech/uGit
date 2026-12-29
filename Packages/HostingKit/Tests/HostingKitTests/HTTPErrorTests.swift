import Foundation
import Testing
@testable import HostingKit

@Suite("HTTP 错误分类")
struct HTTPErrorClassificationTests {
    let now = Date(timeIntervalSince1970: 1_717_200_000)

    private func classify(_ status: Int, headers: [String: String] = [:], fixture: String? = nil) -> HostingError {
        let body = fixture.map(Fixture.data) ?? Data()
        return APIRequester.error(for: HTTPResponse(statusCode: status, headers: headers, body: body), now: now)
    }

    @Test("401 → unauthorized，带服务端消息")
    func unauthorized() {
        let error = classify(401, fixture: "github/error-bad-credentials.json")
        #expect(error == .unauthorized(message: "Bad credentials"))
        #expect(error.reason == .authentication)
        #expect(!error.isRetryable)
        #expect(error.serverMessage == "Bad credentials")
    }

    @Test("GitHub 主限流：403 + x-ratelimit-remaining: 0，恢复时间取 x-ratelimit-reset")
    func primaryRateLimit() {
        let error = classify(403, headers: ["X-RateLimit-Remaining": "0", "X-RateLimit-Reset": "1717203600"], fixture: "github/error-rate-limit.json")
        #expect(error == .rateLimited(resetAt: Date(timeIntervalSince1970: 1_717_203_600)))
        #expect(error.reason == .rateLimited)
        #expect(error.isRetryable)
    }

    @Test("GitHub 次级限流：403 + retry-after，恢复时间 = now + retry-after")
    func secondaryRateLimitRetryAfter() {
        let error = classify(403, headers: ["Retry-After": "60", "X-RateLimit-Remaining": "4000"], fixture: "github/error-secondary-rate-limit.json")
        #expect(error == .rateLimited(resetAt: now.addingTimeInterval(60)))
    }

    @Test("GitHub 次级限流：只有消息没有头，恢复时间未知")
    func secondaryRateLimitMessageOnly() {
        #expect(classify(403, fixture: "github/error-secondary-rate-limit.json") == .rateLimited(resetAt: nil))
    }

    @Test("429 一律限流（Gitea 等）")
    func tooManyRequests() {
        #expect(classify(429, headers: ["retry-after": "5"]) == .rateLimited(resetAt: now.addingTimeInterval(5)))
        #expect(classify(429) == .rateLimited(resetAt: nil))
    }

    @Test("普通 403 → forbidden")
    func forbidden() {
        let error = classify(403, headers: ["X-RateLimit-Remaining": "4999"], fixture: "github/error-forbidden.json")
        #expect(error == .forbidden(message: "Resource not accessible by integration"))
        #expect(error.reason == .permission)
    }

    @Test("404 → notFound")
    func notFound() {
        #expect(classify(404, fixture: "github/error-not-found.json") == .notFound)
        #expect(classify(404, fixture: "gitea/error-404.json").reason == .notFound)
    }

    @Test("422 校验错误：拼上 errors[0].message")
    func validation() {
        let error = classify(422, fixture: "github/error-validation.json")
        #expect(error == .http(status: 422, message: "Validation Failed: A pull request already exists for octocat:feature/x."))
        #expect(error.reason == .rejected)
        #expect(!error.isRetryable)
    }

    @Test("Gitea 409 消息")
    func giteaConflict() {
        let error = classify(409, fixture: "gitea/error-409.json")
        guard case let .http(status, message) = error else {
            Issue.record("应为 .http，实际 \(error)")
            return
        }
        #expect(status == 409)
        #expect(message?.hasPrefix("pull request already exists") == true)
    }

    @Test("5xx 可重试；非 JSON 响应体没有消息")
    func serverError() {
        let error = APIRequester.error(for: HTTPResponse(statusCode: 502, body: Data("<html>Bad Gateway</html>".utf8)), now: now)
        #expect(error == .http(status: 502, message: nil))
        #expect(error.reason == .server)
        #expect(error.isRetryable)
    }

    @Test("其它分类")
    func otherReasons() {
        #expect(HostingError.network("offline").reason == .network)
        #expect(HostingError.network("offline").isRetryable)
        #expect(HostingError.decoding("x").reason == .unexpectedResponse)
        #expect(HostingError.tooManyResults(limit: 1).reason == .unexpectedResponse)
        #expect(HostingError.oauth(.stateMismatch).reason == .signInFailed)
    }
}

@Suite("传输层与翻页工具")
struct TransportUtilityTests {
    @Test("Link 头解析 rel=next")
    func linkHeader() {
        let header = #"<https://api.github.com/user/repos?page=2&per_page=100>; rel="next", <https://api.github.com/user/repos?page=5&per_page=100>; rel="last""#
        #expect(LinkHeader.next(in: header)?.absoluteString == "https://api.github.com/user/repos?page=2&per_page=100")
        let lastOnly = #"<https://api.github.com/user/repos?page=1>; rel="prev", <https://api.github.com/user/repos?page=5>; rel="last""#
        #expect(LinkHeader.next(in: lastOnly) == nil)
        #expect(LinkHeader.next(in: nil) == nil)
        #expect(LinkHeader.next(in: "garbage") == nil)
    }

    @Test("页大小爬升（同 GitHub Desktop 的表）", arguments: [
        ("page=2&per_page=10", "page=2&per_page=10"),
        ("page=3&per_page=10", "page=2&per_page=20"),
        ("page=3&per_page=20", "page=2&per_page=40"),
        ("page=3&per_page=40", "page=2&per_page=80"),
        ("page=3&per_page=80", "page=3&per_page=80"),
        ("page=6&per_page=80", "page=5&per_page=100"),
        ("page=6&per_page=100", "page=6&per_page=100"),
    ])
    func increasingPageSize(input: String, expected: String) throws {
        let url = try #require(URL(string: "https://api.github.com/repos/o/r/pulls?state=all&\(input)"))
        let next = GitHubClient.nextPageURLWithIncreasingSize(url)
        let expectedURL = try #require(URL(string: "https://api.github.com/repos/o/r/pulls?state=all&\(expected)"))
        let query = { (url: URL) in
            Dictionary(uniqueKeysWithValues: (URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        }
        #expect(query(next) == query(expectedURL))
    }

    @Test("路径段逐段编码：ref 里的 / 变成 %2F")
    func pathEncoding() {
        let requester = APIRequester(
            baseURL: TestEndpoints.gitea.apiURL,
            token: "",
            scheme: .token,
            accept: "application/json",
            configuration: HostingClientConfiguration(transport: ScriptedTransport([]), appVersion: "1")
        )
        let url = requester.url(["repos", "jacky", "uGit", "commits", "feature/x #1", "statuses"], query: [URLQueryItem(name: "limit", value: "100")])
        #expect(url.absoluteString == "https://git.example.com:3000/api/v1/repos/jacky/uGit/commits/feature%2Fx%20%231/statuses?limit=100")
    }

    @Test("同源判断考虑默认端口")
    func sameOrigin() throws {
        let requester = APIRequester(
            baseURL: HostingEndpoint.gitHubDotComAPIURL,
            token: "",
            scheme: .bearer,
            accept: "",
            configuration: HostingClientConfiguration(transport: ScriptedTransport([]), appVersion: "1")
        )
        #expect(requester.isSameOrigin(try #require(URL(string: "https://api.github.com:443/x"))))
        #expect(!requester.isSameOrigin(try #require(URL(string: "https://evil.example.com/x"))))
        #expect(!requester.isSameOrigin(try #require(URL(string: "http://api.github.com/x"))))
    }

    @Test("宽松日期解析")
    func dates() {
        #expect(JSONCoding.date("2024-06-01T10:00:00Z") == Date(timeIntervalSince1970: 1_717_236_000))
        #expect(JSONCoding.date("2024-06-01T18:00:00+08:00") == Date(timeIntervalSince1970: 1_717_236_000))
        #expect(JSONCoding.date("2024-06-01T10:00:00.500Z") == Date(timeIntervalSince1970: 1_717_236_000.5))
        #expect(JSONCoding.date("not a date") == nil)
        #expect(JSONCoding.date(nil) == nil)
    }

    @Test("User-Agent 为 uGit/<版本>")
    func userAgent() {
        #expect(HostingClientConfiguration.userAgent(appVersion: "4.0.0") == "uGit/4.0.0")
    }

    @Test("连接失败 → .network；取消 → CancellationError")
    func networkFailures() async throws {
        let server = StubServer()
        server.fail("GET", "/api/v1/user", with: .notConnectedToInternet)
        await #expect {
            _ = try await TestEndpoints.giteaClient(server).authenticatedAccount()
        } throws: { error in
            guard case .network = error as? HostingError else { return false }
            return true
        }

        server.fail("GET", "/api/v1/repos/a/b", with: .cancelled)
        await #expect(throws: CancellationError.self) {
            _ = try await TestEndpoints.giteaClient(server).repository(owner: "a", name: "b")
        }
    }
}
