import AppKit
import SwiftUI

/// 右键菜单的一项，历史页、图谱页、分支页「最近提交」共用。菜单先生成成值，再转成 `NSMenu`
/// （`menu(_:)`）或 SwiftUI `.contextMenu` 的按钮（`contextButtons(_:)`）：测试直接断言项目、调用动作，不用弹出原生菜单。
struct MenuEntry {
    var title: String
    var enabled = true
    /// 有子项时是子菜单，自己的 `action` 不用。
    var children: [MenuEntry] = []
    var action: (() -> Void)?

    static let separator = MenuEntry(title: "-")
    var isSeparator: Bool { title == "-" && action == nil && children.isEmpty }

    /// 转成原生菜单：分隔线照搬，禁用的项灰掉（`autoenablesItems = false`），有子项的挂子菜单。
    static func menu(_ entries: [MenuEntry]) -> NSMenu {
        let menu = NSMenu()
        menu.autoenablesItems = false
        for entry in entries {
            if entry.isSeparator {
                menu.addItem(.separator())
                continue
            }
            let item = MenuAction.item(entry.title, handler: entry.children.isEmpty ? entry.action : nil)
            item.isEnabled = entry.enabled
            if !entry.children.isEmpty {
                item.submenu = Self.menu(entry.children)
            }
            menu.addItem(item)
        }
        return menu
    }
}
