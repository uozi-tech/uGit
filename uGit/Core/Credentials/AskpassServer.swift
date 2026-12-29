import Darwin
import Foundation

/// `ugit-askpass` 的服务端：本机 Unix socket，每个连接一问一答（协议见 `uGitAskpass/main.swift`）。
///
/// - socket 建在用户私有的 `$TMPDIR` 下，权限 0600，并用 `getpeereid` 核对对端是同一用户；
/// - 请求里的 `token` 必须等于本次运行生成的随机口令（由 broker 校验）；
/// - 接受连接在独立线程上阻塞进行；读请求设 5 秒超时（ugit-askpass 一连上就写完并关写端），
///   回答由 `handler` 异步给出（可能要等用户在弹窗里输入），期间不占用接受线程。
nonisolated final class AskpassServer: @unchecked Sendable {
    struct Request: Sendable, Equatable {
        var token: String
        var session: String
        var prompt: String
    }

    /// 返回要写回给 git 的答案；`nil` 表示拒绝 / 取消。
    typealias Handler = @Sendable (Request) async -> String?

    let socketPath: String
    private let listenDescriptor: Int32
    private let handler: Handler
    private let stopped = NSLock()
    private var isStopped = false

    init(socketPath: String, handler: @escaping Handler) throws {
        self.socketPath = socketPath
        self.handler = handler
        unlink(socketPath)

        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(socketPath.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            close(fd)
            throw POSIXError(.ENAMETOOLONG)
        }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        let bound = withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        chmod(socketPath, 0o600)
        guard listen(fd, 16) == 0 else {
            let code = errno
            close(fd)
            unlink(socketPath)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        listenDescriptor = fd
    }

    deinit {
        stop()
    }

    func start() {
        let thread = Thread { [self] in acceptLoop() }
        thread.name = "ugit.askpass-server"
        thread.start()
    }

    func stop() {
        stopped.lock()
        defer { stopped.unlock() }
        guard !isStopped else { return }
        isStopped = true
        // 先 shutdown 才能把阻塞在 accept 里的线程叫醒（单纯 close 在 Darwin 上不一定）。
        shutdown(listenDescriptor, SHUT_RDWR)
        close(listenDescriptor)
        unlink(socketPath)
    }

    private var shouldStop: Bool {
        stopped.lock()
        defer { stopped.unlock() }
        return isStopped
    }

    private func acceptLoop() {
        while !shouldStop {
            let client = accept(listenDescriptor, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                if shouldStop { return }
                usleep(50_000)
                continue
            }
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard getpeereid(client, &uid, &gid) == 0, uid == getuid() else {
                close(client)
                continue
            }
            var noSigPipe: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 5, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

            guard let request = Self.readRequest(client) else {
                Self.respond(client, answer: nil)
                continue
            }
            let handler = handler
            Task.detached {
                let answer = await handler(request)
                Self.respond(client, answer: answer)
            }
        }
    }

    /// 读一行 JSON 请求（到换行或 EOF 为止，最多 64KB）。
    static func readRequest(_ fd: Int32) -> Request? {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < 65_536 {
            let count = read(fd, &buffer, buffer.count)
            if count < 0 {
                if errno == EINTR { continue }
                return nil
            }
            if count == 0 { break }
            data.append(contentsOf: buffer[0..<count])
            if data.contains(0x0A) { break }
        }
        return decode(data)
    }

    static func decode(_ data: Data) -> Request? {
        let line = data.split(separator: 0x0A, maxSplits: 1, omittingEmptySubsequences: true).first ?? data[...]
        guard let object = try? JSONSerialization.jsonObject(with: Data(line)) as? [String: Any],
              let token = object["token"] as? String,
              let prompt = object["prompt"] as? String
        else { return nil }
        return Request(token: token, session: object["session"] as? String ?? "", prompt: prompt)
    }

    static func encode(answer: String?) -> Data {
        let object: [String: Any] = answer.map { ["ok": true, "answer": $0] } ?? ["ok": false]
        var data = (try? JSONSerialization.data(withJSONObject: object)) ?? Data("{\"ok\":false}".utf8)
        data.append(0x0A)
        return data
    }

    private static func respond(_ fd: Int32, answer: String?) {
        let data = encode(answer: answer)
        data.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written < 0 {
                    if errno == EINTR { continue }
                    break
                }
                offset += written
            }
        }
        close(fd)
    }
}
