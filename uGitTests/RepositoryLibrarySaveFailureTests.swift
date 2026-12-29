import Foundation
import Testing
@testable import uGit

/// 仓库列表写盘失败：撤回这次的改动（列表只显示真正存下的）、记日志、窗口提示原因。
@Suite("仓库列表写盘失败")
struct RepositoryLibrarySaveFailureTests {
    private static let reason = "磁盘已满（测试）"

    @Test("添加失败：新加的仓库撤回，记一条日志，原因只能取走一次；恢复后能照常添加")
    func addRollsBack() async throws {
        let persistence = FailingLibraryPersistence()
        let fixture = try UIFixture(libraryPersistence: persistence)
        let url = try await fixture.makeRepository("alpha")

        persistence.failing = true
        let result = await fixture.library.add([url])
        #expect(result.added.count == 1, "校验本身照常，只是没存下")
        #expect(fixture.library.items.isEmpty, "没存下的不该出现在列表里")
        #expect(persistence.loggedFailures == [Self.reason])
        #expect(fixture.library.takeSaveFailure() == Self.reason)
        #expect(fixture.library.takeSaveFailure() == nil, "原因被取走后不再重复提示")

        persistence.failing = false
        _ = await fixture.library.add([url])
        #expect(fixture.library.items.map(\.path) == [url.path], "撤回后上下文是干净的，下一次照常写入")
        #expect(fixture.library.takeSaveFailure() == nil)
        #expect(persistence.loggedFailures.count == 1)
    }

    @Test("改名、标记打开、移除失败：都退回写盘前的样子")
    func mutationsRollBack() async throws {
        let persistence = FailingLibraryPersistence()
        let fixture = try UIFixture(libraryPersistence: persistence)
        let url = try await fixture.makeRepository("alpha")
        _ = await fixture.library.add([url])
        let library = fixture.library
        let path = try #require(library.items.first?.path)
        library.rename(path: path, alias: "旧名字")
        #expect(library.item(forPath: path)?.alias == "旧名字")

        persistence.failing = true
        library.rename(path: path, alias: "新名字")
        #expect(library.item(forPath: path)?.alias == "旧名字")
        library.markOpened(path: path, at: Date(timeIntervalSince1970: 1_000))
        #expect(library.item(forPath: path)?.lastOpenedAt == nil)
        library.remove(path: path)
        #expect(library.item(forPath: path) != nil, "移除没存下，仓库还在")
        #expect(persistence.loggedFailures == [Self.reason, Self.reason, Self.reason])
        #expect(library.takeSaveFailure() == Self.reason)
    }

    @Test("窗口：打开仓库时记「最近打开」失败，提示条说明原因")
    func windowShowsReason() async throws {
        let persistence = FailingLibraryPersistence()
        let fixture = try UIFixture(libraryPersistence: persistence)
        let url = try await fixture.makeRepository("alpha")
        _ = await fixture.library.add([url])
        let path = try #require(fixture.library.items.first?.path)
        let window = fixture.makeWindowModel()

        persistence.failing = true
        window.open(path: path)
        defer { window.repository?.stop() }
        let notice = try #require(window.notice)
        #expect(notice.kind == .warning)
        #expect(notice.text == "仓库列表没能保存：\(Self.reason)")
        #expect(fixture.library.item(forPath: path)?.lastOpenedAt == nil)
        #expect(persistence.loggedFailures == [Self.reason])
    }
}
