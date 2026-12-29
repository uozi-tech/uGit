import AppKit

extension ChangeRowActions {
    /// 同一组操作的原生菜单（AppKit 列表的右键）：有 `children` 的项是子菜单。写操作进行中时置灰。
    static func menu(_ actions: [Action], disabled: Bool = false) -> NSMenu? {
        guard !actions.isEmpty else { return nil }
        let menu = NSMenu()
        menu.autoenablesItems = false
        for action in actions {
            if action.isDivider {
                menu.addItem(.separator())
                continue
            }
            let item = MenuAction.item(action.title, systemImage: action.systemImage.isEmpty ? nil : action.systemImage,
                                       handler: action.children.isEmpty ? action.run : nil)
            item.isEnabled = !disabled
            if !action.children.isEmpty { item.submenu = Self.menu(action.children, disabled: disabled) }
            menu.addItem(item)
        }
        return menu
    }
}
