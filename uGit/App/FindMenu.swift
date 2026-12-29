import AppKit

/// 主菜单「编辑 ▸ 查找」：查找… ⌘F / 查找下一个 ⌘G / 查找上一个 ⇧⌘G。
///
/// SwiftUI 的 `Commands` 做不出「action 是 `performTextFinderAction:`、target 为 nil」的菜单项，所以在 AppKit
/// 层往 SwiftUI 建好的「编辑」菜单里插一个子菜单：每项带 `NSTextFinder.Action` 的 tag，经响应链派发到
/// 第一响应者——diff 正文（`DiffDocumentView` → `DiffContainerView` 弹查找条 / 跳转）、文本框的字段编辑器
/// 等。没有接得住的响应者时 AppKit 自动置灰（`validateMenuItem`）。
///
/// SwiftUI 会在场景 / 命令变化时重建主菜单，所以装法是幂等的：启动后装一次，之后每次菜单栏开始跟踪、
/// 应用变成活跃时再核一遍，缺了就补。
enum FindMenu {
    static let identifier = NSUserInterfaceItemIdentifier("com.uozi.uGit.findMenu")
    private static let separatorIdentifier = NSUserInterfaceItemIdentifier("com.uozi.uGit.findMenu.separator")

    struct Entry {
        var title: String
        var key: String
        var modifiers: NSEvent.ModifierFlags
        var action: NSTextFinder.Action
    }

    static var entries: [Entry] {
        [
            Entry(title: String(localized: "查找…"), key: "f", modifiers: .command, action: .showFindInterface),
            Entry(title: String(localized: "查找下一个"), key: "g", modifiers: .command, action: .nextMatch),
            Entry(title: String(localized: "查找上一个"), key: "g", modifiers: [.command, .shift], action: .previousMatch),
        ]
    }

    private static var observers: [NSObjectProtocol] = []

    /// 装上并开始盯着（重复调用无害）。
    static func install() {
        ensureInstalled()
        guard observers.isEmpty else { return }
        let center = NotificationCenter.default
        observers = [
            center.addObserver(forName: NSMenu.didBeginTrackingNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { _ = ensureInstalled() }
            },
            center.addObserver(forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { _ = ensureInstalled() }
            },
        ]
        // SwiftUI 在命令状态变化时会重建菜单（换掉「编辑」的子菜单或删项），「查找」随之丢失；只靠上面两个时机
        // 补装的话，重建之后、用户下一次点开菜单之前 ⌘F 都不灵。菜单项一有增删改就排一次补装（同一轮只排一次）。
        for name in [NSMenu.didAddItemNotification, NSMenu.didRemoveItemNotification, NSMenu.didChangeItemNotification] {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { scheduleEnsure() }
            })
        }
    }

    private static var ensureScheduled = false

    private static func scheduleEnsure() {
        guard !ensureScheduled else { return }
        ensureScheduled = true
        DispatchQueue.main.async {
            ensureScheduled = false
            ensureInstalled()
        }
    }

    /// 「编辑」菜单里没有就插到「全选」后面；找不到「编辑」菜单（启动早期）时什么也不做。
    @discardableResult
    static func ensureInstalled(in mainMenu: NSMenu? = NSApp.mainMenu) -> Bool {
        guard let edit = editMenu(in: mainMenu) else { return false }
        if edit.items.contains(where: { $0.identifier == identifier }) { return true }
        // 上次装的分隔线如果还留着（子菜单被拿掉了），先清掉免得叠出两条。
        edit.items.filter { $0.identifier == separatorIdentifier }.forEach(edit.removeItem)
        let anchor = edit.items.lastIndex { $0.action == #selector(NSText.selectAll(_:)) }
            ?? edit.items.lastIndex { $0.action == #selector(NSText.paste(_:)) }
            ?? (edit.items.count - 1)
        let submenu = NSMenu(title: String(localized: "查找"))
        for entry in entries {
            let item = NSMenuItem(title: entry.title, action: #selector(NSResponder.performTextFinderAction(_:)),
                                  keyEquivalent: entry.key)
            item.keyEquivalentModifierMask = entry.modifiers
            item.tag = entry.action.rawValue
            submenu.addItem(item)
        }
        let parent = NSMenuItem(title: String(localized: "查找"), action: nil, keyEquivalent: "")
        parent.identifier = identifier
        parent.submenu = submenu
        let separator = NSMenuItem.separator()
        separator.identifier = separatorIdentifier
        edit.insertItem(separator, at: anchor + 1)
        edit.insertItem(parent, at: anchor + 2)
        return true
    }

    /// 认「编辑」菜单靠它里面的标准动作（拷贝 / 粘贴），不靠标题（标题随系统语言变）。
    static func editMenu(in mainMenu: NSMenu?) -> NSMenu? {
        mainMenu?.items.lazy.compactMap(\.submenu).first { menu in
            menu.items.contains { $0.action == #selector(NSText.copy(_:)) || $0.action == #selector(NSText.paste(_:)) }
        }
    }
}
