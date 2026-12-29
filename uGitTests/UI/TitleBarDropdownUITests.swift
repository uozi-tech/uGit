import AppKit
import Foundation
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 标题栏的仓库下拉（`UDDropdown`，uAppKit 1.20.1 起触发器是 AX 按钮）：打开 → 子面板里的
    /// 仓库行与底部动作。
    @Suite("标题栏仓库下拉")
    struct TitleBarDropdown {
        private let size = NSSize(width: 1100, height: 700)

        private func mount() async throws -> (UIFixture, WindowModel, NSWindow, [String]) {
            let fixture = try UIFixture()
            let paths = try ["alpha", "beta"].map { try fixture.makeDirectory($0).path }
            try fixture.seed(paths)
            let model = fixture.makeWindowModel()
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            return (fixture, model, window, paths)
        }

        /// 按下触发器，等子面板出来，返回面板的内容视图。
        private func openDropdown(in window: NSWindow, title: String = "选择仓库") async throws -> NSView {
            let trigger = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains(title) && $0.label.contains(UFormat.shortcut("⌘K")) },
                                       "标题栏下拉的触发器不是 AX 按钮（需要 uAppKit ≥ 1.20.1）")
            #expect((window.childWindows ?? []).isEmpty)
            #expect(trigger.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            return try #require(window.childWindows?.first?.contentView)
        }

        private func node(in panel: NSView, _ predicate: @escaping (UIProbe.Node) -> Bool) async -> UIProbe.Node? {
            var found: UIProbe.Node?
            await UIProbe.waitUntil(timeout: .seconds(5)) {
                found = UIProbe.nodes(in: panel).first(where: predicate)
                return found != nil
            }
            return found
        }

        @Test("打开下拉：子面板列出仓库行和三个动作；按「搜索仓库」收起面板并打开切换器")
        func searchOpensSwitcher() async throws {
            let (fixture, model, window, paths) = try await mount()
            defer { UIProbe.close(window); _ = fixture }

            let panel = try await openDropdown(in: window)
            for path in paths {
                #expect(await node(in: panel) { $0.identifier == "repository-row:\(path)" } != nil)
            }
            #expect(await node(in: panel) { $0.isButton && $0.label.contains("添加仓库") } != nil)
            #expect(await node(in: panel) { $0.isButton && $0.label.contains("扫描工作区") } != nil)
            let search = try #require(await node(in: panel) { $0.isButton && $0.label.contains("搜索仓库") })
            #expect(search.press())

            #expect(await UIProbe.waitUntil { model.isSwitcherPresented })
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty }, "选了动作之后下拉应收起")
        }

        @Test("下拉里的仓库行：默认动作打开该仓库并收起面板")
        func rowOpens() async throws {
            let (fixture, model, window, paths) = try await mount()
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            let panel = try await openDropdown(in: window)
            let beta = try #require(await node(in: panel) { $0.identifier == "repository-row:\(paths[1])" })
            #expect(beta.press())
            #expect(await UIProbe.waitUntil { model.repository?.root.path == paths[1] })
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty })
        }

        @Test("下拉里 ↓↓↩ 打开第二个仓库并收起面板")
        func arrowsThenReturn() async throws {
            let (fixture, model, window, paths) = try await mount()
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            let panel = try await openDropdown(in: window)
            #expect(await node(in: panel) { $0.identifier == "repository-row:\(paths[1])" } != nil)
            let panelWindow = try #require(panel.window)
            // 按键监视器挂上面板窗口之后再按：它比仓库行晚一拍装好，第一下可能落在装好之前。
            #expect(await UIProbe.waitUntil {
                UIProbe.views(of: SwitcherKeyMonitor.MonitorView.self, in: panel).contains { $0.window === panelWindow }
            })
            await UIProbe.press(UIProbe.Key.down, in: panelWindow)
            await UIProbe.press(UIProbe.Key.down, in: panelWindow)
            await UIProbe.press(UIProbe.Key.returnKey, in: panelWindow)

            #expect(await UIProbe.waitUntil { model.repository?.root.path == paths[1] })
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty })
        }

        @Test("下拉里输入查询后 ↩ 打开第一个命中的仓库")
        func queryThenReturn() async throws {
            let (fixture, model, window, paths) = try await mount()
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            let panel = try await openDropdown(in: window)
            let panelWindow = try #require(panel.window)
            var field: NSTextField?
            await UIProbe.waitUntil {
                field = UIProbe.editableTextFields(in: panel).first
                return field != nil
            }
            await UIProbe.type("bet", into: try #require(field), in: panelWindow)
            #expect(await UIProbe.waitUntil { UIProbe.nodes(in: panel).first { $0.identifier == "repository-row:\(paths[0])" } == nil })
            await UIProbe.press(UIProbe.Key.returnKey, in: panelWindow)

            #expect(await UIProbe.waitUntil { model.repository?.root.path == paths[1] })
        }

        @Test("下拉里的仓库行：重命名 → 弹层输入 ↩ 写进库，标题栏显示别名")
        func rowRenames() async throws {
            let (fixture, model, window, paths) = try await mount()
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }
            model.open(path: paths[0])

            let panel = try await openDropdown(in: window, title: "alpha")
            let alpha = try #require(await node(in: panel) { $0.identifier == "repository-row:\(paths[0])" })
            #expect(alpha.perform("重命名"))
            #expect(await UIProbe.waitUntil { model.aliasEditing?.path == paths[0] })
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty })

            var field: NSTextField?
            await UIProbe.waitUntil {
                // 按占位（目录名）认弹层里的输入框：窗口里还有「提交标题」，子视图的先后不保证。
                field = window.contentView.flatMap {
                    UIProbe.editableTextFields(in: $0).first { $0.placeholderString == "alpha" }
                }
                return field != nil
            }
            // 弹层的焦点和初值由 SwiftUI 异步落定：整套并行时可能晚于第一次输入，把输入冲掉（偶发失败）。
            // 等文本框真的在编辑后再输入；输入后核对内容，被冲掉就全选重输一次。
            let input = try #require(field)
            await UIProbe.waitUntil { input.currentEditor() != nil }
            await UIProbe.settle(120)
            for _ in 0..<3 where input.stringValue != "Alpha App" {
                (input.currentEditor() as? NSTextView)?.selectAll(nil)
                await UIProbe.type("Alpha App", into: input, in: window)
            }
            #expect(input.stringValue == "Alpha App")
            await UIProbe.press(UIProbe.Key.returnKey, in: window)
            // ↩ 之后先让主循环把提交走完再开始轮询：不等这一下时整套里约一半的次数等不到别名写进库（2026-11-19 实测，
            // 加上后连跑 10 次全过）。
            await UIProbe.settle(300)

            #expect(await UIProbe.waitUntil { model.library.item(forPath: paths[0])?.alias == "Alpha App" })
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("Alpha App") } != nil,
                    "标题栏触发器没换成别名")
        }

        @Test("下拉里的仓库行：在 Finder 中显示（面板不收起）、移除（确认后从库里移除）")
        func rowRevealsAndRemoves() async throws {
            let (fixture, model, window, paths) = try await mount()
            defer { UIProbe.close(window); _ = fixture }
            var revealed: [[URL]] = []
            model.revealInFinder = { revealed.append($0) }

            let panel = try await openDropdown(in: window)
            let beta = try #require(await node(in: panel) { $0.identifier == "repository-row:\(paths[1])" })
            #expect(beta.perform("在 Finder 中显示"))
            #expect(revealed == [[URL(fileURLWithPath: paths[1])]])
            #expect(!(window.childWindows ?? []).isEmpty)

            #expect(beta.perform("从列表移除"))
            #expect(await UIProbe.waitUntil { model.removalCandidate?.path == paths[1] })
            let confirm = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "移除" })
            #expect(confirm.press())
            #expect(await UIProbe.waitUntil { model.library.item(forPath: paths[1]) == nil })
            #expect(model.library.items.map(\.path) == [paths[0]])
        }

        @Test("下拉里的「添加仓库…」「扫描工作区…」弹选目录面板")
        func panelActionsPickDirectories() async throws {
            let (fixture, model, window, _) = try await mount()
            defer { UIProbe.close(window); _ = fixture }
            var requests: [WindowModel.DirectoryPanelRequest] = []
            model.pickDirectories = { requests.append($0); return [] }

            var panel = try await openDropdown(in: window)
            #expect(try #require(await node(in: panel) { $0.isButton && $0.label.contains("添加仓库") }).press())
            #expect(await UIProbe.waitUntil { requests.count == 1 })
            #expect(requests.last?.allowsMultipleSelection == true)
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty })

            panel = try await openDropdown(in: window)
            #expect(try #require(await node(in: panel) { $0.isButton && $0.label.contains("扫描工作区") }).press())
            #expect(await UIProbe.waitUntil { requests.count == 2 })
            #expect(requests.last?.allowsMultipleSelection == false)
        }

        @Test("分支下拉：过滤后列表变短、面板跟着变矮；点一个分支切过去并收起")
        func branchDropdown() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
            for name in ["feature/one", "feature/two", "fix/three", "docs"] { try await fixture.git("branch", name, in: url) }
            try fixture.seed([url.path])
            let model = fixture.makeWindowModel()
            model.open(path: url.path)
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }
            let repository = try #require(model.repository)
            #expect(await UIProbe.waitUntil { repository.branches.count == 5 && repository.currentBranchName != nil })

            let trigger = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.hasPrefix("当前分支 ") })
            #expect(trigger.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            let child = try #require(window.childWindows?.first)
            let panel = try #require(child.contentView)
            #expect(await node(in: panel) { $0.label.contains("feature/two") } != nil)
            #expect(LayoutAssertions.problems(in: panel).isEmpty, "\(LayoutAssertions.problems(in: panel))")
            let before = child.frame.height
            let field = try #require(UIProbe.editableTextFields(in: panel).first)
            await UIProbe.type("three", into: field, in: child)
            #expect(await UIProbe.waitUntil { child.frame.height < before - 50 }, "列表变短后面板没变矮：\(before) 到 \(child.frame.height)")
            let row = try #require(await node(in: panel) { $0.label.contains("fix/three") })
            #expect(row.press())
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { repository.currentBranchName == "fix/three" })
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty })
        }

        @Test("打开下拉：有未提交改动的仓库行尾出现指示器，干净的仓库没有")
        func changesIndicator() async throws {
            let fixture = try UIFixture()
            let clean = try await fixture.makeRepository("clean")
            try await fixture.commit(["a.txt": "a\n"], message: "init", in: clean)
            let dirty = try await fixture.makeRepository("dirty")
            try await fixture.commit(["a.txt": "a\n"], message: "init", in: dirty)
            try "changed\n".write(to: dirty.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
            try fixture.seed([dirty.path, clean.path])
            let model = fixture.makeWindowModel()
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            defer { UIProbe.close(window); _ = fixture }

            let panel = try await openDropdown(in: window)
            let indicators = model.library.indicators
            await indicators.waitUntilIdle()
            #expect(indicators.entry(for: dirty.path).indicator?.hasChanges == true)
            #expect(indicators.entry(for: clean.path).indicator == .clean)

            // 行是 `.combine`：指示器的无障碍标签并进行的标签里。
            #expect(await node(in: panel) { $0.identifier == "repository-row:\(dirty.path)" && $0.label.contains("有未提交的改动") } != nil,
                    "脏仓库的行没有改动指示器")
            let cleanRow = try #require(await node(in: panel) { $0.identifier == "repository-row:\(clean.path)" })
            #expect(!cleanRow.label.contains("有未提交的改动"))
            #expect(indicators.probeCount == 2)
        }
    }
}

