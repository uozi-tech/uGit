import Foundation

/// 丢弃改动之前的备份（U10：丢弃可恢复，照 GitHub Desktop 的做法）。
///
/// 丢弃前把工作区里要被还原 / 删除的文件原样复制进一个文件夹（保留相对路径），整个文件夹移到废纸篓：
/// - 状态栏提示里给「撤销」（`restore()` 把文件拷回原处，覆盖丢弃后的内容）；
/// - 错过了也能去废纸篓里找「uGit 丢弃的改动 …」。
///
/// 只备份工作区里真实存在的文件：被删除的已跟踪文件丢弃后会由 git 恢复，不需要备份。
struct DiscardBackup: Identifiable, Equatable {
    let id = UUID()
    let root: URL
    /// 备份文件夹（通常已在废纸篓里）。
    let folder: URL
    /// 备份了的文件（相对仓库根）。
    let files: [String]

    /// 把文件夹移到废纸篓，返回它在废纸篓里的位置。测试换成移到临时目录（不碰用户的废纸篓）。
    typealias Trasher = (URL) throws -> URL

    static let moveToTrash: Trasher = { url in
        var result: NSURL?
        try FileManager.default.trashItem(at: url, resultingItemURL: &result)
        return (result as URL?) ?? url
    }

    /// 复制 `paths` 里存在的文件并移到废纸篓；一个都没有时返回 `nil`。
    static func make(root: URL, paths: [String], date: Date = Date(), trash: Trasher = moveToTrash) throws -> DiscardBackup? {
        let fileManager = FileManager.default
        let existing = paths.filter { path in
            var isDirectory: ObjCBool = false
            return fileManager.fileExists(atPath: root.appendingPathComponent(path).path, isDirectory: &isDirectory) && !isDirectory.boolValue
        }
        guard !existing.isEmpty else { return nil }

        let stamp = date.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false).timeSeparator(.omitted).dateTimeSeparator(.space))
        let staging = fileManager.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
            .appendingPathComponent("uGit 丢弃的改动 \(root.lastPathComponent) \(stamp)", isDirectory: true)
        for path in existing {
            let destination = staging.appendingPathComponent(path)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fileManager.copyItem(at: root.appendingPathComponent(path), to: destination)
        }
        let folder = try trash(staging)
        try? fileManager.removeItem(at: staging.deletingLastPathComponent())
        return DiscardBackup(root: root, folder: folder, files: existing)
    }

    /// 撤销：把备份的文件拷回工作区（覆盖丢弃后的内容）。
    func restore() throws {
        let fileManager = FileManager.default
        for path in files {
            let source = folder.appendingPathComponent(path)
            let destination = root.appendingPathComponent(path)
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if fileManager.fileExists(atPath: destination.path) {
                try fileManager.removeItem(at: destination)
            }
            try fileManager.copyItem(at: source, to: destination)
        }
    }
}
