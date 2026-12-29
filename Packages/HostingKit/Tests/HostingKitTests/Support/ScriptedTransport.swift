import Foundation
import Synchronization
@testable import HostingKit

/// 按顺序回放预设响应的传输层（不经 URLSession，不发任何网络请求），并记录收到的请求。
/// 适合「同一地址多次请求、每次回复不同」的场景（设备码轮询、401 后续期重试）。
final class ScriptedTransport: HTTPTransport, Sendable {
    enum Step: Sendable {
        case json(status: Int, String)
        case failure(URLError.Code)
    }

    private struct State {
        var steps: [Step]
        var requests: [HTTPRequest] = []
        var onSend: (@Sendable (HTTPRequest) -> Void)?
    }

    private let state: Mutex<State>

    init(_ steps: [Step] = []) {
        state = Mutex(State(steps: steps))
    }

    func enqueue(_ step: Step) {
        state.withLock { $0.steps.append(step) }
    }

    /// 每次收到请求时回调（在回复之前），测试用来推进假时钟等。
    func onSend(_ handler: @escaping @Sendable (HTTPRequest) -> Void) {
        state.withLock { $0.onSend = handler }
    }

    var requests: [HTTPRequest] { state.withLock { $0.requests } }

    func send(_ request: HTTPRequest) async throws -> HTTPResponse {
        let (step, hook): (Step?, (@Sendable (HTTPRequest) -> Void)?) = state.withLock { state in
            state.requests.append(request)
            return (state.steps.isEmpty ? nil : state.steps.removeFirst(), state.onSend)
        }
        hook?(request)
        switch step {
        case let .json(status, body)?:
            return HTTPResponse(statusCode: status, headers: ["Content-Type": "application/json"], body: Data(body.utf8))
        case let .failure(code)?:
            throw URLError(code)
        case nil:
            return HTTPResponse(statusCode: 599, body: Data(#"{"message":"script exhausted"}"#.utf8))
        }
    }

    func configuration(clock: ManualClock) -> HostingClientConfiguration {
        HostingClientConfiguration(transport: self, appVersion: "4.0.0-test", now: { clock.now })
    }
}

/// 手动推进的时钟：`sleep` 不真的等，只把时间往前拨，并记下每次等了多久。
final class ManualClock: Sendable {
    private struct State {
        var now: Date
        var sleeps: [Duration] = []
    }

    private let state: Mutex<State>

    init(_ start: Date = Date(timeIntervalSince1970: 1_717_200_000)) {
        state = Mutex(State(now: start))
    }

    var now: Date { state.withLock { $0.now } }
    var sleeps: [Duration] { state.withLock { $0.sleeps } }

    func advance(by seconds: TimeInterval) {
        state.withLock { $0.now = $0.now.addingTimeInterval(seconds) }
    }

    /// 作为注入的 `sleep`：记录时长并推进时钟。
    var sleep: @Sendable (Duration) async throws -> Void {
        { [self] duration in
            try Task.checkCancellation()
            state.withLock { state in
                state.sleeps.append(duration)
                state.now = state.now.addingTimeInterval(TimeInterval(duration.components.seconds))
            }
        }
    }
}

extension HTTPRequest {
    /// 表单编码请求体解码成字典。
    var formFields: [String: String] {
        guard let body, let text = String(data: body, encoding: .utf8) else { return [:] }
        var components = URLComponents()
        components.percentEncodedQuery = text
        return Dictionary((components.queryItems ?? []).map { ($0.name, $0.value ?? "") }, uniquingKeysWith: { _, last in last })
    }

    func header(_ name: String) -> String? {
        headers.first { $0.key.lowercased() == name.lowercased() }?.value
    }
}
