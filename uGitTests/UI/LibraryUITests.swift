import AppKit
import Foundation
import Testing
@testable import uGit

extension UITests {
    /// 仓库管理：添加文件夹、扫描工作区、仓库行的打开 / 重命名 / 在 Finder 中显示 / 移除。
    ///
    /// 选目录面板（`NSOpenPanel.runModal`）与 Finder 换成 `WindowModel` 的两个注入点；
    /// 其余都经欢迎页的真实按钮、仓库行的无障碍动作、重命名弹层的文本框和移除确认框操作。
    @Suite("仓库管理")
    struct Library {
        private let size = NSSize(width: 1100, height: 700)

        /// 记录每次弹面板时的参数，返回预先排好的目录。
        private final class PanelStub {
            var answers: [[URL]] = []
            var requests: [WindowModel.DirectoryPanelRequest] = []

            func install(on model: WindowModel) {
                model.pickDirectories = { [unowned self] request in
                    requests.append(request)
                    return answers.isEmpty ? [] : answers.removeFirst()
                }
            }
        }

        private func statusBarShows(_ text: String, in window: NSWindow) async -> Bool {
            await UIProbe.waitForNode(in: window) { $0.label.contains(text) } != nil
        }

        @Test("添加仓库：新增、已在列表两种提示，不是仓库时问要不要在这里创建；取消面板什么也不做")
        func addRepositories() async throws {
            let fixture = try UIFixture()
            let repository = try await fixture.makeRepository("alpha")
            let plain = try fixture.makeDirectory("plain")
            let model = fixture.makeWindowModel()
            let stub = PanelStub()
            stub.install(on: model)
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }

            func pressAdd() async throws {
                model.closeRepository()  // 回到欢迎页（打开仓库后卡片里换成了更改页）
                let button = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("添加仓库") })
                #expect(button.press())
            }

            stub.answers = [[repository], [repository], [plain], []]
            try await pressAdd()
            #expect(await UIProbe.waitUntil { model.notice?.text == "已添加 1 个仓库" })
            #expect(model.notice?.kind == .success)
            #expect(model.repository?.root.path == repository.path)
            #expect(model.library.items.map(\.path) == [repository.path])
            #expect(stub.requests.last == WindowModel.DirectoryPanelRequest(
                allowsMultipleSelection: true, prompt: "添加", message: "选择一个或多个 Git 仓库所在的文件夹"))
            #expect(await statusBarShows("已添加 1 个仓库", in: window))

            try await pressAdd()
            #expect(await UIProbe.waitUntil { model.notice?.text == "仓库已在列表中" })
            #expect(model.notice?.kind == .info)
            #expect(model.library.items.count == 1)

            // 只选了一个不是仓库的文件夹：不再只是提示，而是问要不要「在这里创建仓库」（新建仓库的测试见 NewRepositoryUITests）。
            try await pressAdd()
            #expect(await UIProbe.waitUntil { model.nonRepositoryFolder == plain })
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "在这里创建仓库" } != nil)
            #expect(model.repository == nil)
            #expect(model.library.items.count == 1)
            let cancel = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "取消" })
            #expect(cancel.press())
            #expect(await UIProbe.waitUntil { model.nonRepositoryFolder == nil })

            let before = model.notice
            try await pressAdd()
            await UIProbe.settle(300)
            #expect(stub.requests.count == 4)
            #expect(model.notice == before)
        }

        @Test("扫描工作区：进度出现在状态栏，完成后提示找到几个、新增几个；空目录提示没找到")
        func scanWorkspace() async throws {
            let fixture = try UIFixture()
            let root = try fixture.makeDirectory("workspace")
            _ = try await fixture.makeRepository("workspace/one")
            _ = try await fixture.makeRepository("workspace/group/two")
            let empty = try fixture.makeDirectory("empty")
            let model = fixture.makeWindowModel()
            let stub = PanelStub()
            stub.install(on: model)
            stub.answers = [[root], [empty]]
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }

            let scan = try #require(UIProbe.button("扫描工作区…", exact: false, in: window))
            #expect(scan.press())
            #expect(model.scan?.root == root)
            #expect(stub.requests.last?.allowsMultipleSelection == false)
            #expect(stub.requests.last?.prompt == "扫描")

            #expect(await UIProbe.waitUntil { model.scan == nil && model.notice != nil })
            #expect(model.notice?.text == "扫描完成：找到 2 个仓库，新增 2 个")
            #expect(model.notice?.kind == .success)
            #expect(Set(model.library.items.map(\.name)) == ["one", "two"])
            #expect(await statusBarShows("扫描完成：找到 2 个仓库", in: window))

            model.closeRepository()
            let again = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("扫描工作区") })
            #expect(again.press())
            #expect(await UIProbe.waitUntil { model.scan == nil && model.notice?.kind == .warning })
            #expect(model.notice?.text.hasPrefix("扫描完成：") == true)
            #expect(model.notice?.text.hasSuffix("下没有找到 Git 仓库") == true)
        }

        /// 欢迎页的仓库列表：三个普通目录（不必是仓库，打开时只是报错）。
        private func mountWelcome() async throws -> (UIFixture, WindowModel, NSWindow, [String]) {
            let fixture = try UIFixture()
            let paths = try ["alpha", "beta", "gamma"].map { try fixture.makeDirectory($0).path }
            try fixture.seed(paths)
            let model = fixture.makeWindowModel()
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            return (fixture, model, window, paths)
        }

        private func row(_ path: String, in window: NSWindow) async throws -> UIProbe.Node {
            try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "repository-row:\(path)" })
        }

        @Test("仓库行：默认动作打开；命名动作齐全")
        func rowOpens() async throws {
            let (fixture, model, window, paths) = try await mountWelcome()
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            let beta = try await row(paths[1], in: window)
            #expect(beta.isButton)
            #expect(Set(beta.customActions.map(\.name)) == ["重命名", "在 Finder 中显示", "从列表移除", "在编辑器中打开", "在终端中打开"])
            #expect(beta.press())
            #expect(await UIProbe.waitUntil { model.repository?.root.path == paths[1] })
        }

        @Test("仓库行：右键菜单（U9）与悬停按钮同一组操作，菜单项真的执行")
        func rowContextMenu() async throws {
            let (fixture, model, window, paths) = try await mountWelcome()
            defer { UIProbe.close(window); _ = fixture }
            var revealed: [[URL]] = []
            model.revealInFinder = { revealed.append($0) }

            let node = try await row(paths[2], in: window)
            let frame = try #require(UIProbe.windowFrame(of: node, in: window))
            let menu = try #require(UIProbe.contextMenu(at: NSPoint(x: frame.midX, y: frame.midY), in: window))
            let titles = menu.items.filter { !$0.isSeparatorItem }.map(\.title)
            #expect(titles == ["打开", "重命名…", "在 Finder 中显示", "在编辑器中打开", "在终端中打开", "从列表移除…"])

            menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "在 Finder 中显示" }))
            #expect(revealed == [[URL(fileURLWithPath: paths[2])]])
            menu.performActionForItem(at: try #require(menu.items.firstIndex { $0.title == "从列表移除…" }))
            #expect(model.removalCandidate?.path == paths[2])
        }

        @Test("仓库行：在 Finder 中显示收到该仓库的 URL")
        func rowReveals() async throws {
            let (fixture, model, window, paths) = try await mountWelcome()
            defer { UIProbe.close(window); _ = fixture }
            var revealed: [[URL]] = []
            model.revealInFinder = { revealed.append($0) }

            #expect(try await row(paths[2], in: window).perform("在 Finder 中显示"))
            #expect(revealed == [[URL(fileURLWithPath: paths[2])]])
        }

        @Test("仓库行：重命名弹层输入后 ↩ 写进库，列表显示新名字")
        func rowRenames() async throws {
            let (fixture, model, window, paths) = try await mountWelcome()
            defer { UIProbe.close(window); _ = fixture }

            #expect(try await row(paths[0], in: window).perform("重命名"))
            #expect(await UIProbe.waitUntil { model.aliasEditing?.path == paths[0] })
            var field: NSTextField?
            await UIProbe.waitUntil {
                field = window.contentView.flatMap { UIProbe.editableTextFields(in: $0).first }
                return field != nil
            }
            await UIProbe.type("Alpha App", into: try #require(field), in: window)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)

            #expect(await UIProbe.waitUntil { model.aliasEditing == nil })
            #expect(model.library.item(forPath: paths[0])?.alias == "Alpha App")
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "repository-row:\(paths[0])" && $0.label.contains("Alpha App") } != nil)
        }

        @Test("仓库行：移除先弹确认，取消不动，确认后从库里移除并提示")
        func rowRemoves() async throws {
            let (fixture, model, window, paths) = try await mountWelcome()
            defer { UIProbe.close(window); _ = fixture }

            #expect(try await row(paths[1], in: window).perform("从列表移除"))
            #expect(await UIProbe.waitUntil { model.removalCandidate?.path == paths[1] })
            let cancel = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "取消" })
            #expect(cancel.press())
            #expect(await UIProbe.waitUntil { model.removalCandidate == nil })
            #expect(model.library.items.count == 3)

            #expect(try await row(paths[1], in: window).perform("从列表移除"))
            let confirm = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "移除" })
            #expect(confirm.press())
            #expect(await UIProbe.waitUntil { model.library.item(forPath: paths[1]) == nil })
            #expect(model.removalCandidate == nil)
            #expect(model.library.items.count == 2)
            #expect(model.notice?.text.hasPrefix("已从列表移除 beta") == true)
            #expect(FileManager.default.fileExists(atPath: paths[1]), "移除只动列表，不删磁盘上的目录")
        }
    }
}
