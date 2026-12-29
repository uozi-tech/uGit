import AppKit
import UControlKit

/// App 委托：装「编辑 ▸ 查找」菜单（`FindMenu`）；退出前有写操作在跑先确认（U11）；退出时同步写出提交说明草稿
/// （U1）、清理 askpass 的 socket 文件。后台模式的窗口生命周期交给 UControlKit 的
/// `BackgroundWindowController`（后台启动时藏起窗口、用户再打开时按原顺序放回）。
final class UGitAppDelegate: NSObject, NSApplicationDelegate {
    var services: AppServices?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        services?.quitGuard.shouldTerminate() ?? .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        services?.drafts.flush()
        services?.credentials.stopServer()
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        BackgroundWindowController.shared.applicationWillFinishLaunching()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        BackgroundWindowController.shared.applicationDidFinishLaunching()
        // 「编辑 ▸ 查找」：SwiftUI 的主菜单此刻可能还没建好，下一轮再核一次（之后菜单变化时 FindMenu 自己补）。
        FindMenu.install()
        DispatchQueue.main.async { FindMenu.ensureInstalled() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        BackgroundWindowController.shared.applicationShouldHandleReopen()
    }
}
