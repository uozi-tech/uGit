import Foundation
import HostingKit
import Synchronization

/// `pull-request`：内核决定请求什么、怎么解读，网络由调用方代发，所以令牌、代理、证书和缓存都不进内核。
///
/// 标准输入第一行是要做的事；之后内核每要一次网络，就往标准输出写一行 `{"call":{…}}`，调用方回一行 `{"id",…}`（可以乱序、并发）。
/// 最后一行是和别的命令一样的结果。
enum PullRequestSession {
    struct Input: Decodable {
        var operation: String
        var host: PullRequestHost
        var base: String
        var repository: String
        var owner: String
        var name: String
        var authenticated: Bool
        var number: Int?
        var page: Int?
        var state: String?
        var mergeMethod: String?
        var action: PullRequestAction?
        var branch: String?
        var deleteBranch: Bool?
        var creation: PullRequestCreation?
        var check: PullRequestCheckRequest?
    }

    static func run() async throws {
        let transport = CallerTransport()
        // 单次运行时从标准输入接着读回复；常驻时由 `Server` 按请求号转来。
        let first: Data?
        if let context = Server.context {
            Server.connect(context.id, to: transport)
            first = context.input
        } else {
            first = readLine().map { Data($0.utf8) }
            transport.listen()
        }
        defer { if let context = Server.context { Server.connect(context.id, to: nil) } }
        guard let first, let input = try? JSONDecoder().decode(Input.self, from: first) else {
            throw Failure(code: "invalid_arguments", message: "pull-request needs a JSON object on the first line of standard input")
        }
        let workbench = PullRequestWorkbench(
            host: input.host, base: input.base, repository: input.repository, owner: input.owner, name: input.name,
            isAuthenticated: input.authenticated, transport: transport
        )
        let number = input.number ?? 0, method = input.mergeMethod ?? ""
        switch input.operation {
        case "list": try finish(await workbench.list(page: input.page ?? 1, state: input.state ?? "open"))
        case "detail": try finish(await workbench.detail(number: number, preferredMergeMethod: method))
        case "diff": try finish(await workbench.diff(number: number, page: input.page ?? 1))
        case "timeline": try finish(await workbench.timeline(number: number))
        case "threads": try finish(await workbench.reviewThreads(number: number))
        case "watch": try finish(await workbench.watchComments(number: number))
        case "perform":
            guard let action = input.action else { throw Failure(code: "invalid_arguments", message: "perform needs an action") }
            try await workbench.perform(action, preferredMergeMethod: method)
            try finish([String: String]())
        case "check-log": try finish(await workbench.checkLog(number: number, input.check ?? PullRequestCheckRequest()))
        case "rerun-checks": try finish(await workbench.rerunFailedChecks(number: number, runId: input.check?.runId ?? ""))
        case "delivery": try finish(["pullRequest": await workbench.delivery(branch: input.branch ?? "")])
        case "create":
            guard let creation = input.creation else { throw Failure(code: "invalid_arguments", message: "create needs a creation") }
            try finish(await workbench.create(creation))
        case "merge":
            try await workbench.merge(number: number, branch: input.branch ?? "", method: method, deleteBranch: input.deleteBranch ?? false)
            try finish([String: String]())
        case "enable-auto-merge":
            try await workbench.enableAutoMerge(number: number, branch: input.branch ?? "", method: method)
            try finish([String: String]())
        case "disable-auto-merge":
            try await workbench.disableAutoMerge(number: number, branch: input.branch ?? "")
            try finish([String: String]())
        case "mark-ready":
            try await workbench.markReady(number: number, branch: input.branch ?? "")
            try finish([String: String]())
        default: throw Failure(code: "unknown_command", message: "Unknown pull request operation")
        }
    }

    private static func finish(_ result: some Encodable) throws { try emit(Envelope(ok: true, result: result)) }
}

/// 经标准输入输出请调用方代发请求。
final class CallerTransport: PullRequestTransport, Sendable {
    private struct Call: Encodable {
        var id: Int
        var method: String
        var url: String
        var body: Data?
        /// conditional / brief / log-tail。
        var cache: String?
        var tag: String?
    }

    struct Reply: Decodable, Sendable {
        var id: Int
        var status: Int?
        var body: Data?
        var notModified: Bool?
        var truncated: Bool?
        var error: String?
    }

    private struct State {
        var next = 0
        var closed = false
        var waiting: [Int: CheckedContinuation<PullRequestReply, any Error>] = [:]
    }

    private let state = Mutex(State())

    func receive(_ reply: Reply) {
        let waiting = state.withLock { $0.waiting.removeValue(forKey: reply.id) }
        if let error = reply.error {
            waiting?.resume(throwing: PullRequestFailure(error))
        } else {
            waiting?.resume(returning: PullRequestReply(status: reply.status ?? 0, body: reply.body ?? Data(), notModified: reply.notModified ?? false,
                                                             truncated: reply.truncated ?? false))
        }
    }

    /// 调用方走了，等着的都不会有回音。
    func close() {
        let left = state.withLock { state in
            state.closed = true
            defer { state.waiting = [:] }
            return state.waiting.values
        }
        for continuation in left { continuation.resume(throwing: PullRequestFailure("The caller closed the connection")) }
    }

    func listen() {
        let thread = Thread { [self] in
            let decoder = JSONDecoder()
            while let line = readLine() {
                if let reply = try? decoder.decode(Reply.self, from: Data(line.utf8)) { receive(reply) }
            }
            close()
        }
        thread.start()
    }

    func send(_ call: PullRequestCall) async throws -> PullRequestReply {
        let id = state.withLock { state in
            state.next += 1
            return state.next
        }
        var line = Call(id: id, method: call.method, url: call.url, body: call.body)
        switch call.cache {
        case .conditional: line.cache = "conditional"
        case .brief(let tag): (line.cache, line.tag) = ("brief", tag)
        case .logTail: line.cache = "log-tail"
        case nil: break
        }
        let message = ["call": line]
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let accepted = state.withLock { state in
                    guard !state.closed, !Task.isCancelled else { return false }
                    state.waiting[id] = continuation
                    // 在锁里写，两条不会交错。
                    try? emit(message)
                    return true
                }
                if !accepted { continuation.resume(throwing: CancellationError()) }
            }
        } onCancel: {
            state.withLock { $0.waiting.removeValue(forKey: id) }?.resume(throwing: CancellationError())
        }
    }
}
