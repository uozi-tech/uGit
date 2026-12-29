#if !os(Windows) // 用 BSD socket 起了一个小服务器；这一组测的是 App 的凭据代理。
import Foundation
#if canImport(Glibc)
import Glibc
#endif
import Synchronization
import Testing
import GitKit
import GitKitTestSupport

/// `GitNetworkOptions.skipsCredentialHelpers`：网络命令的统一入口在需要时清空用户的 credential helper，
/// 让凭据只走 `GIT_ASKPASS`。用本机一个永远回 401 的 HTTP 服务当 remote，假 helper / askpass 脚本记下谁被问过。
@Suite("网络命令跳过 credential helper（真实 git + 本机 401 服务）", .serialized)
struct GitNetworkCredentialHelperTests {
    /// 仓库配好 `credential.helper`（假脚本）、origin 指向本机 401 服务，返回 `(仓库, 调用日志, askpass 脚本)`。
    private func makeRepository(server: UnauthorizedHTTPServer) async throws -> (TemporaryRepository, URL, URL) {
        let repo = try await TemporaryRepository.make()
        let log = repo.root.appendingPathComponent("calls.log")
        let helper = repo.root.appendingPathComponent("fake-helper.sh")
        let askpass = repo.root.appendingPathComponent("fake-askpass.sh")
        try Self.writeScript(helper, """
            #!/bin/sh
            echo "helper $1" >> '\(log.path)'
            cat > /dev/null
            """)
        try Self.writeScript(askpass, """
            #!/bin/sh
            echo "askpass $1" >> '\(log.path)'
            echo nobody
            """)
        try await repo.git("config", "credential.helper", "!'\(helper.path)'")
        try await repo.git("remote", "add", "origin", "http://127.0.0.1:\(server.port)/team/app.git")
        return (repo, log, askpass)
    }

    private static func writeScript(_ url: URL, _ text: String) throws {
        try TestScript.write(text, to: url)
    }

    private static func calls(_ log: URL) -> [String] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    }

    @Test("默认：先问用户配置的 helper，再走 askpass")
    func helperConsultedByDefault() async throws {
        let server = try UnauthorizedHTTPServer()
        defer { server.stop() }
        let (repo, log, askpass) = try await makeRepository(server: server)
        let options = GitNetworkOptions(environment: ["GIT_ASKPASS": askpass.path])
        await #expect(throws: GitError.self) {
            try await repo.client.fetch(remote: "origin", options: options, in: repo.url)
        }
        let calls = Self.calls(log)
        #expect(calls.first == "helper get")
        #expect(calls.contains { $0.hasPrefix("askpass Username for") })
        #expect(server.requestCount > 0)
    }

    @Test("skipsCredentialHelpers：helper 一次都不被问，凭据只走 askpass")
    func helperSkipped() async throws {
        let server = try UnauthorizedHTTPServer()
        defer { server.stop() }
        let (repo, log, askpass) = try await makeRepository(server: server)
        let options = GitNetworkOptions(environment: ["GIT_ASKPASS": askpass.path], skipsCredentialHelpers: true)
        #expect(options.globalArguments == ["-c", "credential.helper="])
        do {
            try await repo.client.fetch(remote: "origin", refspecs: ["refs/pull/1/head"], options: options, in: repo.url)
            Issue.record("fetch should fail with 401")
        } catch let error as GitError {
            #expect(error.reason == .authenticationFailed)
        }
        let calls = Self.calls(log)
        #expect(!calls.contains { $0.hasPrefix("helper") })
        #expect(calls.contains { $0.hasPrefix("askpass Username for 'http://127.0.0.1:\(server.port)'") })
        #expect(calls.contains { $0.hasPrefix("askpass Password for") })
        // 只影响这一次进程：仓库配置里的 helper 还在。
        #expect(try await repo.git("config", "--get", "credential.helper").contains("fake-helper.sh"))
    }
}

/// 本机回环上的极简 HTTP 服务：每个请求都回 `401` + `WWW-Authenticate: Basic`，逼 git 去要凭据。
final class UnauthorizedHTTPServer: Sendable {
    let port: UInt16
    private let socket: Int32
    private let count = Mutex(0)
    private let stopped = Mutex(false)

    var requestCount: Int { count.withLock { $0 } }

    init() throws {
        #if canImport(Darwin)
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        #else
        let fd = Glibc.socket(AF_INET, Int32(SOCK_STREAM.rawValue), 0)
        #endif
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = 0
        address.sin_addr.s_addr = inet_addr("127.0.0.1")
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { pointer in
                bind(fd, pointer, length) == 0 && listen(fd, 16) == 0 && getsockname(fd, pointer, &length) == 0
            }
        }
        guard bound else {
            close(fd)
            throw POSIXError(.EADDRNOTAVAIL)
        }
        socket = fd
        port = UInt16(bigEndian: address.sin_port)
        let thread = Thread { [self] in serve() }
        thread.start()
    }

    func stop() {
        guard !stopped.withLock({ let was = $0; $0 = true; return was }) else { return }
        shutdown(socket, Int32(SHUT_RDWR))
        close(socket)
    }

    private func serve() {
        while !stopped.withLock({ $0 }) {
            let client = accept(socket, nil, nil)
            guard client >= 0 else { return }
            count.withLock { $0 += 1 }
            var received = [UInt8]()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while !received.containsHeaderEnd {
                let n = read(client, &buffer, buffer.count)
                if n <= 0 { break }
                received += buffer[0..<n]
            }
            let response = "HTTP/1.1 401 Unauthorized\r\nWWW-Authenticate: Basic realm=\"uGit tests\"\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
            _ = response.utf8CString.withUnsafeBufferPointer { write(client, $0.baseAddress, $0.count - 1) }
            close(client)
        }
    }
}

private extension Array where Element == UInt8 {
    var containsHeaderEnd: Bool {
        guard count >= 4 else { return false }
        for index in 0...(count - 4) where self[index] == 13 && self[index + 1] == 10 && self[index + 2] == 13 && self[index + 3] == 10 {
            return true
        }
        return false
    }
}
#endif
