#if canImport(CryptoKit)
import Foundation
import Testing
@testable import HostingKit

@Suite("GitHub OAuth 设备码流程")
struct GitHubOAuthTests {
    private let configuration = GitHubOAuthConfiguration(clientID: "client-id-123")

    private static let codeJSON = #"""
    {"device_code":"3584d83530557fdd1f46af8289938c8ef79f9dc5","user_code":"WDJB-MJHT",
     "verification_uri":"https://github.com/login/device","expires_in":900,"interval":5}
    """#

    private func flow(_ transport: ScriptedTransport, _ clock: ManualClock) -> GitHubDeviceFlow {
        GitHubDeviceFlow(configuration: configuration, clientConfiguration: transport.configuration(clock: clock), sleep: clock.sleep)
    }

    private func code(_ clock: ManualClock, expiresIn: TimeInterval = 900, interval: Int = 5) -> GitHubDeviceCode {
        GitHubDeviceCode(deviceCode: "dev-code", userCode: "WDJB-MJHT",
                         verificationURI: URL(string: "https://github.com/login/device")!,
                         expiresAt: clock.now.addingTimeInterval(expiresIn), interval: interval)
    }

    @Test("取码：POST /login/device/code，表单带 client_id 与 scope，不带 secret")
    func requestCode() async throws {
        let transport = ScriptedTransport([.json(status: 200, Self.codeJSON)])
        let clock = ManualClock()
        let code = try await flow(transport, clock).requestCode()
        #expect(code.userCode == "WDJB-MJHT")
        #expect(code.deviceCode == "3584d83530557fdd1f46af8289938c8ef79f9dc5")
        #expect(code.verificationURI.absoluteString == "https://github.com/login/device")
        #expect(code.interval == 5)
        #expect(code.expiresAt == clock.now.addingTimeInterval(900))

        let request = try #require(transport.requests.first)
        #expect(request.method == "POST")
        #expect(request.url.absoluteString == "https://github.com/login/device/code")
        #expect(request.header("Accept") == "application/json")
        #expect(request.header("Content-Type") == "application/x-www-form-urlencoded")
        #expect(request.header("Authorization") == nil)
        #expect(request.formFields == ["client_id": "client-id-123", "scope": "repo user workflow"])
        let raw = String(decoding: request.body ?? Data(), as: UTF8.self)
        #expect(raw.contains("scope=repo%20user%20workflow"))
    }

    @Test("取码失败：OAuth App 没开设备码流程 / HTTP 错误 / 缺字段")
    func requestCodeErrors() async throws {
        let clock = ManualClock()
        let disabled = ScriptedTransport([.json(status: 200, #"{"error":"device_flow_disabled","error_description":"Device Flow must be explicitly enabled for this App"}"#)])
        await #expect(throws: HostingError.oauth(.exchangeFailed(error: "device_flow_disabled", description: "Device Flow must be explicitly enabled for this App"))) {
            _ = try await flow(disabled, clock).requestCode()
        }
        let unknownClient = ScriptedTransport([.json(status: 404, #"{"error":"Not Found"}"#)])
        await #expect(throws: HostingError.oauth(.exchangeFailed(error: "Not Found", description: nil))) {
            _ = try await flow(unknownClient, clock).requestCode()
        }
        let down = ScriptedTransport([.json(status: 503, "oops")])
        await #expect(throws: HostingError.http(status: 503, message: nil)) {
            _ = try await flow(down, clock).requestCode()
        }
        let partial = ScriptedTransport([.json(status: 200, #"{"device_code":"x"}"#)])
        await #expect(throws: HostingError.self) {
            _ = try await flow(partial, clock).requestCode()
        }
        let offline = ScriptedTransport([.failure(.notConnectedToInternet)])
        await #expect(throws: HostingError.self) {
            _ = try await flow(offline, clock).requestCode()
        }
    }

    @Test("轮询：先等一个间隔；pending 照原间隔继续，拿到 token 结束；请求体正确")
    func pollUntilToken() async throws {
        let transport = ScriptedTransport([
            .json(status: 200, #"{"error":"authorization_pending","error_description":"pending"}"#),
            .json(status: 200, #"{"error":"authorization_pending"}"#),
            .json(status: 200, #"{"access_token":"gho_abc","token_type":"bearer","scope":"repo,user,workflow"}"#),
        ])
        let clock = ManualClock()
        let token = try await flow(transport, clock).pollForToken(code(clock))
        #expect(token == "gho_abc")
        #expect(clock.sleeps == [.seconds(5), .seconds(5), .seconds(5)])
        #expect(transport.requests.count == 3)
        let request = try #require(transport.requests.first)
        #expect(request.url.absoluteString == "https://github.com/login/oauth/access_token")
        #expect(request.formFields == [
            "client_id": "client-id-123",
            "device_code": "dev-code",
            "grant_type": "urn:ietf:params:oauth:grant-type:device_code",
        ])
        #expect(request.formFields["client_secret"] == nil)
    }

    @Test("slow_down：间隔加 5 秒并保持；平台给更大的新间隔时取它")
    func slowDown() async throws {
        let transport = ScriptedTransport([
            .json(status: 200, #"{"error":"slow_down"}"#),
            .json(status: 200, #"{"error":"authorization_pending"}"#),
            .json(status: 200, #"{"error":"slow_down","interval":20}"#),
            .json(status: 200, #"{"access_token":"gho_x"}"#),
        ])
        let clock = ManualClock()
        _ = try await flow(transport, clock).pollForToken(code(clock))
        #expect(clock.sleeps == [.seconds(5), .seconds(10), .seconds(10), .seconds(20)])
    }

    @Test("间隔计算是纯函数")
    func nextInterval() {
        #expect(GitHubDeviceFlow.nextInterval(after: .pending, current: 5) == 5)
        #expect(GitHubDeviceFlow.nextInterval(after: .slowDown(interval: nil), current: 5) == 10)
        #expect(GitHubDeviceFlow.nextInterval(after: .slowDown(interval: 7), current: 5) == 10)
        #expect(GitHubDeviceFlow.nextInterval(after: .slowDown(interval: 30), current: 5) == 30)
    }

    @Test("轮询回复解析：GitHub 出错也回 200；4xx JSON 同样按 error 判断")
    func interpret() {
        let now = Date()
        func outcome(_ status: Int, _ body: String) -> GitHubDeviceFlow.PollOutcome {
            GitHubDeviceFlow.interpretPoll(HTTPResponse(statusCode: status, body: Data(body.utf8)), now: now)
        }
        #expect(outcome(200, #"{"access_token":"t"}"#) == .token("t"))
        #expect(outcome(200, #"{"error":"authorization_pending"}"#) == .pending)
        #expect(outcome(400, #"{"error":"slow_down","interval":15}"#) == .slowDown(interval: 15))
        #expect(outcome(200, #"{"error":"expired_token"}"#) == .failure(.oauth(.expired)))
        #expect(outcome(200, #"{"error":"access_denied","error_description":"denied"}"#) == .failure(.oauth(.denied(error: "access_denied", description: "denied"))))
        #expect(outcome(200, #"{"error":"incorrect_device_code"}"#) == .failure(.oauth(.exchangeFailed(error: "incorrect_device_code", description: nil))))
        #expect(outcome(502, "<html>") == .failure(.http(status: 502, message: nil)))
        #expect(outcome(200, "{}") == .failure(.decoding("token response has neither access_token nor error")))
    }

    @Test("码过期：平台回 expired_token，或本地时间已过 expires_in 不再请求")
    func expired() async throws {
        let clock = ManualClock()
        let reported = ScriptedTransport([.json(status: 200, #"{"error":"expired_token"}"#)])
        await #expect(throws: HostingError.oauth(.expired)) {
            _ = try await flow(reported, clock).pollForToken(code(clock))
        }

        let local = ScriptedTransport(Array(repeating: .json(status: 200, #"{"error":"authorization_pending"}"#), count: 10))
        let localClock = ManualClock()
        await #expect(throws: HostingError.oauth(.expired)) {
            _ = try await flow(local, localClock).pollForToken(code(localClock, expiresIn: 12, interval: 5))
        }
        // 5、10 秒各请求一次；15 秒时已过期，不再发请求。
        #expect(local.requests.count == 2)
    }

    @Test("用户拒绝授权")
    func denied() async throws {
        let transport = ScriptedTransport([.json(status: 200, #"{"error":"access_denied","error_description":"The user has denied your application access."}"#)])
        let clock = ManualClock()
        await #expect(throws: HostingError.oauth(.denied(error: "access_denied", description: "The user has denied your application access."))) {
            _ = try await flow(transport, clock).pollForToken(code(clock))
        }
    }

    @Test("其它错误（fixture：bad_verification_code）")
    func otherError() async throws {
        let body = String(decoding: Fixture.data("github/oauth-error.json"), as: UTF8.self)
        let transport = ScriptedTransport([.json(status: 200, body)])
        let clock = ManualClock()
        await #expect(throws: HostingError.oauth(.exchangeFailed(error: "bad_verification_code", description: "The code passed is incorrect or expired."))) {
            _ = try await flow(transport, clock).pollForToken(code(clock))
        }
    }

    @Test("fixture 里的成功回复")
    func fixtureToken() async throws {
        let body = String(decoding: Fixture.data("github/oauth-token.json"), as: UTF8.self)
        let transport = ScriptedTransport([.json(status: 200, body)])
        let clock = ManualClock()
        #expect(try await flow(transport, clock).pollForToken(code(clock)) == "gho_16C7e42F292c6912E7710c838347Ae178B4a")
    }

    @Test("取消：等待中的轮询立即结束，不再发请求")
    func cancellation() async throws {
        let transport = ScriptedTransport()
        let clock = ManualClock()
        let flow = GitHubDeviceFlow(
            configuration: configuration,
            clientConfiguration: transport.configuration(clock: clock),
            sleep: { try await Task.sleep(for: $0) }
        )
        let code = code(clock, interval: 60)
        let task = Task { try await flow.pollForToken(code) }
        task.cancel()
        await #expect(throws: CancellationError.self) { _ = try await task.value }
        #expect(transport.requests.isEmpty)
    }

    @Test("Enterprise 端点用实例网页域名")
    func enterprise() async throws {
        let transport = ScriptedTransport([.json(status: 200, Self.codeJSON)])
        let clock = ManualClock()
        let flow = GitHubDeviceFlow(configuration: configuration, clientConfiguration: transport.configuration(clock: clock),
                                    endpoint: TestEndpoints.ghes, sleep: clock.sleep)
        _ = try await flow.requestCode()
        #expect(transport.requests.first?.url.absoluteString == "https://github.corp.example.com/login/device/code")
    }
}
#endif
