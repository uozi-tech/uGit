import AppKit
import SwiftUI
import XCTest
@testable import uGit

/// 清理窗口（「仓库 ▸ 清理分支与工作树…」）在宿主 App 里真实打开后的窗口设置：
///
/// - 与主窗口同一套自绘外壳：隐藏系统标题栏（透明、不显示标题文字）、内容铺到顶、不开整窗背景拖拽、不参与系统窗口标签、
///   红绿灯在自绘标题栏中线上（`customWindowChrome` + `.windowStyle(.hiddenTitleBar)`）；
/// - 进窗口列表：SwiftUI 的单例 `Window` 场景默认把窗口标成 `isExcludedFromWindowsMenu`、改在「窗口」菜单里放一条
///   「打开它」的命令（2026-11-23 实测：开着时 `excluded=true`，「窗口」菜单只有那条 `menuAction:` 命令，Dock 右键菜单
///   里也没有它）。现在开着时它在窗口列表里（`makeKeyAndOrderFront:`）、同名只有一条；关掉后不留。
///
/// 用 XCTest：要按顺序开关宿主 App 的真窗口。
nonisolated final class CleanupWindowChromeTests: XCTestCase {
    private static let title = "清理分支与工作树"

    /// 经「仓库 ▸ 清理分支与工作树…」打开（同用户的入口），等窗口出来。
    @MainActor private func openFromMenu() async throws -> NSWindow {
        let menu = try XCTUnwrap(NSApp.mainMenu?.items.first { $0.title == "仓库" }?.submenu, "没有「仓库」菜单")
        let index = menu.indexOfItem(withTitle: "清理分支与工作树…")
        XCTAssertGreaterThanOrEqual(index, 0, "「仓库」菜单里没有清理入口")
        menu.performActionForItem(at: index)
        var window: NSWindow?
        await UIProbe.waitUntil(timeout: .seconds(5)) {
            window = NSApp.windows.first { $0.title == Self.title && $0.isVisible }
            return window != nil
        }
        let opened = try XCTUnwrap(window, "清理窗口没打开：\(NSApp.windows.map(\.title))")
        await UIProbe.settle(400)
        return opened
    }

    @MainActor private func close(_ window: NSWindow) async {
        window.close()
        await UIProbe.waitUntil(timeout: .seconds(3)) { !window.isVisible }
        await UIProbe.settle(200)
    }

    /// 「窗口」菜单里标题是清理窗口的条目。
    @MainActor private func windowsMenuEntries() -> [NSMenuItem] {
        NSApp.windowsMenu?.items.filter { $0.title == Self.title } ?? []
    }

    @MainActor func testCleanupWindowUsesCustomChromeAndIsListedInWindowsMenu() async throws {
        let window = try await openFromMenu()

        // 自绘外壳。
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView), "内容没铺到标题栏下面")
        XCTAssertTrue(window.titlebarAppearsTransparent)
        XCTAssertEqual(window.titleVisibility, .hidden, "系统标题文字还显示着")
        XCTAssertFalse(window.isMovableByWindowBackground)
        XCTAssertEqual(window.titlebarSeparatorStyle, .none)
        XCTAssertEqual(window.tabbingMode, .disallowed)
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = try XCTUnwrap(window.standardWindowButton(type))
            let frame = button.convert(button.bounds, to: nil)
            XCTAssertEqual(window.frame.height - frame.midY, WindowChromeMetrics.titleBarHeight / 2, accuracy: 1, "\(type) 没在标题栏中线上")
        }

        // 窗口列表：标题仍是「清理分支与工作树」、不被排除、同名只有一条且是窗口列表条目。
        XCTAssertEqual(window.title, Self.title)
        XCTAssertFalse(window.isExcludedFromWindowsMenu, "清理窗口被排除在窗口列表之外（Dock 菜单与「窗口」菜单都看不到它）")
        let entries = windowsMenuEntries()
        XCTAssertEqual(entries.count, 1, "「窗口」菜单里同名条目：\(entries.map { NSStringFromSelector($0.action ?? Selector(("none"))) })")
        XCTAssertEqual(entries.first?.action, #selector(NSWindow.makeKeyAndOrderFront(_:)), "不是窗口列表条目（还是 SwiftUI 的打开命令？）")
        XCTAssertTrue(entries.first?.target === window)

        // 关掉后不留条目；再开一次（新的 NSWindow）照样进列表。
        await close(window)
        XCTAssertTrue(windowsMenuEntries().isEmpty, "关掉之后「窗口」菜单里还有它")
        let reopened = try await openFromMenu()
        XCTAssertFalse(reopened.isExcludedFromWindowsMenu)
        XCTAssertEqual(windowsMenuEntries().count, 1)
        await close(reopened)
    }
}
