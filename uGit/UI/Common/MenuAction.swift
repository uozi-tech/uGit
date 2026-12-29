import AppKit

/// 菜单项的闭包动作：`NSMenuItem.target` 是弱引用，这个对象同时挂在 `representedObject` 上保活。
final class MenuAction: NSObject {
    private let handler: () -> Void

    init(_ handler: @escaping () -> Void) {
        self.handler = handler
    }

    @objc func run() { handler() }

    /// 建一个执行 `handler` 的菜单项（`NSMenu` 原生右键菜单用，不是 SwiftUI `Menu`）。历史页、图谱页共用。
    static func item(_ title: String, systemImage: String? = nil, handler: (() -> Void)?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        if let systemImage { item.image = NSImage(systemSymbolName: systemImage, accessibilityDescription: nil) }
        if let handler {
            let action = MenuAction(handler)
            item.target = action
            item.action = #selector(run)
            item.representedObject = action
        }
        return item
    }
}
