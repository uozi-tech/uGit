import AppKit
import Testing
@testable import uGit

/// `MenuEntry` → `NSMenu`：历史页、图谱页、工作树页的右键菜单都经这一处转换。
@Suite("右键菜单条目")
struct MenuEntryTests {
    @Test("分隔线、禁用、子菜单照搬；点菜单项执行对应动作")
    func convertsToNSMenu() throws {
        var fired: [String] = []
        let entries: [MenuEntry] = [
            MenuEntry(title: "甲") { fired.append("甲") },
            MenuEntry(title: "乙", enabled: false) { fired.append("乙") },
            .separator,
            MenuEntry(title: "丙", children: [
                MenuEntry(title: "丙一") { fired.append("丙一") },
                MenuEntry(title: "丙二", enabled: false) { fired.append("丙二") },
            ]),
        ]
        let menu = MenuEntry.menu(entries)
        #expect(!menu.autoenablesItems, "禁用状态由条目决定，不让 AppKit 按 target 自动启用")
        #expect(menu.items.map(\.title) == ["甲", "乙", "", "丙"])
        #expect(menu.items.map(\.isSeparatorItem) == [false, false, true, false])
        #expect(menu.items.filter { !$0.isSeparatorItem }.map(\.isEnabled) == [true, false, true])

        let parent = menu.items[3]
        #expect(!(parent.target is MenuAction) && parent.representedObject == nil, "有子项的那一项自己不挂动作")
        let submenu = try #require(parent.submenu)
        #expect(submenu.items.map(\.title) == ["丙一", "丙二"])
        #expect(submenu.items.map(\.isEnabled) == [true, false])

        menu.performActionForItem(at: 0)
        submenu.performActionForItem(at: 0)
        #expect(fired == ["甲", "丙一"])
    }

    @Test("分隔线只认 `.separator`：标题是「-」但带动作的是普通项")
    func separatorIdentity() {
        #expect(MenuEntry.separator.isSeparator)
        #expect(!MenuEntry(title: "-") {}.isSeparator)
        #expect(!MenuEntry(title: "-", children: [MenuEntry(title: "子")]).isSeparator)
    }
}
