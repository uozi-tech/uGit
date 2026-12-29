import SwiftUI

/// 「仓库」菜单里的外部打开三项：在编辑器中打开 ⇧⌘A、在终端中打开 ⌃`、在 GitHub / Gitea 查看 ⌥⌘G。
///
/// 快捷键照 GitHub Desktop，「在 GitHub 查看」除外：Desktop 用 ⇧⌘G，这里 ⇧⌘G 是「编辑 ▸ 查找 ▸ 查找上一个」
/// （diff 查找条在用），所以改成 ⌥⌘G。
struct ExternalOpenMenuItems: View {
    let window: WindowModel?

    var body: some View {
        Button(String(localized: "在编辑器中打开")) { window?.repository?.openInExternalEditor() }
            .keyboardShortcut("a", modifiers: [.command, .shift])
            .disabled(window?.repository == nil)
        Button(String(localized: "在终端中打开")) { window?.repository?.openInTerminal() }
            .keyboardShortcut("`", modifiers: [.control])
            .disabled(window?.repository == nil)
        let links = window?.repository?.webLinks
        Button(links.map(RepositoryModel.viewOnWebTitle) ?? String(localized: "在托管平台查看")) {
            if let links { window?.repository?.openWebPage(links.repositoryURL) }
        }
        .keyboardShortcut("g", modifiers: [.command, .option])
        .disabled(links == nil)
    }
}
