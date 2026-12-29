#if os(Windows)
import Foundation
import WinSDK

/// Windows 上的一个子进程。由 `GitExecution` 使用。
///
/// 放进一个作业对象：Windows 没有进程组和信号，终止整个作业才能把 hook、credential helper 这类孙进程一起停下。
/// 作业不设「句柄关闭就杀掉」：git 会留下后台维护、fsmonitor 之类本来就该活得更久的进程。
/// 只让子进程继承它自己的三个句柄，别的 git 的管道不会被它占着。
///
/// `@unchecked Sendable`：句柄在 init 之后不变；进程和线程句柄由等待退出的那个线程最后关闭。
final class WindowsProcess: @unchecked Sendable {
    let identifier: Int32
    private let process: HANDLE
    private let job: HANDLE
    private let standardOutput: HANDLE
    private let standardError: HANDLE
    private let standardInput: HANDLE?

    init(executable: String, arguments: [String], directory: String?, environment: [String: String],
         hasInput: Bool, mergesErrorOutput: Bool) throws {
        var opened: [HANDLE] = []
        var succeeded = false
        defer { if !succeeded { for handle in opened { CloseHandle(handle) } } }
        func track(_ handle: HANDLE?, _ what: String) throws -> HANDLE {
            guard let handle, handle != INVALID_HANDLE_VALUE else { throw Self.failure(what) }
            opened.append(handle)
            return handle
        }
        func pipe() throws -> (read: HANDLE, write: HANDLE) {
            var read: HANDLE?, write: HANDLE?
            guard CreatePipe(&read, &write, nil, 65536) else { throw Self.failure("CreatePipe") }
            return (try track(read, "CreatePipe"), try track(write, "CreatePipe"))
        }
        let output = try pipe(), error = try pipe()
        let input: (read: HANDLE, write: HANDLE)? = hasInput ? try pipe() : nil
        let childInput = try input?.read ?? track("NUL".withCString(encodedAs: UTF16.self) {
            CreateFileW($0, DWORD(GENERIC_READ), DWORD(FILE_SHARE_READ | FILE_SHARE_WRITE), nil, DWORD(OPEN_EXISTING), 0, nil)
        }, "NUL")
        let childError = mergesErrorOutput ? output.write : error.write
        for handle in [childInput, output.write, error.write] {
            guard SetHandleInformation(handle, DWORD(HANDLE_FLAG_INHERIT), DWORD(HANDLE_FLAG_INHERIT)) else { throw Self.failure("SetHandleInformation") }
        }

        // 继承名单：同一时间在启动的别的 git 不会顺带拿到这些句柄。名单里不能重复。
        var inherited: [HANDLE?] = mergesErrorOutput ? [childInput, output.write] : [childInput, output.write, error.write]
        var size: SIZE_T = 0
        InitializeProcThreadAttributeList(nil, 1, 0, &size)
        let storage = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: 16)
        defer { storage.deallocate() }
        let attributes: LPPROC_THREAD_ATTRIBUTE_LIST = OpaquePointer(storage)
        guard InitializeProcThreadAttributeList(attributes, 1, 0, &size) else { throw Self.failure("InitializeProcThreadAttributeList") }
        defer { DeleteProcThreadAttributeList(attributes) }

        let job = try track(CreateJobObjectW(nil, nil), "CreateJobObject")
        var startup = STARTUPINFOEXW()
        startup.StartupInfo.cb = DWORD(MemoryLayout<STARTUPINFOEXW>.size)
        startup.StartupInfo.dwFlags = DWORD(STARTF_USESTDHANDLES)
        startup.StartupInfo.hStdInput = childInput
        startup.StartupInfo.hStdOutput = output.write
        startup.StartupInfo.hStdError = childError
        startup.lpAttributeList = attributes
        var information = PROCESS_INFORMATION()

        // PROC_THREAD_ATTRIBUTE_HANDLE_LIST，头文件里是宏，Swift 看不到。
        let handleList: DWORD_PTR = 0x0002_0002
        let flags = DWORD(CREATE_SUSPENDED | CREATE_NO_WINDOW | CREATE_UNICODE_ENVIRONMENT | EXTENDED_STARTUPINFO_PRESENT)
        var commandLine = Array(Self.commandLine([executable] + arguments).utf16) + [0]
        var block = Self.environmentBlock(environment)
        let created = try inherited.withUnsafeMutableBytes { handles in
            guard UpdateProcThreadAttribute(attributes, 0, handleList, handles.baseAddress, SIZE_T(handles.count), nil, nil) else {
                throw Self.failure("UpdateProcThreadAttribute")
            }
            return executable.withCString(encodedAs: UTF16.self) { program in
                Self.withOptionalWide(directory) { folder in
                    withUnsafeMutablePointer(to: &startup) { startup in
                        startup.withMemoryRebound(to: STARTUPINFOW.self, capacity: 1) {
                            CreateProcessW(program, &commandLine, nil, nil, true, flags, &block, folder, $0, &information)
                        }
                    }
                }
            }
        }
        guard created, let process = information.hProcess, let thread = information.hThread else { throw Self.failure("CreateProcess") }
        // 先进作业再开始跑，它起的进程才一个不漏。
        guard AssignProcessToJobObject(job, process) else {
            let error = Self.failure("AssignProcessToJobObject")
            TerminateProcess(process, 1)
            CloseHandle(thread)
            CloseHandle(process)
            throw error
        }
        ResumeThread(thread)
        CloseHandle(thread)
        for handle in [childInput, output.write, error.write] { CloseHandle(handle) }
        succeeded = true
        identifier = Int32(bitPattern: information.dwProcessId)
        self.process = process
        self.job = job
        standardOutput = output.read
        standardError = error.read
        standardInput = input?.write
    }

    // MARK: 运行

    /// 等它结束，返回退出码。只能调用一次。
    func wait() -> Int32 {
        WaitForSingleObject(process, INFINITE)
        var code: DWORD = 0
        GetExitCodeProcess(process, &code)
        return Int32(bitPattern: code)
    }

    /// 连同它起的进程一起终止。Windows 上不能请它自己收尾，git 的锁文件可能留下。
    func terminate() { TerminateJobObject(job, 1) }

    /// 读到结束为止，最后给一段空数据。
    func readOutput(_ consume: (Data) -> Void) { Self.read(standardOutput, consume) }
    func readError(_ consume: (Data) -> Void) { Self.read(standardError, consume) }

    private static func read(_ handle: HANDLE, _ consume: (Data) -> Void) {
        var buffer = [UInt8](repeating: 0, count: 65536)
        while true {
            var count: DWORD = 0
            guard ReadFile(handle, &buffer, DWORD(buffer.count), &count, nil), count > 0 else { break }
            consume(Data(buffer[0..<Int(count)]))
        }
        CloseHandle(handle)
        consume(Data())
    }

    /// 写完就关；git 提前退出时写不进去，不算错。
    func write(_ input: Data) {
        guard let standardInput else { return }
        input.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                var count: DWORD = 0
                guard WriteFile(standardInput, bytes.baseAddress! + offset, DWORD(min(bytes.count - offset, 65536)), &count, nil), count > 0 else { return }
                offset += Int(count)
            }
        }
        CloseHandle(standardInput)
    }

    deinit {
        CloseHandle(process)
        CloseHandle(job)
    }

    // MARK: 参数与环境

    private static func failure(_ what: String) -> GitError { .launchFailed("\(what): Windows error \(GetLastError())") }

    private static func withOptionalWide<Result>(_ text: String?, _ body: (UnsafePointer<WCHAR>?) -> Result) -> Result {
        guard let text else { return body(nil) }
        return text.withCString(encodedAs: UTF16.self) { body($0) }
    }

    /// 按 C 运行库拆参数的规则拼回去：引号前的反斜杠要加倍。
    static func commandLine(_ arguments: [String]) -> String {
        arguments.map { argument in
            if !argument.isEmpty, !argument.contains(where: { " \t\n\u{0B}\"".contains($0) }) { return argument }
            var quoted = "\"", backslashes = 0
            // 按标量走：`\r\n` 是一个 Character。
            for scalar in argument.unicodeScalars {
                if scalar == "\\" {
                    backslashes += 1
                    continue
                }
                quoted += String(repeating: "\\", count: scalar == "\"" ? backslashes * 2 + 1 : backslashes)
                quoted.unicodeScalars.append(scalar)
                backslashes = 0
            }
            return quoted + String(repeating: "\\", count: backslashes * 2) + "\""
        }.joined(separator: " ")
    }

    /// `名=值` 一段接一段，以空段结束，按名字排序。
    static func environmentBlock(_ environment: [String: String]) -> [WCHAR] {
        var block: [WCHAR] = []
        for (name, value) in environment.sorted(by: { $0.key.uppercased() < $1.key.uppercased() }) {
            block.append(contentsOf: "\(name)=\(value)".utf16)
            block.append(0)
        }
        return block.isEmpty ? [0, 0] : block + [0]
    }
}
#endif
