import Foundation

/// 写一个可执行脚本（假 git、钩子、credential helper）。
///
/// Linux 上由子进程写：在本进程里打开着写的时候，别的测试正好启动一个 git，那个 git 会继承这个写句柄，
/// 随后执行脚本就报「Text file busy」。macOS 起子进程时不继承，直接写。
public enum TestScript {
    public static func write(_ text: String, to url: URL) throws {
        #if os(Windows)
        // 钩子由 git 自带的 sh 执行，不看权限。当成程序直接启动的不行，那些测试跳过。
        try Data(text.utf8).write(to: url)
        #elseif canImport(Darwin)
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
        #else
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", "printf '%s' \"$1\" > \"$2\" && chmod 755 \"$2\"", "sh", text, url.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { throw CocoaError(.fileWriteUnknown) }
        #endif
    }
}

/// Windows 上做不到的事，对应的测试跳过。
public enum TestPlatform {
    #if os(Windows)
    public static let isWindows = true
    #else
    public static let isWindows = false
    #endif

    /// Windows 的文件名不能有 `*`、`"`、制表符和换行；换成能用的，方括号之类 git 会当通配符的仍留着。
    public static func fileName(_ name: String) -> String {
        guard isWindows else { return name }
        return name.replacingOccurrences(of: "*", with: "").replacingOccurrences(of: "\"", with: "'").replacingOccurrences(of: "\t", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
    }
}
