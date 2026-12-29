import Foundation

/// 读取用户登录 shell 的 `PATH`。
///
/// 从 Finder / Dock 启动的 App 只拿到 launchd 的精简 `PATH`（`/usr/bin:/bin:/usr/sbin:/sbin`），
/// 找不到 Homebrew 的 `git-lfs`、husky 依赖的 `node` 等，hooks / LFS 因此失败。这里用
/// `$SHELL -l -c` 跑一次 `printf`，取出登录 shell 配好的 `PATH`，交给 `GitRunner`。
///
/// shell 的启动文件可能往 stdout 打印东西（motd、`echo`），所以输出用前后标记包住再截取。
nonisolated enum LoginShellPath {
    static let startMarker = "__UGIT_PATH_BEGIN__"
    static let endMarker = "__UGIT_PATH_END__"

    /// 默认超时：shell 启动文件里有慢命令（nvm、conda）时不让 App 一直等。
    static let defaultTimeout: TimeInterval = 4

    /// 从 shell 输出里截出标记之间的 PATH；没有标记或为空时返回 nil。
    static func extract(from output: String) -> String? {
        guard let start = output.range(of: startMarker),
              let end = output.range(of: endMarker, range: start.upperBound..<output.endIndex)
        else { return nil }
        let value = output[start.upperBound..<end.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        return value.isEmpty ? nil : value
    }

    /// 合并两份 PATH：先登录 shell 的，再补上当前进程里有而它没有的目录（去重保序）。
    static func merge(_ primary: String, _ fallback: String?) -> String {
        var seen: Set<String> = []
        var result: [String] = []
        for entry in primary.split(separator: ":") + (fallback?.split(separator: ":") ?? []) {
            let value = String(entry)
            guard !value.isEmpty, seen.insert(value).inserted else { continue }
            result.append(value)
        }
        return result.joined(separator: ":")
    }

    /// 同步执行（调用方负责放到后台）。shell 不存在、超时、没输出都返回 nil。
    static func resolve(shell: String? = ProcessInfo.processInfo.environment["SHELL"],
                        timeout: TimeInterval = defaultTimeout) -> String? {
        let shellPath = (shell?.isEmpty == false ? shell! : "/bin/zsh")
        guard FileManager.default.isExecutableFile(atPath: shellPath) else { return nil }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: shellPath)
        process.arguments = ["-l", "-c", "printf '%s%s%s' '\(startMarker)' \"$PATH\" '\(endMarker)'"]
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        // 边跑边读（不等退出再读），避免启动文件输出过多时把管道写满卡住 shell。用 readabilityHandler 而不是
        // 一个阻塞在 `readDataToEndOfFile` 的线程：rc 文件拉起的孙进程可能一直拿着管道写端，那样读线程永远等不到 EOF。
        let reading = stdout.fileHandleForReading
        let box = OutputBox()
        let readDone = DispatchSemaphore(value: 0)
        reading.readabilityHandler = { handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                readDone.signal()
            } else {
                box.append(chunk)
            }
        }
        func stopReading() {
            reading.readabilityHandler = nil
            try? reading.close()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            stopReading()
            return nil
        }
        // shell 退出了但输出没读完（写端还被别的进程拿着）：不拿半截结果。
        guard readDone.wait(timeout: .now() + 1) == .success else {
            stopReading()
            return nil
        }
        try? reading.close()
        return extract(from: String(decoding: box.data, as: UTF8.self))
    }

    /// 读回调（后台队列）追加、调用线程读完后取，加锁。
    private final class OutputBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()

        func append(_ chunk: Data) { lock.withLock { storage.append(chunk) } }
        var data: Data { lock.withLock { storage } }
    }
}

/// 找 git 可执行文件的候选顺序。
///
/// 优先用户登录 PATH 里排第一的 git（终端里敲 `git` 用的就是它，通常是 Homebrew 版），
/// 其次 Homebrew 的两个固定位置，最后 `/usr/bin/git`（Xcode Command Line Tools 的垫片）。
nonisolated enum GitExecutableLocator {
    static let systemGit = "/usr/bin/git"
    static let homebrewLocations = ["/opt/homebrew/bin/git", "/usr/local/bin/git"]

    static func candidates(shellPath: String?) -> [String] {
        var result: [String] = []
        for directory in shellPath?.split(separator: ":") ?? [] {
            result.append(String(directory) + "/git")
        }
        result += homebrewLocations
        result.append(systemGit)
        var seen: Set<String> = []
        return result.filter { seen.insert(($0 as NSString).standardizingPath).inserted }
    }

    /// 第一个存在且可执行的候选。
    static func firstExecutable(in candidates: [String], isExecutable: (String) -> Bool = FileManager.default.isExecutableFile(atPath:)) -> String? {
        candidates.first(where: isExecutable)
    }

    /// 垫片 `/usr/bin/git` 会转交给哪个 git。只在开发者工具已就绪时调用（否则 `xcrun` 同样会弹安装框）；找不到返回 nil。
    static func developerToolsGit() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
        process.arguments = ["--find", "git"]
        process.standardInput = FileHandle.nullDevice
        let stdout = Pipe()
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let output = stdout.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        let path = String(decoding: output, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        guard process.terminationStatus == 0, path != systemGit, FileManager.default.isExecutableFile(atPath: path) else { return nil }
        return path
    }

    /// `/usr/bin/git` 只是垫片：没装 Command Line Tools 时运行它会弹系统安装框。
    /// 先用 `xcode-select -p` 判断开发者目录是否就绪，不就绪就不去碰 `/usr/bin/git`。
    static func developerToolsInstalled() -> Bool {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        process.arguments = ["-p"]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = Pipe()
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return false
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return false }
        // 目录存在但被删了一半（升级系统后常见）时，git 也跑不起来。
        let developerDir = String(decoding: (process.standardOutput as? Pipe)?.fileHandleForReading.readDataToEndOfFile() ?? Data(), as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return developerDir.isEmpty || FileManager.default.fileExists(atPath: developerDir)
    }
}
