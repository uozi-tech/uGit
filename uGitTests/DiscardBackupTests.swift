import Foundation
import GitKit
import Testing
@testable import uGit

/// U10：丢弃可恢复——丢弃前备份到废纸篓（测试里换成临时目录），状态栏给「撤销」。
@Suite("丢弃可恢复")
struct DiscardBackupTests {
    /// 测试用的「废纸篓」：移到夹具目录里，不碰用户的废纸篓。
    private func fakeTrash(_ fixture: UIFixture) throws -> (DiscardBackup.Trasher, URL) {
        let trash = try fixture.makeDirectory("Trash")
        return ({ url in
            let destination = trash.appendingPathComponent(url.lastPathComponent, isDirectory: true)
            try FileManager.default.moveItem(at: url, to: destination)
            return destination
        }, trash)
    }

    @Test("丢弃已跟踪 + 未跟踪文件：先备份再还原；撤销后内容回来；提示带「撤销」")
    func discardAndUndo() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("discard")
        try await fixture.commit(["tracked.txt": "original\n", "dir/other.txt": "o\n"], message: "base", in: url)
        try "edited\n".write(to: url.appendingPathComponent("tracked.txt"), atomically: true, encoding: .utf8)
        try "new file\n".write(to: url.appendingPathComponent("dir/new.txt"), atomically: true, encoding: .utf8)

        let window = fixture.makeWindowModel()
        window.open(path: url.path)
        let repository = try #require(window.repository)
        let (trasher, trash) = try fakeTrash(fixture)
        repository.trashItem = trasher
        #expect(await UIProbe.waitUntil { repository.changes.sections.flatMap(\.items).count == 2 })

        let items = repository.changes.sections.flatMap(\.items)
        repository.confirmDiscard(items)
        let confirmation = try #require(repository.confirmation)
        #expect(confirmation.message.contains("备份到废纸篓"))
        repository.confirmation = nil
        confirmation.action()

        #expect(await UIProbe.waitUntil { repository.activity == nil && window.notice?.action != nil })
        #expect(repository.alert == nil)
        #expect(try String(contentsOf: url.appendingPathComponent("tracked.txt"), encoding: .utf8) == "original\n")
        #expect(!FileManager.default.fileExists(atPath: url.appendingPathComponent("dir/new.txt").path))
        let backup = try #require(repository.lastDiscardBackup)
        #expect(backup.folder.deletingLastPathComponent() == trash)
        #expect(Set(backup.files) == ["tracked.txt", "dir/new.txt"])
        #expect(try String(contentsOf: backup.folder.appendingPathComponent("tracked.txt"), encoding: .utf8) == "edited\n")
        #expect(window.notice?.text.contains("备份在废纸篓") == true)

        let action = try #require(window.notice?.action)
        window.performNoticeAction(action)
        #expect(await UIProbe.waitUntil { repository.activity == nil && repository.lastDiscardBackup == nil })
        #expect(try String(contentsOf: url.appendingPathComponent("tracked.txt"), encoding: .utf8) == "edited\n")
        #expect(try String(contentsOf: url.appendingPathComponent("dir/new.txt"), encoding: .utf8) == "new file\n")
        repository.stop()
    }

    @Test("只有被删除的已跟踪文件：没有可备份的内容，不建备份，照常丢弃")
    func nothingToBackUp() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let backup = try DiscardBackup.make(root: root, paths: ["gone.txt"], trash: { _ in
            Issue.record("不应移动任何东西")
            return root
        })
        #expect(backup == nil)
    }

    @Test("撤销过期（已被下一次丢弃取代）：提示去废纸篓找")
    func staleUndo() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("stale")
        let repository = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        var notices: [String] = []
        repository.onNotice = { text, _ in notices.append(text) }
        repository.undoDiscard(UUID())
        #expect(notices.last?.contains("废纸篓") == true)
    }
}
