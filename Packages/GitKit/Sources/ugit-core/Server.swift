import Foundation
import Synchronization

/// `serve`：常驻的内核。每次操作省掉启动一个程序的时间（约 6 ms，Linux 静态版更多）。
///
/// 启动后先写一行 `{"ready":true,"protocol":1}`。之后每行一个请求 `{"id","arguments","input"?}`，`arguments` 就是平时的命令行，
/// `input` 是平时的标准输入（base64）；每个请求回一行 `{"id","reply"}`，可以并发、乱序。`{"cancel":id}` 终止一个请求，
/// 它的 git 和 hook 一起停，停稳了才回复。
///
/// `pull-request` 要网络时回复里是 `{"call":…}`，调用方用 `{"id","answer":{…}}` 作答，最后才是结果。
///
/// 标准输入关闭时不再接新请求，等正在做的做完再退出：调用方可能是崩了，不能让仓库停在一半。
enum Server {
    struct Request: Decodable {
        var id: Int?
        var arguments: [String]?
        var input: Data?
        var cancel: Int?
        /// 对 `id` 那个请求要的一次网络（`pull-request`）的回复。
        var answer: CallerTransport.Reply?
    }

    /// 当前请求；命令行方式运行时是 `nil`。
    struct Context: Sendable {
        var id: Int
        var input: Data
    }

    @TaskLocal static var context: Context?

    /// 调用方走了之后最多再等这么久，联网的 git 可能一直没有回音。
    private static let lastCall = Duration.seconds(60)

    static func run(_ perform: @escaping @Sendable ([String]) async -> Void) async {
        // 调用方退出后还会往标准输出写，不能因此被信号终止。
        #if !os(Windows)
        signal(SIGPIPE, SIG_IGN)
        #endif
        let running = Running()
        let (lines, continuation) = AsyncStream.makeStream(of: String.self)
        let reader = Thread {
            while let line = readLine() { continuation.yield(line) }
            continuation.finish()
        }
        reader.start()
        write(Data("{\"protocol\":1,\"ready\":true}\n".utf8))
        let decoder = JSONDecoder()
        for await line in lines {
            guard let request = try? decoder.decode(Request.self, from: Data(line.utf8)) else { continue }
            if let id = request.cancel {
                running.cancel(id)
            } else if let id = request.id, let answer = request.answer {
                transports.withLock { $0[id] }?.receive(answer)
            } else if let id = request.id, let arguments = request.arguments {
                running.start(id) {
                    await $context.withValue(Context(id: id, input: request.input ?? Data())) { await perform(arguments) }
                }
            }
        }
        for transport in transports.withLock({ Array($0.values) }) { transport.close() }
        await running.finish(within: lastCall)
    }

    private static let transports = Mutex<[Int: CallerTransport]>([:])

    static func connect(_ id: Int, to transport: CallerTransport?) { transports.withLock { $0[id] = transport } }

    private static let output = Mutex(())

    /// 一次写一整行，不会交错。
    static func write(_ line: Data) {
        output.withLock { _ in try? FileHandle.standardOutput.write(contentsOf: line) }
    }

    private final class Running: Sendable {
        private let tasks = Mutex<[Int: Task<Void, Never>]>([:])

        func start(_ id: Int, _ work: @escaping @Sendable () async -> Void) {
            // 在锁里登记，做得再快也不会先注销后登记。
            tasks.withLock { tasks in
                tasks[id] = Task {
                    await work()
                    self.tasks.withLock { $0[id] = nil }
                }
            }
        }

        func cancel(_ id: Int) { tasks.withLock { $0[id] }?.cancel() }

        func finish(within limit: Duration) async {
            let left = tasks.withLock { Array($0.values) }
            let alarm = Task {
                try await Task.sleep(for: limit)
                for task in left { task.cancel() }
            }
            for task in left { await task.value }
            alarm.cancel()
        }
    }
}
