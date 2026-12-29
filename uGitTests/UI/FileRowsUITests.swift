import AppKit
import Foundation
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// 历史 / 储藏 / 图谱共用的文件行（`FileListTable`）：右键菜单与同名无障碍动作（`FileRowMenu`）。
    /// 动作经注入的回调落到记录里，不启动任何外部应用。
    @Suite("文件行右键菜单")
    struct FileRows {
        @Test("右键菜单五项；「在编辑器中打开」交给窗口；工作区里已没有的文件只提示")
        func contextMenu() async throws {
            let fixture = try UIFixture()
            let root = try fixture.makeDirectory("files")
            try "x".write(to: root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            let model = RepositoryModel(root: root, environment: fixture.environment, credentials: fixture.credentials)
            final class Log { var opened: [(ExternalAppRole, URL)] = []; var notices: [String] = [] }
            let log = Log()
            model.onOpenExternally = { log.opened.append(($0, $1)) }
            model.onNotice = { text, _ in log.notices.append(text) }

            let files = [GitChangedFile(status: .modified, path: "a.txt"), GitChangedFile(status: .deleted, path: "gone/b.txt")]
            let view = FileListTable(repository: model, groups: [FileListGroup(entries: files)], selectedID: nil) { _ in }
            let window = await UIProbe.mount(view, size: NSSize(width: 320, height: 80))
            defer { UIProbe.close(window) }

            let row = try #require(await UIProbe.waitForNode(in: window) { $0.label.contains("a.txt") && $0.isButton })
            let expected = ["在 Finder 中显示", "用默认应用打开", "在编辑器中打开", "复制路径", "复制相对路径"]
            #expect(row.customActions.map(\.name) == expected)

            let frame = try #require(UIProbe.windowFrame(of: row, in: window))
            let menu = try #require(UIProbe.contextMenu(at: NSPoint(x: frame.midX, y: frame.midY), in: window))
            #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.title) == expected)
            menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "在编辑器中打开" }))
            #expect(log.opened.map(\.0) == [.editor])
            #expect(log.opened.first?.1.standardizedFileURL == root.appendingPathComponent("a.txt").standardizedFileURL)

            let gone = try #require(await UIProbe.waitForNode(in: window) { $0.label.contains("b.txt") && $0.isButton })
            #expect(gone.perform("在编辑器中打开"))
            #expect(log.opened.count == 1)
            #expect(log.notices.last?.contains("gone/b.txt") == true)

            model.openInTerminal()
            #expect(log.opened.last?.0 == .terminal)
            #expect(log.opened.last?.1 == root)
        }

        @Test("更改页的已删除文件：只留复制两项")
        func deletedInWorkingTree() throws {
            let fixture = try UIFixture()
            let model = RepositoryModel(root: try fixture.makeDirectory("deleted"), environment: fixture.environment, credentials: fixture.credentials)
            let titles = FileRowMenu.actions(repository: model, path: "x.txt", inWorkingTree: false).map(\.title)
            #expect(titles == ["复制路径", "复制相对路径"])
        }
    }
}
