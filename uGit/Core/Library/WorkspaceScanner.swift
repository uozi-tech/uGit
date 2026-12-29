import Foundation

/// 工作区扫描：从选定目录深度优先找 git 仓库（移植自 Electron 版 `workspace-repositories.ts`，加了
/// 忽略表、深度上限、取消与进度）。
///
/// - 目录里有 `.git`（目录或文件，后者是 linked worktree / 子模块）就算仓库，不再往下钻；
/// - 不进隐藏目录、符号链接目录（防环）和 `ignoredDirectoryNames` 里的目录，`vendor/bundle` 也跳过；
/// - 超过 `maxDepth` 层不再深入（根目录为第 0 层）；
/// - 同步执行、周期性检查 `Task.isCancelled`，调用方负责放到后台（见 `scan(_:progress:)`）。
nonisolated struct WorkspaceScanner: Sendable {
    struct Progress: Sendable, Equatable {
        var directoriesVisited: Int
        var repositoriesFound: Int
    }

    static let defaultMaxDepth = 6

    static let ignoredDirectoryNames: Set<String> = [
        "node_modules", ".build", "Pods", "Carthage", "DerivedData",
        "bower_components", "__pycache__", ".venv", "venv", ".gradle", "target",
    ]

    var maxDepth: Int = WorkspaceScanner.defaultMaxDepth
    /// 每走过这么多个目录汇报一次进度。
    var progressInterval: Int = 64

    /// 后台扫描。取消调用方 Task 时抛 `CancellationError`。
    @concurrent
    func scan(_ root: URL, progress: @escaping @Sendable (Progress) -> Void) async throws -> [URL] {
        try scanSynchronously(root, progress: progress)
    }

    func scanSynchronously(_ root: URL, progress: (Progress) -> Void = { _ in }) throws -> [URL] {
        let fileManager = FileManager.default
        let keys: [URLResourceKey] = [.isDirectoryKey, .isSymbolicLinkKey]
        var stack: [(url: URL, depth: Int)] = [(root.standardizedFileURL, 0)]
        var found: [URL] = []
        var visited = 0

        while let (directory, depth) = stack.popLast() {
            if visited % 32 == 0, Task.isCancelled { throw CancellationError() }
            visited += 1
            if visited % progressInterval == 0 {
                progress(Progress(directoriesVisited: visited, repositoriesFound: found.count))
            }

            guard let entries = try? fileManager.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: keys,
                options: []
            ) else { continue }

            if entries.contains(where: { $0.lastPathComponent == ".git" }) {
                found.append(directory)
                continue
            }
            guard depth < maxDepth else { continue }

            var children: [URL] = []
            for entry in entries {
                let name = entry.lastPathComponent
                guard Self.shouldDescend(into: name, parentName: directory.lastPathComponent) else { continue }
                guard let values = try? entry.resourceValues(forKeys: Set(keys)),
                      values.isDirectory == true, values.isSymbolicLink != true
                else { continue }
                children.append(entry)
            }
            // 倒序压栈，出栈时按名字顺序访问，结果稳定。
            children.sort { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedDescending }
            stack.append(contentsOf: children.map { ($0, depth + 1) })
        }
        progress(Progress(directoriesVisited: visited, repositoriesFound: found.count))
        return found.sorted { $0.path.localizedStandardCompare($1.path) == .orderedAscending }
    }

    static func shouldDescend(into name: String, parentName: String) -> Bool {
        if name.hasPrefix(".") { return false }  // 隐藏目录（.git 本身在上面已经处理）
        if ignoredDirectoryNames.contains(name) { return false }
        if name == "bundle", parentName == "vendor" { return false }
        if name.hasSuffix(".app") || name.hasSuffix(".xcarchive") { return false }
        return true
    }
}
