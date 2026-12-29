import SwiftUI

/// 换掉系统的「关于 uGit」：打开设置窗口的「关于」页（同 uTable `AboutCommands`），系统关于面板不再出现。
/// 「检查更新…」由 `UpdaterCommands` 用 `CommandGroup(after: .appInfo)` 追加在它下方，两者互不冲突。
struct AboutCommands: Commands {
    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            AboutMenuItem()
        }
    }
}

/// 单独成 View：要用环境里的 `openSettings`。
private struct AboutMenuItem: View {
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        Button(String(localized: "关于 uGit")) {
            UserDefaults.standard.set(SettingsRoot.Tab.about.rawValue, forKey: SettingsRoot.tabKey)
            openSettings()
        }
    }
}
