import AppKit
import Foundation
import GitKit

/// 外部应用与网页：编辑器 / 终端打开、Finder、复制路径、「在 GitHub / Gitea 查看」。
extension RepositoryModel {
    /// 仓库里一个相对路径的绝对地址。
    func fileURL(_ path: String) -> URL {
        root.appendingPathComponent(path)
    }

    /// 用外部编辑器打开文件；不给路径时打开整个仓库目录。
    func openInExternalEditor(path: String? = nil) {
        if let path {
            guard requireWorkingTreeFile(path) else { return }
            onOpenExternally?(.editor, fileURL(path))
        } else {
            onOpenExternally?(.editor, root)
        }
    }

    /// 在外部终端里打开仓库目录。
    func openInTerminal() {
        onOpenExternally?(.terminal, root)
    }

    /// 在 Finder 中显示工作区里的文件（提交里的文件可能已经删了：先查一下，不在就提示）。
    func revealWorkingTreeFile(_ path: String) {
        guard requireWorkingTreeFile(path) else { return }
        reveal(path: path)
    }

    /// 在 Finder 中显示仓库目录（同「仓库 ▸ 在 Finder 中显示」⇧⌘F）。
    func revealRepositoryInFinder() {
        revealInFinder([root])
    }

    /// 在 Finder 中选中这些地址（经 `onRevealInFinder`，窗口的测试替身也能接住）。
    func revealInFinder(_ urls: [URL]) {
        if let onRevealInFinder {
            onRevealInFinder(urls)
        } else {
            NSWorkspace.shared.activateFileViewerSelecting(urls)
        }
    }

    /// 用默认应用打开工作区里的文件。
    func openWorkingTreeFile(_ path: String) {
        guard requireWorkingTreeFile(path) else { return }
        openFile(path: path)
    }

    /// 复制路径：绝对路径或仓库内的相对路径。
    func copyPath(_ path: String, relative: Bool) {
        if relative {
            copyToPasteboard(path, notice: String(localized: "已复制相对路径"))
        } else {
            copyToPasteboard(fileURL(path).path, notice: String(localized: "已复制路径"))
        }
    }

    private func requireWorkingTreeFile(_ path: String) -> Bool {
        if FileManager.default.fileExists(atPath: fileURL(path).path) { return true }
        onNotice?(String(localized: "工作区里没有 \(path)（可能已删除或改名）"), .warning)
        return false
    }

    // MARK: - 网页

    /// 托管平台上的网页地址；仓库没有托管（没有 remote、认不出主机）时为 nil，菜单项隐藏。
    var webLinks: HostingWebLinks? { webLinksProvider?() }

    /// 没有 scheme 的地址（平台给的站内相对路径没补全）不交出去：系统打不开，只会弹「应用程序无法打开 -50」。
    func openWebPage(_ url: URL) {
        guard url.scheme?.isEmpty == false else { return }
        onOpenWebPage?(url)
    }

    /// 「在 GitHub 查看」之类的菜单标题。
    static func viewOnWebTitle(_ links: HostingWebLinks) -> String {
        String(localized: "在 \(links.platformName) 查看")
    }
}
