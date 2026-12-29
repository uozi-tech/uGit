import AppKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// ⌘K 切换器的键盘操作：↑↓ / ↩ / esc 由本地按键监视器接管，输入过滤走真实字段编辑器。
    @Suite("⌘K 切换器")
    struct Switcher {
        /// 三个存在的普通目录（打开时不会有 FSEvents 报错），按最近打开排序为 alpha、beta、gamma。
        private func makeModel() throws -> (UIFixture, WindowModel, [String]) {
            let fixture = try UIFixture()
            let paths = try ["alpha", "beta", "gamma"].map { try fixture.makeDirectory($0).path }
            try fixture.seed(paths)
            let model = fixture.makeWindowModel()
            model.isSwitcherPresented = true
            return (fixture, model, paths)
        }

        @Test("↓↓↩ 打开第 3 个仓库并关闭切换器")
        func arrowsThenReturn() async throws {
            let (fixture, model, paths) = try makeModel()
            let window = await UIProbe.mount(RepositorySwitcher(window: model), size: NSSize(width: 900, height: 600))
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            await UIProbe.press(UIProbe.Key.down, in: window)
            await UIProbe.press(UIProbe.Key.down, in: window)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)

            #expect(!model.isSwitcherPresented)
            #expect(model.repository?.root.path == paths[2])
        }

        @Test("↑ 在顶部不越界，↓ 在底部不越界")
        func arrowsClampAtEnds() async throws {
            let (fixture, model, paths) = try makeModel()
            let window = await UIProbe.mount(RepositorySwitcher(window: model), size: NSSize(width: 900, height: 600))
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            await UIProbe.press(UIProbe.Key.up, in: window)
            for _ in 0..<5 { await UIProbe.press(UIProbe.Key.down, in: window) }
            await UIProbe.press(UIProbe.Key.up, in: window)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)

            #expect(model.repository?.root.path == paths[1])
        }

        @Test("esc 关闭切换器，不打开任何仓库")
        func escapeCloses() async throws {
            let (fixture, model, _) = try makeModel()
            let window = await UIProbe.mount(RepositorySwitcher(window: model), size: NSSize(width: 900, height: 600))
            defer { UIProbe.close(window); _ = fixture }
            // 挂载后按键监视器要等 `updateNSView` 接上 handlers 才生效；刚挂上就按 esc 偶尔会被放过。
            await UIProbe.settle()

            await UIProbe.press(UIProbe.Key.escape, in: window)

            #expect(await UIProbe.waitUntil { !model.isSwitcherPresented })
            #expect(model.repository == nil)
        }

        @Test("在搜索框里输入过滤，↩ 打开过滤后的第一项")
        func typeToFilterThenReturn() async throws {
            let (fixture, model, paths) = try makeModel()
            let window = await UIProbe.mount(RepositorySwitcher(window: model), size: NSSize(width: 900, height: 600))
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            let content = try #require(window.contentView)
            let field = try #require(UIProbe.editableTextFields(in: content).first)
            await UIProbe.type("gam", into: field, in: window)
            #expect(field.stringValue == "gam")
            await UIProbe.press(UIProbe.Key.returnKey, in: window)

            #expect(model.repository?.root.path == paths[2])
            #expect(!model.isSwitcherPresented)
        }

        @Test("U8：仓库行是按钮，默认动作打开该仓库并关闭切换器")
        func rowDefaultActionOpens() async throws {
            let (fixture, model, paths) = try makeModel()
            let window = await UIProbe.mount(RepositorySwitcher(window: model), size: NSSize(width: 900, height: 600))
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            let row = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "switcher-row:\(paths[1])" })
            #expect(row.isButton)
            #expect(row.press())
            #expect(model.repository?.root.path == paths[1])
            #expect(!model.isSwitcherPresented)
        }

        @Test("U3：仓库多于一屏时 ↓ 连按，列表滚动跟随高亮行")
        func keyboardScrollFollows() async throws {
            let fixture = try UIFixture()
            let paths = try (0..<30).map { try fixture.makeDirectory(String(format: "repo%02d", $0)).path }
            try fixture.seed(paths)
            let model = fixture.makeWindowModel()
            model.isSwitcherPresented = true
            let window = await UIProbe.mount(RepositorySwitcher(window: model), size: NSSize(width: 900, height: 700))
            defer { UIProbe.close(window); _ = fixture }

            func visible(_ index: Int) -> Bool {
                guard let content = window.contentView,
                      let list = UIProbe.views(of: NSScrollView.self, in: content).max(by: { $0.frame.height < $1.frame.height }),
                      let node = UIProbe.node(identifier: "switcher-row:\(paths[index])", in: window),
                      let frame = UIProbe.windowFrame(of: node, in: window) else { return false }
                return list.convert(list.contentView.frame, to: nil).insetBy(dx: -1, dy: -1).contains(frame)
            }
            #expect(!visible(20))
            for _ in 0..<20 { await UIProbe.press(UIProbe.Key.down, in: window) }
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { visible(20) }, "↓ 移到第 21 项后它应在可视区")
        }

        @Test("按键只对本窗口生效：别的窗口的 esc 不关切换器")
        func ignoresOtherWindows() async throws {
            let (fixture, model, _) = try makeModel()
            let window = await UIProbe.mount(RepositorySwitcher(window: model), size: NSSize(width: 900, height: 600))
            let other = await UIProbe.mount(Color.clear, size: NSSize(width: 200, height: 200))
            defer { UIProbe.close(other); UIProbe.close(window); _ = fixture }

            await UIProbe.press(UIProbe.Key.escape, in: other)

            #expect(model.isSwitcherPresented)
        }
    }

    /// 主菜单的快捷键（宿主 App 的真实菜单）。
    @Suite("主菜单")
    struct MainMenu {
        private func items(_ menu: NSMenu?) -> [NSMenuItem] {
            (menu?.items ?? []).flatMap { [$0] + items($0.submenu) }
        }

        private func item(_ key: String, _ modifiers: NSEvent.ModifierFlags) -> NSMenuItem? {
            items(NSApp.mainMenu).first {
                $0.keyEquivalent.lowercased() == key
                    && $0.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == modifiers
            }
        }

        struct Shortcut: Sendable, CustomTestStringConvertible {
            var key: String
            var modifiers: NSEvent.ModifierFlags
            var title: String
            var testDescription: String { title }
        }

        @Test("「关于 uGit」换成了设置的「关于」页，不再打开系统关于面板")
        func aboutOpensSettings() throws {
            let about = try #require(items(NSApp.mainMenu).first { $0.title == "关于 uGit" }, "app 菜单里没有「关于 uGit」")
            #expect(about.action != #selector(NSApplication.orderFrontStandardAboutPanel(_:)))
            #expect(items(NSApp.mainMenu).filter { $0.action == #selector(NSApplication.orderFrontStandardAboutPanel(_:)) }.isEmpty)
        }

        @Test("仓库 / 文件菜单的快捷键都挂在主菜单上", arguments: [
            Shortcut(key: "k", modifiers: .command, title: "快速打开…"),
            Shortcut(key: "o", modifiers: .command, title: "添加仓库…"),
            Shortcut(key: "o", modifiers: [.command, .shift], title: "克隆仓库…"),
            Shortcut(key: "o", modifiers: [.command, .option], title: "扫描工作区…"),
            Shortcut(key: "r", modifiers: .command, title: "刷新"),
            Shortcut(key: "f", modifiers: [.command, .shift], title: "在 Finder 中显示"),
            Shortcut(key: "1", modifiers: .command, title: "更改"),
            Shortcut(key: "2", modifiers: .command, title: "历史"),
            Shortcut(key: "3", modifiers: .command, title: "分支"),
            Shortcut(key: "4", modifiers: .command, title: "储藏"),
            Shortcut(key: "5", modifiers: .command, title: "PR"),
            Shortcut(key: "t", modifiers: [.command, .shift], title: "获取"),
            Shortcut(key: "p", modifiers: [.command, .shift], title: "拉取"),
            Shortcut(key: "p", modifiers: .command, title: "推送"),
            Shortcut(key: "n", modifiers: [.command, .shift], title: "新建分支…"),
            Shortcut(key: "r", modifiers: [.command, .shift], title: "重命名…"),
            Shortcut(key: "d", modifiers: [.command, .shift], title: "删除…"),
            Shortcut(key: Self.backspace, modifiers: [.command, .shift], title: "丢弃全部改动…"),
            Shortcut(key: "s", modifiers: [.command, .shift], title: "储藏改动…"),
            Shortcut(key: "u", modifiers: [.command, .shift], title: "从默认分支更新"),
            Shortcut(key: "m", modifiers: [.command, .shift], title: "合并到当前分支…"),
            Shortcut(key: "h", modifiers: [.command, .shift], title: "压缩合并到当前分支…"),
            Shortcut(key: "e", modifiers: [.command, .shift], title: "变基当前分支…"),
            Shortcut(key: "r", modifiers: [.command, .option], title: "新建 PR…"),
            Shortcut(key: "a", modifiers: [.command, .shift], title: "在编辑器中打开"),
            Shortcut(key: "`", modifiers: .control, title: "在终端中打开"),
            Shortcut(key: "f", modifiers: .command, title: "查找…"),
            Shortcut(key: "g", modifiers: .command, title: "查找下一个"),
            Shortcut(key: "g", modifiers: [.command, .shift], title: "查找上一个"),
        ])
        func shortcut(_ shortcut: Shortcut) throws {
            let item = try #require(item(shortcut.key, shortcut.modifiers), "主菜单里没有 \(shortcut.title) 的快捷键")
            #expect(item.title == shortcut.title)
            // 同一组合键只能挂一个菜单项（比如 ⌘P 不能同时是「打印」和「推送」）。
            let all = items(NSApp.mainMenu).filter {
                $0.keyEquivalent.lowercased() == shortcut.key
                    && $0.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == shortcut.modifiers
            }
            #expect(all.count == 1, "\(shortcut.title) 的快捷键挂在多个菜单项上：\(all.map(\.title))")
        }

        /// SwiftUI `KeyEquivalent.delete`（⌫）落到 NSMenuItem 上的字符。
        nonisolated static var backspace: String { String(KeyEquivalent.delete.character) }

        @Test("「分支」菜单（照 GitHub Desktop）：项目与顺序；没有打开的仓库时全部置灰")
        func branchMenu() throws {
            let branch = try #require(NSApp.mainMenu?.items.first { $0.title == "分支" }?.submenu, "主菜单里没有「分支」")
            let titles = branch.items.filter { !$0.isSeparatorItem }.map(\.title)
            #expect(titles == [
                "新建分支…", "重命名…", "删除…",
                "丢弃全部改动…", "储藏改动…", "恢复最近的储藏",
                "从默认分支更新", "合并到当前分支…", "压缩合并到当前分支…", "变基当前分支…",
                "新建 PR…",
            ])
            branch.update()
            #expect(branch.items.filter { !$0.isSeparatorItem }.allSatisfy { !$0.isEnabled })
            // 「仓库」菜单不再有「新建分支…」。
            let repository = try #require(NSApp.mainMenu?.items.first { $0.title == "仓库" }?.submenu)
            #expect(!repository.items.contains { $0.title == "新建分支…" })
        }

        @Test("编辑 ▸ 查找：菜单被重建拿掉之后自动补回（不用等用户点开菜单或切回 App）")
        func findMenuReinstallsAfterRebuild() async throws {
            FindMenu.install()
            let edit = try #require(FindMenu.editMenu(in: NSApp.mainMenu), "没找到「编辑」菜单")
            #expect(await UIProbe.waitUntil { edit.items.contains { $0.identifier == FindMenu.identifier } })
            // 模拟 SwiftUI 重建：把「查找」那一项拿掉。
            edit.items.filter { $0.identifier == FindMenu.identifier }.forEach(edit.removeItem)
            #expect(await UIProbe.waitUntil { edit.items.contains { $0.identifier == FindMenu.identifier } }, "拿掉后应自动补回")
            #expect(edit.items.filter { $0.identifier == FindMenu.identifier }.count == 1)
        }

        @Test("编辑 ▸ 查找：三项都走 performTextFinderAction:（target 为空，经响应链）并带 NSTextFinder 的 tag；重装不重复")
        func findMenu() throws {
            let edit = try #require(FindMenu.editMenu(in: NSApp.mainMenu), "没找到「编辑」菜单")
            let parent = try #require(edit.items.first { $0.identifier == FindMenu.identifier }, "「编辑」里没有「查找」")
            let items = parent.submenu?.items ?? []
            #expect(items.map(\.title) == ["查找…", "查找下一个", "查找上一个"])
            #expect(items.allSatisfy { $0.action == #selector(NSResponder.performTextFinderAction(_:)) && $0.target == nil })
            #expect(items.map(\.tag) == [NSTextFinder.Action.showFindInterface, .nextMatch, .previousMatch].map(\.rawValue))
            // 再装一次（菜单开始跟踪 / 应用变活跃时会核一遍）：不多出第二份。
            #expect(FindMenu.ensureInstalled())
            #expect(edit.items.filter { $0.identifier == FindMenu.identifier }.count == 1)
            // 被 SwiftUI 重建拿掉后能补回来，分隔线不叠。
            let separators = edit.items.filter(\.isSeparatorItem).count
            edit.removeItem(parent)
            #expect(FindMenu.ensureInstalled())
            #expect(edit.items.filter { $0.identifier == FindMenu.identifier }.count == 1)
            #expect(edit.items.filter(\.isSeparatorItem).count == separators)
        }
    }
}
