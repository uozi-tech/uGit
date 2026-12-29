import SwiftUI

/// 「uGit ▸ 检查更新…」：插在「关于 uGit」下方（`.appInfo` 组之后，同 uTable）。
/// Sparkle 正在检查 / 下载时、以及 Debug 构建里禁用。
struct UpdaterCommands: Commands {
    let updater: SoftwareUpdater

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            CheckForUpdatesMenuItem(updater: updater)
        }
    }
}

/// 单独成 View：菜单项的 `disabled` 读 `@Observable` 的 updater，View 的 body 会跟着重算。
private struct CheckForUpdatesMenuItem: View {
    let updater: SoftwareUpdater

    var body: some View {
        Button(String(localized: "检查更新…")) { updater.checkForUpdates() }
            .disabled(!updater.isCheckMenuEnabled)
    }
}
