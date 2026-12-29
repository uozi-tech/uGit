import CoreServices
import Foundation

/// 把文件系统事件的路径归类成刷新范围（纯逻辑，可单测）。
///
/// - 工作区里任何文件变化 → `.status`；
/// - git 目录里：`index` → `.status`；`HEAD`、`packed-refs`、`refs/…` → `.all`；
///   `MERGE_HEAD` / `CHERRY_PICK_HEAD` / `REVERT_HEAD` / `REBASE_HEAD` / `rebase-merge` /
///   `rebase-apply` / `sequencer` → `.status`（进行中的操作状态）；
/// - 忽略 `objects/`、`logs/`（提交 / fetch 时大量写入，信息都会体现在 refs 上）、`*.lock`
///   （git 写文件先写 lock 再改名，改名那一下才算数）以及其他内部文件（config、hooks、FETCH_HEAD）。
nonisolated struct RepositoryWatchFilter: Sendable {
    let root: String
    /// 本工作区的 git 目录与公共 git 目录（普通仓库两者相同）。
    let gitDirectories: [String]
    /// 上面两项各加一个 `/`：构建期间一秒能来上万个路径，不为每个路径现拼前缀。
    private let rootPrefix: String
    private let gitDirectoryPrefixes: [String]

    init(root: URL, gitDirectory: URL?, commonDirectory: URL?) {
        self.root = Self.normalize(root.path)
        var dirs: [String] = []
        for url in [gitDirectory, commonDirectory].compactMap({ $0 }) {
            let path = Self.normalize(url.path)
            if !dirs.contains(path) { dirs.append(path) }
        }
        if dirs.isEmpty { dirs = [self.root + "/.git"] }
        // 长的在前：linked worktree 的 `.git/worktrees/x` 要先于 `.git` 匹配。
        gitDirectories = dirs.sorted { $0.count > $1.count }
        rootPrefix = self.root + "/"
        gitDirectoryPrefixes = gitDirectories.map { $0 + "/" }
    }

    /// 要监听的目录（工作区根 + 不在工作区里的 git 目录）。
    var watchedPaths: [String] {
        var paths = [root]
        for dir in gitDirectories where !dir.hasPrefix(root + "/") && dir != root {
            paths.append(dir)
        }
        return paths
    }

    func scope(forPath rawPath: String) -> RefreshScope? {
        let path = Self.normalize(rawPath)
        for (gitDir, prefix) in zip(gitDirectories, gitDirectoryPrefixes) {
            if path == gitDir { return .all }
            if path.hasPrefix(prefix) {
                return Self.scope(forGitInternal: String(path.dropFirst(prefix.count)))
            }
        }
        if path.hasPrefix(rootPrefix) || path == root {
            return .status
        }
        return nil
    }

    static func scope(forGitInternal relative: String) -> RefreshScope? {
        if relative.hasSuffix(".lock") { return nil }
        let first = relative.split(separator: "/", maxSplits: 1).first.map(String.init) ?? relative
        switch first {
        case "objects", "logs", "hooks", "info", "lfs", "modules":
            return nil
        case "HEAD", "packed-refs", "refs":
            return .all
        case "index":
            return relative == "index" ? .status : nil
        case "MERGE_HEAD", "MERGE_MSG", "CHERRY_PICK_HEAD", "REVERT_HEAD", "REBASE_HEAD",
             "rebase-merge", "rebase-apply", "sequencer", "BISECT_LOG":
            return .status
        case "worktrees":
            // 公共目录下其他 worktree 的私有状态，与本工作区无关。
            return nil
        default:
            return nil
        }
    }

    /// 去掉末尾的 `/`，并把 FSEvents 报告的 `/private/var` 一类真实路径与传入路径统一。
    static func normalize(_ path: String) -> String {
        var value = path
        // FSEvents 给的是桥接过来的 NSString，先转成原生字符串，下面几次前后缀比较才便宜。
        value.makeContiguousUTF8()
        while value.utf8.count > 1, value.utf8.last == UInt8(ascii: "/") { value.removeLast() }
        if value.hasPrefix("/private/var/") || value.hasPrefix("/private/tmp/") {
            value.removeFirst("/private".count)
        }
        return value
    }
}

/// 一个仓库的 FSEvents 监听。事件在后台队列上归类，命中的范围回到主线程交给 `onChange`。
///
/// FSEvents 本身已经按 `latency` 合并事件；更长的去抖与后来者优先由 `RefreshScheduler` 负责。
final class RepositoryWatcher {
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "ugit.repository-watcher", qos: .utility)
    private let context: WatcherContext

    init(filter: RepositoryWatchFilter, onChange: @escaping @MainActor (RefreshScope) -> Void) {
        context = WatcherContext(filter: filter, onChange: onChange)
    }

    isolated deinit {
        if let stream { Self.tearDown(stream, on: queue) }
    }

    func start() {
        guard stream == nil else { return }
        var streamContext = FSEventStreamContext(
            version: 0,
            // 流自己持有一份上下文（retain / release 回调），回调期间不依赖 watcher 还活着。
            info: Unmanaged.passUnretained(context).toOpaque(),
            retain: watcherContextRetain,
            release: watcherContextRelease,
            copyDescription: nil
        )
        let paths = context.filter.watchedPaths as CFArray
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagUseCFTypes)
        guard let created = FSEventStreamCreate(
            kCFAllocatorDefault,
            watcherCallback,
            &streamContext,
            paths,
            FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.1,
            flags
        ) else { return }
        FSEventStreamSetDispatchQueue(created, queue)
        FSEventStreamStart(created)
        stream = created
    }

    func stop() {
        guard let stream else { return }
        Self.tearDown(stream, on: queue)
        self.stream = nil
    }

    /// 在监听队列上同步停流：回调都串行跑在这个队列上，`sync` 返回时不会有正在执行的回调，
    /// 之后也不会再有。直接在主线程 Stop / Invalidate 不等进行中的回调，回调可能读到已释放的上下文
    /// （测试宿主里出现过 `WatcherContext.handle` 的 SIGSEGV）。回调只往主线程投 `Task`、从不同步等主线程，
    /// 所以这里 `sync` 不会死锁。
    private static func tearDown(_ stream: FSEventStreamRef, on queue: DispatchQueue) {
        queue.sync {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
        }
    }
}

/// FSEvents 回调拿到的上下文。只在监听队列上读，`filter` 不可变。
private nonisolated final class WatcherContext: @unchecked Sendable {
    let filter: RepositoryWatchFilter
    let onChange: @MainActor (RefreshScope) -> Void

    init(filter: RepositoryWatchFilter, onChange: @escaping @MainActor (RefreshScope) -> Void) {
        self.filter = filter
        self.onChange = onChange
    }

    func handle(paths: [String], flags: [FSEventStreamEventFlags]) {
        var scope: RefreshScope = []
        for (path, flag) in zip(paths, flags) {
            let mustRescan = UInt32(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
            if flag & mustRescan != 0 {
                scope = .all
                break
            }
            if let hit = filter.scope(forPath: path) {
                scope.formUnion(hit)
                if scope == .all { break }  // 范围已经最大，剩下的路径不用看
            }
        }
        guard !scope.isEmpty else { return }
        let onChange = onChange
        let result = scope
        Task { @MainActor in onChange(result) }
    }
}

nonisolated private func watcherCallback(
    _ stream: ConstFSEventStreamRef,
    _ info: UnsafeMutableRawPointer?,
    _ count: Int,
    _ eventPaths: UnsafeMutableRawPointer,
    _ eventFlags: UnsafePointer<FSEventStreamEventFlags>,
    _ eventIDs: UnsafePointer<FSEventStreamEventId>
) {
    guard let info else { return }
    let context = Unmanaged<WatcherContext>.fromOpaque(info).takeUnretainedValue()
    let paths = (unsafeBitCast(eventPaths, to: NSArray.self) as? [String]) ?? []
    let flags = Array(UnsafeBufferPointer(start: eventFlags, count: count))
    context.handle(paths: paths, flags: flags)
}

nonisolated private func watcherContextRetain(_ info: UnsafeRawPointer?) -> UnsafeRawPointer? {
    guard let info else { return nil }
    _ = Unmanaged<WatcherContext>.fromOpaque(info).retain()
    return info
}

nonisolated private func watcherContextRelease(_ info: UnsafeRawPointer?) {
    guard let info else { return }
    Unmanaged<WatcherContext>.fromOpaque(info).release()
}
