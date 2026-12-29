import Foundation
import Synchronization

/// 一个已启动的 git 进程。由 `GitRunner.start` 创建。
///
/// 用 `posix_spawn` 启动，并让 git 成为**新进程组的组长**（`POSIX_SPAWN_SETPGROUP`）：
/// 取消 / 超时时用 `killpg` 给整组发 SIGTERM（3 秒后仍未退出再发 SIGKILL），hook、
/// credential helper、`git-lfs` 这类孙进程会跟 git 一起被终止，不会变成孤儿继续跑。
/// （`Foundation.Process` 不能设进程组，这是 M0 留下的 TODO。）其余描述符一律不继承
/// （`POSIX_SPAWN_CLOEXEC_DEFAULT`），信号处置与屏蔽字恢复默认。
///
/// 标准输出、标准错误两条管道各挂一个 `readabilityHandler` 并发读取，不会因为某条管道
/// 写满 64KB 缓冲而互相卡死。`output()` 在「进程退出 + 两条管道都读到 EOF」后返回。
/// Windows 上换成作业对象，见 `WindowsProcess`；那里没有「先请它收尾」，直接终止。
/// 进程退出后最多再等 `drainGrace` 让管道读完：脱离了进程组的孙进程可能继承了管道、
/// 在 git 退出后仍不关闭，此时不再无限等下去。
///
/// `@unchecked Sendable`：`FileHandle` / `DispatchSourceProcess` 不是 Sendable。所有可变状态
/// 都在 `state` 这把 Mutex 里；其余属性只在 init 里赋值。
public final class GitExecution: @unchecked Sendable {
    static let drainGrace: TimeInterval = 2
    static let killGrace: TimeInterval = 3

    public let arguments: [String]
    /// 子进程 pid，同时也是它所在进程组的 id。
    public let processIdentifier: Int32
    /// 标准错误按行（`\n` 或 `\r` 分隔，后者是 `--progress` 刷新同一行的方式）推送，
    /// 进程结束后流结束。只缓冲最新的 1024 行，不读也不会无限占内存。
    public let stderrLines: AsyncStream<String>

    private let ownProcessGroup: Bool
    private let acceptedExitCodes: Set<Int32>
    private let outputLimit: Int?
    private let linesContinuation: AsyncStream<String>.Continuation
    #if canImport(Darwin)
    private let stdoutHandle: FileHandle
    private let stderrHandle: FileHandle
    private let exitSource: DispatchSourceProcess
    #elseif os(Windows)
    private let child: WindowsProcess
    #endif
    private let state = Mutex(State())

    private enum StopReason {
        case cancelled
        case timedOut(Duration)
        case tooMuchOutput(Int)
    }

    private enum Channel { case stdout, stderr }

    private struct State {
        var stdout = Data()
        var stderr = Data()
        var pendingStderrLine = Data()
        var stdoutClosed = false
        var stderrClosed = false
        var exitCode: Int32?
        var stopReason: StopReason?
        var result: Result<GitOutput, any Error>?
        var waiters: [CheckedContinuation<GitOutput, any Error>] = []
        var timeoutTask: Task<Void, Never>?
    }

    init(
        executableURL: URL,
        arguments: [String],
        directory: URL?,
        environment: [String: String],
        ownProcessGroup: Bool = true,
        options: GitRunOptions
    ) throws {
        self.ownProcessGroup = ownProcessGroup
        self.arguments = arguments
        self.acceptedExitCodes = options.acceptedExitCodes
        self.outputLimit = options.outputLimit
        (stderrLines, linesContinuation) = AsyncStream.makeStream(of: String.self, bufferingPolicy: .bufferingNewest(1024))

        #if os(Windows)
        do {
            child = try WindowsProcess(executable: executableURL.path, arguments: arguments, directory: directory?.path, environment: environment,
                                       hasInput: options.standardInput != nil, mergesErrorOutput: options.mergesErrorOutput)
        } catch {
            linesContinuation.finish()
            throw error
        }
        processIdentifier = child.identifier
        // 三个只等着的线程，不占全局队列。
        Thread.detachNewThread { [self] in processDidExit(status: child.wait()) }
        Thread.detachNewThread { [self] in child.readOutput { consume($0, channel: .stdout) } }
        Thread.detachNewThread { [self] in child.readError { consume($0, channel: .stderr) } }
        if let input = options.standardInput {
            Thread.detachNewThread { [self] in child.write(input) }
        }
        #else
        let stdoutPipe = try Self.makePipe()
        let stderrPipe = try Self.makePipe()
        let stdinPipe = options.standardInput != nil ? try Self.makePipe() : nil

        let pid: pid_t
        do {
            pid = try Self.spawn(
                executable: executableURL.path,
                arguments: arguments,
                directory: directory?.path,
                environment: environment,
                ownProcessGroup: ownProcessGroup,
                stdin: stdinPipe?.read,
                stdout: stdoutPipe.write,
                stderr: options.mergesErrorOutput ? stdoutPipe.write : stderrPipe.write
            )
        } catch {
            for fd in [stdoutPipe.read, stdoutPipe.write, stderrPipe.read, stderrPipe.write, stdinPipe?.read, stdinPipe?.write].compactMap({ $0 }) {
                close(fd)
            }
            linesContinuation.finish()
            throw error
        }
        processIdentifier = pid

        // 父进程这一侧只留读端（stdin 留写端）；子进程的那一端已经 dup 到 0/1/2。
        close(stdoutPipe.write)
        close(stderrPipe.write)
        if let stdinPipe { close(stdinPipe.read) }

        #if canImport(Darwin)
        stdoutHandle = FileHandle(fileDescriptor: stdoutPipe.read, closeOnDealloc: true)
        stderrHandle = FileHandle(fileDescriptor: stderrPipe.read, closeOnDealloc: true)
        exitSource = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .userInitiated))
        #endif

        #if canImport(Darwin)
        stdoutHandle.readabilityHandler = { [self] handle in
            consume(handle, channel: .stdout)
        }
        stderrHandle.readabilityHandler = { [self] handle in
            consume(handle, channel: .stderr)
        }
        exitSource.setEventHandler { [self] in
            reap(blocking: true)
        }
        exitSource.activate()
        // 进程可能在 source 注册之前就已经退出（kqueue 对已退出的进程不一定再报事件），补查一次。
        reap(blocking: false)
        #else
        // libdispatch 在 Linux 上没有进程退出事件：每个 git 用一个只等它的线程。不占全局队列的线程，
        // 并行多了也不会把读管道的回调饿死。
        Thread.detachNewThread { [self] in
            reap(blocking: true)
        }
        // `FileHandle.readabilityHandler` 在 Linux 上会漏掉后续数据和 EOF（实测 512 KB 的 stderr 只读到 32 KB），
        // 所以两个管道由一个线程用 poll 读完并关闭。
        Thread.detachNewThread { [self] in
            drain(stdout: stdoutPipe.read, stderr: stderrPipe.read)
        }
        #endif

        if let stdinPipe, let input = options.standardInput {
            let writer = FileHandle(fileDescriptor: stdinPipe.write, closeOnDealloc: true)
            // git 提前退出时写端会收到 EPIPE；不设这个标志的话 SIGPIPE 会直接杀掉整个 App。
            // Linux 没有这个标志，改为整个进程忽略 SIGPIPE（写入照常返回 EPIPE）。
            #if canImport(Darwin)
            _ = fcntl(stdinPipe.write, F_SETNOSIGPIPE, 1)
            #else
            _ = Self.ignoreBrokenPipes
            #endif
            DispatchQueue.global(qos: .userInitiated).async {
                try? writer.write(contentsOf: input)
                try? writer.close()
            }
        }
        #endif

        if let timeout = options.timeout {
            let task = Task.detached { [weak self] in
                try? await Task.sleep(for: timeout)
                guard !Task.isCancelled else { return }
                self?.stop(.timedOut(timeout))
            }
            state.withLock { $0.timeoutTask = task }
        }
    }

    deinit {
        #if canImport(Darwin)
        exitSource.cancel()
        #endif
    }

    #if !canImport(Darwin) && !os(Windows)
    private static let launchLock = Mutex(())
    private static let ignoreBrokenPipes: Void = { signal(SIGPIPE, SIG_IGN) }()
    #endif

    // MARK: - 启动

    #if !os(Windows)
    private static func makePipe() throws -> (read: Int32, write: Int32) {
        var fds: [Int32] = [-1, -1]
        #if canImport(Darwin)
        let created = pipe(&fds)
        #else
        // 没有 `POSIX_SPAWN_CLOEXEC_DEFAULT`：自己标成不继承。建管道和标记之间不能有别的 git 正在启动，否则它会
        // 拿着写端、这边读不到 EOF，所以与 `posix_spawn` 用同一把锁。
        let created = Self.launchLock.withLock { _ -> Int32 in
            let result = pipe(&fds)
            if result == 0 { for fd in fds { _ = fcntl(fd, F_SETFD, FD_CLOEXEC) } }
            return result
        }
        #endif
        guard created == 0 else {
            throw GitError.launchFailed("pipe: \(String(cString: strerror(errno)))")
        }
        return (fds[0], fds[1])
    }

    /// `posix_spawn` 启动，缺省是新进程组的组长。返回 pid。
    private static func spawn(
        executable: String,
        arguments: [String],
        directory: String?,
        environment: [String: String],
        ownProcessGroup: Bool,
        stdin: Int32?,
        stdout: Int32,
        stderr: Int32
    ) throws -> pid_t {
        #if canImport(Darwin)
        var fileActions = posix_spawn_file_actions_t(nil as OpaquePointer?)
        #else
        var fileActions = posix_spawn_file_actions_t()
        #endif
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }
        if let stdin {
            posix_spawn_file_actions_adddup2(&fileActions, stdin, STDIN_FILENO)
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&fileActions, stdout, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, stderr, STDERR_FILENO)
        if let directory {
            #if canImport(Darwin)
            if #available(macOS 26.0, *) {
                posix_spawn_file_actions_addchdir(&fileActions, directory)
            } else {
                posix_spawn_file_actions_addchdir_np(&fileActions, directory)
            }
            #else
            posix_spawn_file_actions_addchdir_np(&fileActions, directory)
            #endif
        }

        #if canImport(Darwin)
        var attributes = posix_spawnattr_t(nil as OpaquePointer?)
        #else
        var attributes = posix_spawnattr_t()
        #endif
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        #if canImport(Darwin)
        let flags = (ownProcessGroup ? POSIX_SPAWN_SETPGROUP : 0) | POSIX_SPAWN_CLOEXEC_DEFAULT | POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK
        #else
        let flags = (ownProcessGroup ? Int32(POSIX_SPAWN_SETPGROUP) : 0) | Int32(POSIX_SPAWN_SETSIGDEF) | Int32(POSIX_SPAWN_SETSIGMASK)
        #endif
        posix_spawnattr_setflags(&attributes, Int16(flags))
        posix_spawnattr_setpgroup(&attributes, 0)
        var allSignals = sigset_t()
        sigfillset(&allSignals)
        posix_spawnattr_setsigdefault(&attributes, &allSignals)
        var noSignals = sigset_t()
        sigemptyset(&noSignals)
        posix_spawnattr_setsigmask(&attributes, &noSignals)

        let argv = ([executable] + arguments).map { strdup($0) } + [nil]
        let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            argv.forEach { free($0) }
            envp.forEach { free($0) }
        }

        var pid: pid_t = 0
        #if canImport(Darwin)
        let code = posix_spawn(&pid, executable, &fileActions, &attributes, argv, envp)
        #else
        let code = Self.launchLock.withLock { _ in posix_spawn(&pid, executable, &fileActions, &attributes, argv, envp) }
        #endif
        guard code == 0 else {
            throw GitError.launchFailed(String(cString: strerror(code)))
        }
        return pid
    }

    #endif

    /// 等进程结束并取得输出。可以多次调用，结果相同。
    ///
    /// 调用方 Task 被取消时终止进程并抛出 `CancellationError`。
    public func output() async throws -> GitOutput {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<GitOutput, any Error>) in
                let ready = state.withLock { state -> Result<GitOutput, any Error>? in
                    if let result = state.result { return result }
                    state.waiters.append(continuation)
                    return nil
                }
                if let ready {
                    continuation.resume(with: ready)
                }
            }
        } onCancel: {
            stop(.cancelled)
        }
    }

    /// 主动终止（取消）。进程已经退出时无效果。
    public func cancel() {
        stop(.cancelled)
    }

    // MARK: - 内部

    private func stop(_ reason: StopReason) {
        let shouldSignal = state.withLock { state -> Bool in
            guard state.result == nil, state.exitCode == nil else { return false }
            if state.stopReason == nil {
                state.stopReason = reason
            }
            return true
        }
        guard shouldSignal else { return }
        #if os(Windows)
        child.terminate()
        #else
        let target = ownProcessGroup ? -processIdentifier : processIdentifier
        kill(target, SIGTERM)
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.killGrace) { [self] in
            let stillRunning = state.withLock { $0.exitCode == nil }
            if stillRunning {
                kill(target, SIGKILL)
            }
        }
        #endif
    }

    #if !os(Windows)
    /// 回收子进程并记录退出码。`blocking == false` 时只在它已经退出时回收。
    private func reap(blocking: Bool) {
        var status: Int32 = 0
        var result: pid_t
        repeat {
            result = waitpid(processIdentifier, &status, blocking ? 0 : WNOHANG)
        } while result == -1 && errno == EINTR
        // 0：还在运行；-1（ECHILD）：另一条路径已经回收过。
        guard result == processIdentifier else { return }
        processDidExit(status: Self.exitCode(fromWaitStatus: status))
    }

    /// `waitpid` 的状态 → 退出码；被信号杀死时按 shell 惯例记为 128 + 信号。
    static func exitCode(fromWaitStatus status: Int32) -> Int32 {
        let signal = status & 0x7F
        if signal == 0 {
            return (status >> 8) & 0xFF
        }
        return 128 + signal
    }

    #if canImport(Darwin)
    private func consume(_ handle: FileHandle, channel: Channel) {
        let chunk = handle.availableData
        if chunk.isEmpty {
            handle.readabilityHandler = nil
        }
        consume(chunk, channel: channel)
    }
    #else
    private func drain(stdout: Int32, stderr: Int32) {
        var pipes = [(fd: stdout, channel: Channel.stdout), (fd: stderr, channel: Channel.stderr)]
        var buffer = [UInt8](repeating: 0, count: 65536)
        while !pipes.isEmpty {
            var watched = pipes.map { pollfd(fd: $0.fd, events: Int16(POLLIN), revents: 0) }
            // 定时醒一次：孙进程一直拿着写端时，宽限期后已经强制收尾，不必再读。
            let ready = poll(&watched, nfds_t(watched.count), 500)
            if ready == 0, state.withLock({ $0.result != nil }) { break }
            guard ready > 0 else { continue }
            for index in watched.indices.reversed() where watched[index].revents != 0 {
                let count = read(watched[index].fd, &buffer, buffer.count)
                if count < 0, errno == EINTR { continue }
                consume(count > 0 ? Data(buffer[0..<count]) : Data(), channel: pipes[index].channel)
                if count <= 0 {
                    close(pipes[index].fd)
                    pipes.remove(at: index)
                }
            }
        }
        for pipe in pipes { close(pipe.fd) }
    }
    #endif

    #endif

    private func consume(_ chunk: Data, channel: Channel) {
        var lines: [String] = []
        var exceeded = false
        let completion = state.withLock { state -> Completion? in
            switch channel {
            case .stdout:
                guard !state.stdoutClosed else { return nil }
                if chunk.isEmpty {
                    state.stdoutClosed = true
                } else if let outputLimit, state.stdout.count + chunk.count > outputLimit {
                    // 超出的不再留着；进程随后被终止。
                    exceeded = true
                    if state.stopReason == nil { state.stopReason = .tooMuchOutput(outputLimit) }
                } else {
                    state.stdout.append(chunk)
                }
            case .stderr:
                guard !state.stderrClosed else { return nil }
                if chunk.isEmpty {
                    state.stderrClosed = true
                    lines = Self.flushLine(&state.pendingStderrLine)
                } else {
                    state.stderr.append(chunk)
                    lines = Self.splitLines(appending: chunk, to: &state.pendingStderrLine)
                }
            }
            return completeIfReady(&state)
        }
        for line in lines {
            linesContinuation.yield(line)
        }
        completion?.deliver(finishing: linesContinuation)
        if let outputLimit, exceeded { stop(.tooMuchOutput(outputLimit)) }
    }

    private func processDidExit(status: Int32) {
        #if canImport(Darwin)
        exitSource.cancel()
        #endif
        let completion = state.withLock { state -> Completion? in
            guard state.exitCode == nil else { return nil }
            state.exitCode = status
            return completeIfReady(&state)
        }
        if let completion {
            completion.deliver(finishing: linesContinuation)
            return
        }
        // 管道可能被孙进程继续持有：给一个宽限期后强制收尾。弱引用：通常紧接着就读到 EOF、收尾完、对象释放
        // （连同两个管道的读端）；强引用的话每个跑完的 git 都要多占着读端 2 秒，一秒起上千个 git 的清理扫描会把
        // App 的文件描述符（软上限 256）用完。
        DispatchQueue.global().asyncAfter(deadline: .now() + Self.drainGrace) { [weak self] in
            self?.forceDrain()
        }
    }

    private func forceDrain() {
        var lines: [String] = []
        let completion = state.withLock { state -> Completion? in
            guard state.result == nil else { return nil }
            if !state.stderrClosed {
                lines = Self.flushLine(&state.pendingStderrLine)
            }
            state.stdoutClosed = true
            state.stderrClosed = true
            return completeIfReady(&state)
        }
        for line in lines {
            linesContinuation.yield(line)
        }
        completion?.deliver(finishing: linesContinuation)
    }

    /// 结果就绪时取出等待者；真正 resume 在锁外进行。
    private struct Completion {
        let result: Result<GitOutput, any Error>
        let waiters: [CheckedContinuation<GitOutput, any Error>]
        let timeoutTask: Task<Void, Never>?

        func deliver(finishing lines: AsyncStream<String>.Continuation) {
            timeoutTask?.cancel()
            lines.finish()
            for waiter in waiters {
                waiter.resume(with: result)
            }
        }
    }

    private func completeIfReady(_ state: inout State) -> Completion? {
        guard state.result == nil,
              state.stdoutClosed, state.stderrClosed,
              let exitCode = state.exitCode
        else { return nil }

        let result: Result<GitOutput, any Error>
        switch state.stopReason {
        case .cancelled:
            result = .failure(CancellationError())
        case .timedOut(let duration):
            result = .failure(GitError.timedOut(arguments: arguments, after: duration))
        case .tooMuchOutput(let limit):
            result = .failure(GitError.outputTooLarge(arguments: arguments, limit: limit))
        case nil:
            let output = GitOutput(arguments: arguments, exitCode: exitCode, stdout: state.stdout, stderr: state.stderr)
            if acceptedExitCodes.contains(exitCode) {
                result = .success(output)
            } else {
                result = .failure(GitError.commandFailed(GitCommandFailure(
                    arguments: arguments,
                    exitCode: exitCode,
                    stderr: output.stderrString
                )))
            }
        }
        state.result = result
        let completion = Completion(result: result, waiters: state.waiters, timeoutTask: state.timeoutTask)
        state.waiters = []
        state.timeoutTask = nil
        return completion
    }

    // MARK: - 行切分

    /// 把新数据接到未完成的行后面，切出所有完整的行（`\n` 或 `\r` 结尾）。
    static func splitLines(appending chunk: Data, to pending: inout Data) -> [String] {
        pending.append(chunk)
        var lines: [String] = []
        var lineStart = pending.startIndex
        for index in pending.indices where pending[index] == 0x0A || pending[index] == 0x0D {
            if index > lineStart {
                lines.append(String(decoding: pending[lineStart..<index], as: UTF8.self))
            }
            lineStart = pending.index(after: index)
        }
        pending = Data(pending[lineStart...])
        return lines
    }

    static func flushLine(_ pending: inout Data) -> [String] {
        defer { pending = Data() }
        return pending.isEmpty ? [] : [String(decoding: pending, as: UTF8.self)]
    }
}
