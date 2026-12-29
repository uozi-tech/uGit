import Foundation

/// 清理能腾出多少磁盘空间（docs/branch-cleanup.md §4）：工作树、孤儿目录的占用。
/// 分支不算：删了分支提交还在对象库里，要等 gc 才释放，也算不准。
///
/// 清理窗口（扫完在后台量）与命令行的 `cleanup scan --sizes` 共用。
nonisolated enum CleanupSizes {
    /// 同时量几个目录（大目录是纯 IO，并发多了互相拖慢）。
    static let concurrency = 2

    /// 目录占用的磁盘空间（分配大小，含 node_modules 这类忽略的文件）：不跟符号链接，硬链接按出现次数算，
    /// 所以是上限估计。读不了的子项跳过；路径不存在时为 `nil`。取消时抛 `CancellationError`。
    static func allocatedSize(of url: URL) throws -> Int64? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        guard isDirectory.boolValue else { return size(of: url) }
        guard let enumerator = FileManager.default.enumerator(
            at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })
        else { return nil }
        var total: Int64 = 0
        var visited = 0
        while let file = enumerator.nextObject() as? URL {
            visited += 1
            if visited % 1024 == 0, Task.isCancelled { throw CancellationError() }
            total += size(of: file)
        }
        return total
    }

    private static let keys: Set<URLResourceKey> = [.totalFileAllocatedSizeKey, .fileAllocatedSizeKey]

    private static func size(of file: URL) -> Int64 {
        guard let values = try? file.resourceValues(forKeys: keys) else { return 0 }
        return Int64(values.totalFileAllocatedSize ?? values.fileAllocatedSize ?? 0)
    }

    /// 限流量一批目录，每量完一个调一次 `report`（量不出来的报 `nil`）。取消后不再报。
    @concurrent
    static func measure(_ paths: [String], report: @escaping @Sendable (String, Int64?) async -> Void) async {
        await withTaskGroup(of: (String, Int64?)?.self) { group in
            var next = 0
            func enqueue() {
                guard next < paths.count else { return }
                let path = paths[next]
                next += 1
                group.addTask {
                    do {
                        return (path, try allocatedSize(of: URL(fileURLWithPath: path, isDirectory: true)))
                    } catch {
                        return nil
                    }
                }
            }
            for _ in 0..<concurrency { enqueue() }
            while let result = await group.next() {
                guard !Task.isCancelled else { group.cancelAll(); return }
                if let (path, size) = result { await report(path, size) }
                enqueue()
            }
        }
    }

    /// 一次量完（命令行用）。
    static func measure(_ paths: [String]) async -> [String: Int64] {
        let results = Results()
        await measure(paths) { path, size in
            if let size { await results.set(path, size) }
        }
        return await results.values
    }

    private actor Results {
        var values: [String: Int64] = [:]
        func set(_ path: String, _ size: Int64) { values[path] = size }
    }
}
