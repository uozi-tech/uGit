// ugit-askpass：随 uGit 打包的 `GIT_ASKPASS` / `SSH_ASKPASS` 蹦床（Contents/MacOS/ugit-askpass）。
//
// git / ssh 需要凭据时以 `ugit-askpass "<提示>"` 调用它。它不做任何决定，只把提示原样转给
// 启动它的 uGit 进程，再把 uGit 给的回答写到标准输出：
//
// 1. 读环境变量 `UGIT_ASKPASS_SOCKET`（uGit 监听的 Unix socket 路径）、`UGIT_ASKPASS_TOKEN`
//    （本次 App 运行的随机口令，防止别的进程冒充）、`UGIT_ASKPASS_SESSION`（哪次 git 操作）；
// 2. 连接 socket，发一行 JSON：`{"version":1,"token":…,"session":…,"prompt":…}`；
// 3. 读到 EOF，得到一行 JSON：`{"ok":true,"answer":"…"}` → 把 answer 打到标准输出、退出 0；
//    `{"ok":false}`、连接失败、格式不对 → 退出 1（git 视为用户取消，认证失败）。
//
// 不设超时：用户可能要花一会儿输入密码，git 本身会一直等。uGit 退出时连接断开，这里随之退出。
// 协议的另一端见 `uGit/Core/Credentials/AskpassServer.swift`。

import Foundation

private func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("ugit-askpass: \(message)\n".utf8))
    exit(1)
}

let environment = ProcessInfo.processInfo.environment
guard let socketPath = environment["UGIT_ASKPASS_SOCKET"], !socketPath.isEmpty,
      let token = environment["UGIT_ASKPASS_TOKEN"], !token.isEmpty
else {
    fail("not launched by uGit (UGIT_ASKPASS_SOCKET / UGIT_ASKPASS_TOKEN missing)")
}

let prompt = CommandLine.arguments.dropFirst().joined(separator: " ")
let request: [String: Any] = [
    "version": 1,
    "token": token,
    "session": environment["UGIT_ASKPASS_SESSION"] ?? "",
    "prompt": prompt,
]
guard var payload = try? JSONSerialization.data(withJSONObject: request) else { fail("cannot encode request") }
payload.append(0x0A)

let fd = socket(AF_UNIX, SOCK_STREAM, 0)
guard fd >= 0 else { fail("socket: \(String(cString: strerror(errno)))") }

var address = sockaddr_un()
address.sun_family = sa_family_t(AF_UNIX)
let pathBytes = Array(socketPath.utf8)
let capacity = MemoryLayout.size(ofValue: address.sun_path)
guard pathBytes.count < capacity else { fail("socket path too long") }
withUnsafeMutableBytes(of: &address.sun_path) { buffer in
    buffer.copyBytes(from: pathBytes)
    buffer[pathBytes.count] = 0
}
address.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
let connected = withUnsafePointer(to: &address) { pointer in
    pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
        connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
    }
}
guard connected == 0 else { fail("connect: \(String(cString: strerror(errno)))") }

var noSigPipe: Int32 = 1
setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

var written = 0
payload.withUnsafeBytes { buffer in
    while written < buffer.count {
        let count = write(fd, buffer.baseAddress! + written, buffer.count - written)
        if count < 0 {
            if errno == EINTR { continue }
            fail("write: \(String(cString: strerror(errno)))")
        }
        written += count
    }
}
shutdown(fd, SHUT_WR)

var response = Data()
var chunk = [UInt8](repeating: 0, count: 4096)
while true {
    let count = read(fd, &chunk, chunk.count)
    if count < 0 {
        if errno == EINTR { continue }
        fail("read: \(String(cString: strerror(errno)))")
    }
    if count == 0 { break }
    response.append(contentsOf: chunk[0..<count])
}
close(fd)

guard let object = try? JSONSerialization.jsonObject(with: response) as? [String: Any],
      object["ok"] as? Bool == true,
      let answer = object["answer"] as? String
else {
    exit(1)
}
FileHandle.standardOutput.write(Data((answer + "\n").utf8))
exit(0)
