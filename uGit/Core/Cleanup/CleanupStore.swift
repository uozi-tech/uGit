import CryptoKit
import Foundation

/// 清理记录与归档（docs/branch-cleanup.md §3）：`Application Support/uGit/Cleanup/` 下
/// - `log.jsonl`：每删一项追加一行 `deleted`，恢复后追加一行 `restored`（只追加，不改写旧行）；
/// - `<仓库名>-<路径哈希>/<时间>/`：删工作树前归档的补丁与未跟踪文件、删孤儿分支前打的 bundle，保留 30 天。
///
/// 命令行的 `cleanup-apply / log / undo` 与以后的清理窗口共用。不持有状态，读写都直接落盘。
nonisolated struct CleanupStore: Sendable {
    let directory: URL
    /// 孤儿目录移到哪里：`nil` 是系统废纸篓（能「放回原处」）；测试指到临时目录，不碰用户的废纸篓。
    let trashDirectory: URL?
    /// 归档保留多久（之后下次清理时删掉）。
    static let archiveRetention: TimeInterval = 30 * 24 * 3600

    init(directory: URL, trashDirectory: URL? = nil) {
        self.directory = directory
        self.trashDirectory = trashDirectory
    }

    /// 把目录移到废纸篓，返回它在废纸篓里的位置。
    func trash(_ url: URL) throws -> URL? {
        guard let trashDirectory else { return try Self.systemTrash(url) }
        try FileManager.default.createDirectory(at: trashDirectory, withIntermediateDirectories: true)
        let destination = trashDirectory.appendingPathComponent("\(url.lastPathComponent)-\(UUID().uuidString.prefix(8))")
        try FileManager.default.moveItem(at: url, to: destination)
        return destination
    }

    static func systemTrash(_ url: URL) throws -> URL? {
        var trashed: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &trashed)
        return trashed as URL?
    }

    /// 正式位置；测试用 `init(directory:)` 指到临时目录。
    static func live() -> CleanupStore? {
        guard let support = try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
        else { return nil }
        return CleanupStore(directory: support.appendingPathComponent("uGit/Cleanup", isDirectory: true))
    }

    var logURL: URL { directory.appendingPathComponent("log.jsonl") }

    // MARK: - 记录

    /// 一条清理记录：删了什么、删前指向哪个提交、归档在哪。
    struct Entry: Codable, Sendable, Equatable, Identifiable {
        var id: String
        var date: Date
        /// 仓库（扫描用的主工作树根）。
        var repository: String
        var repositoryTitle: String
        /// `branch` / `remote_branch` / `worktree` / `directory`。
        var kind: String
        /// 本地分支短名、远端分支带 remote 前缀（`origin/topic`）；工作树、孤儿目录是目录。
        var name: String
        /// 分支删前的 tip / 工作树的 HEAD。
        var sha: String?
        /// 工作树检出的分支。
        var branch: String?
        var verdict: String
        var reasons: [String]
        /// 归档目录（工作树）、bundle 文件（孤儿分支）或废纸篓里的位置（孤儿目录）。
        var archive: String?
        /// 已经按这条记录恢复过（`cleanup-undo`）。
        var restoredAt: Date?
        /// 远端分支所在的 remote。
        var remote: String?
    }

    private struct Line: Codable {
        /// `deleted` / `restored`。
        var event: String
        var entry: Entry?
        var id: String?
        var date: Date?
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    func append(_ entries: [Entry]) throws {
        try appendLines(entries.map { Line(event: "deleted", entry: $0) })
    }

    func markRestored(_ id: String, at date: Date = Date()) throws {
        try appendLines([Line(event: "restored", id: id, date: date)])
    }

    private func appendLines(_ lines: [Line]) throws {
        guard !lines.isEmpty else { return }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var data = Data()
        for line in lines {
            data.append(try Self.encoder.encode(line))
            data.append(0x0A)
        }
        if !FileManager.default.fileExists(atPath: logURL.path) {
            try data.write(to: logURL, options: .atomic)
            return
        }
        let handle = try FileHandle(forWritingTo: logURL)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: data)
    }

    /// 全部记录，新的在前。读不懂的行跳过（以后加的事件、写了一半的行）。
    func entries() -> [Entry] {
        guard let data = try? Data(contentsOf: logURL) else { return [] }
        var order: [String] = []
        var byID: [String: Entry] = [:]
        for raw in data.split(separator: 0x0A) {
            guard let line = try? Self.decoder.decode(Line.self, from: Data(raw)) else { continue }
            switch line.event {
            case "deleted":
                guard let entry = line.entry else { continue }
                if byID[entry.id] == nil { order.append(entry.id) }
                byID[entry.id] = entry
            case "restored":
                guard let id = line.id else { continue }
                byID[id]?.restoredAt = line.date
            default:
                continue
            }
        }
        return order.reversed().compactMap { byID[$0] }
    }

    // MARK: - 归档

    /// 这一次清理在某个仓库下的归档目录（不创建）：`<仓库名>-<路径哈希 8 位>/<yyyyMMdd-HHmmss>`。
    func archiveDirectory(repository: String, title: String, date: Date) -> URL {
        let digest = SHA256.hash(data: Data(repository.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return directory
            .appendingPathComponent("\(Self.sanitized(title))-\(digest)", isDirectory: true)
            .appendingPathComponent(formatter.string(from: date), isDirectory: true)
    }

    /// 文件名里能用的部分：路径分隔符、冒号、换行换成 `_`。
    static func sanitized(_ name: String) -> String {
        let cleaned = name.map { "/:\\\n\r\0".contains($0) ? "_" : $0 }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return result.isEmpty ? "_" : String(result.prefix(80))
    }

    /// 删掉超过保留期的归档（按每次清理的目录的修改时间）。失败不报，下次再删。
    func pruneArchives(now: Date = Date()) {
        let manager = FileManager.default
        guard let repositories = try? manager.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey]) else { return }
        for repository in repositories where (try? repository.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
            guard let runs = try? manager.contentsOfDirectory(at: repository, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for run in runs {
                guard let modified = try? run.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                      now.timeIntervalSince(modified) > Self.archiveRetention else { continue }
                try? manager.removeItem(at: run)
            }
            if (try? manager.contentsOfDirectory(atPath: repository.path))?.isEmpty == true {
                try? manager.removeItem(at: repository)
            }
        }
    }
}
