import Foundation
import Testing
import GitKit
@testable import uGit

/// 冲突进度与汇总（状态条文案、「继续」能否按、自动暂存哪些文件）。
@Suite("冲突标记进度")
@MainActor
struct ConflictProgressTests {
    private func conflict(_ path: String, _ kind: GitConflictKind = .bothModified) -> ChangeItem {
        ChangeItem(section: .conflicted,
                   entry: GitStatusEntry(kind: .unmerged(kind), path: path, index: .updatedButUnmerged, worktree: .updatedButUnmerged))
    }

    @Test("按冲突类型与扫描结果定进度")
    func progressFromScan() {
        #expect(ConflictProgress(kind: .bothModified, scan: .regions(3)) == .markers(3))
        #expect(ConflictProgress(kind: .bothAdded, scan: .regions(0)) == .markers(0))
        #expect(ConflictProgress(kind: .bothModified, scan: .binary) == .manual)
        #expect(ConflictProgress(kind: .bothModified, scan: .tooLarge) == .manual)
        #expect(ConflictProgress(kind: .bothModified, scan: nil) == .manual)
        // 一边删除：工作区可能有文件，也不算「标记清掉了」。
        #expect(ConflictProgress(kind: .deletedByThem, scan: .regions(0)) == .manual)
        #expect(ConflictProgress.markers(0).isReady)
        #expect(!ConflictProgress.manual.isReady)
        #expect(ConflictProgress.markers(2).rowLabel == "2 处冲突")
        #expect(ConflictProgress.markers(0).rowLabel == "已解决，待标记")
        #expect(ConflictProgress.manual.rowLabel == "需手动处理")
    }

    @Test("汇总：剩余文件 / 处数、可继续、自动暂存的文件")
    func summary() {
        let items = [conflict("a"), conflict("b"), conflict("c", .deletedByUs)]
        let pending = ConflictSummary(items: items, progress: ["a": .markers(2), "b": .markers(0), "c": .manual])
        #expect(pending.files == 3)
        #expect(pending.pendingFiles == 2)
        #expect(pending.regions == 2)
        #expect(pending.readyPaths == ["b"])
        #expect(!pending.allReady)
        #expect(pending.bannerText == "还有 2 个文件 · 2 处冲突")
        #expect(pending.blockReason != nil)

        let manualOnly = ConflictSummary(items: items, progress: ["a": .markers(0), "b": .markers(0), "c": .manual])
        #expect(manualOnly.bannerText == "还有 1 个文件需要处理")

        let ready = ConflictSummary(items: Array(items.prefix(2)), progress: ["a": .markers(0), "b": .markers(0)])
        #expect(ready.allReady)
        #expect(ready.blockReason == nil)
        #expect(ready.readyPaths == ["a", "b"])
        #expect(ready.bannerText == "冲突已全部解决，可以继续")

        // 还没扫描到的文件按需手动处理，不会被当成已解决。
        let unscanned = ConflictSummary(items: [conflict("x")], progress: [:])
        #expect(!unscanned.allReady)
        #expect(ConflictSummary().allReady)
    }

    @Test("扫描工作区：只读双方都改 / 都新增的未合并文件")
    func scanEntries() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ConflictProgressTests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try "<<<<<<< HEAD\na\n=======\nb\n>>>>>>> x\n".write(to: root.appendingPathComponent("m.txt"), atomically: true, encoding: .utf8)
        try "<<<<<<< HEAD\n".write(to: root.appendingPathComponent("d.txt"), atomically: true, encoding: .utf8)
        try "plain\n".write(to: root.appendingPathComponent("plain.txt"), atomically: true, encoding: .utf8)
        let entries = [
            conflict("m.txt").entry,
            conflict("d.txt", .deletedByThem).entry,
            GitStatusEntry(kind: .ordinary, path: "plain.txt", index: .unmodified, worktree: .modified),
        ]
        let result = await ConflictProgress.scan(root: root, entries: entries)
        #expect(result == ["m.txt": .markers(1), "d.txt": .manual])
    }
}
