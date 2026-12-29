import AppKit
import SwiftUI
import UAppKitBridge
import XCTest
@testable import uGit

/// 跨屏拖动窗口里能自动化的部分：断言宿主 App 真实主窗口的设置，以及它交给 WindowServer 的拖动区。
///
/// 「真的拖过两块屏幕」需要真鼠标和两块屏，留给人工；这里钉住修正依赖的几个前提：
/// - 主窗口不开整窗背景拖拽、不画标题栏分隔线、不参与系统窗口标签（`WindowChromeConfigurator`）；
/// - 注册域里 `NSScreenLayoutAdjustOnWindowMove == false`（`UGitApp.init` 最先做，源码守卫见
///   `SourceGuardTests.windowMoveFixRegisteredFirst`）；
/// - 主窗口标题栏带不在 WindowServer 拖动区里：读数与「挂了 `TitlebarDragRegion`」的对照窗口一致、
///   与不挂的对照窗口不同（拖动区的读法见 `WindowDragRegionTests`）。
///
/// 用 XCTest：读不到私有的拖动区数据时要 `XCTSkip`。
nonisolated final class MainWindowChromeTests: XCTestCase {
    /// 宿主 App 启动时由 `WindowGroup` 建出来的主窗口（排除测试自己建的窗口）。
    @MainActor private func hostMainWindow() async throws -> NSWindow {
        var window: NSWindow?
        await UIProbe.waitUntil(timeout: .seconds(5)) {
            window = NSApp.windows.first {
                !($0 is UIProbe.Window) && $0.isVisible && $0.styleMask.contains(.fullSizeContentView)
                    && $0.contentView is NSHostingView<AnyView> == false && $0.contentViewController != nil
            }
            return window != nil
        }
        return try XCTUnwrap(window, "宿主 App 没有主窗口：\(NSApp.windows.map { "\(type(of: $0)) \($0.frame)" })")
    }

    @MainActor func testHostMainWindowChrome() async throws {
        let window = try await hostMainWindow()
        XCTAssertFalse(window.isMovableByWindowBackground)
        XCTAssertEqual(window.titlebarSeparatorStyle, .none)
        // 不参与系统窗口标签：标签栏会压在内容区上（进程级开关在 UGitApp.init，测试宿主同样经过它）。
        XCTAssertEqual(window.tabbingMode, .disallowed)
        XCTAssertFalse(NSWindow.allowsAutomaticWindowTabbing)
        // 红绿灯中心在自绘标题栏（TitleBar.height）的垂直中线上，误差 1pt 内。
        for type in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            let button = try XCTUnwrap(window.standardWindowButton(type))
            let frame = button.convert(button.bounds, to: nil)
            let centerFromTop = window.frame.height - frame.midY
            XCTAssertEqual(centerFromTop, TitleBar.height / 2, accuracy: 1, "\(type) 没在标题栏中线上")
        }
        XCTAssertTrue(window.titlebarAppearsTransparent)
    }

    @MainActor func testScreenLayoutAdjustmentDisabledInRegistrationDomain() {
        let registered = UserDefaults.standard.volatileDomain(forName: UserDefaults.registrationDomain)
        XCTAssertEqual(registered[WindowMoveBehavior.screenLayoutAdjustKey] as? Bool, false)
        XCTAssertEqual(UserDefaults.standard.object(forKey: WindowMoveBehavior.screenLayoutAdjustKey) as? Bool, false)
    }

    @MainActor func testHostMainWindowTitlebarBandMatchesModifierControl() async throws {
        let main = try await hostMainWindow()
        let mainRows = try dragRegionRows(of: main)
        let size = main.frame.size
        let modifierWindow = controlWindow(size: size, content: Color.black.titlebarDragRegion())
        let plainWindow = controlWindow(size: size, content: Color.black)
        defer { UIProbe.close(modifierWindow); UIProbe.close(plainWindow) }
        let withModifier = try dragRegionRows(of: modifierWindow)
        let plain = try dragRegionRows(of: plainWindow)

        let mainBand = band(mainRows, size: size)
        let modifierBand = band(withModifier, size: size)
        let plainBand = band(plain, size: size)
        // 对照组先证明读数有效：不挂修饰器时标题栏带确实可拖。
        XCTAssertTrue(plainBand.contains(true), "对照窗口的标题栏带读不到拖动区，读数无效")
        XCTAssertEqual(mainBand, modifierBand, "主窗口标题栏带的拖动区与挂了 TitlebarDragRegion 的对照窗口不同")
        XCTAssertNotEqual(mainBand, plainBand)
        XCTAssertFalse(mainBand.contains(true), "主窗口标题栏带仍在 WindowServer 拖动区里")
    }

    // MARK: - 拖动区

    /// 与主窗口同尺寸、同样式的对照窗口（离屏）。
    @MainActor private func controlWindow(size: NSSize, content: some View) -> NSWindow {
        let window = UIProbe.makeWindow(size: size, styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView])
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = NSHostingView(rootView: content)
        window.orderFrontRegardless()
        return window
    }

    /// `_lastDragRegionData`：Int32 数组，前两项是头，之后每行 `[y, 本行元素总数, x0, x1, ...]`，y 从窗口底部算起。
    @MainActor private func dragRegionRows(of window: NSWindow) throws -> [(y: Int32, spans: [Int32])] {
        let selector = NSSelectorFromString("_lastDragRegionData")
        guard window.responds(to: selector) else { throw XCTSkip("这版 AppKit 没有 _lastDragRegionData") }
        var bytes = Data()
        for _ in 0..<40 {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            window.displayIfNeeded()
            bytes = window.perform(selector)?.takeUnretainedValue() as? Data ?? Data()
        }
        let values = bytes.withUnsafeBytes { Array($0.bindMemory(to: Int32.self)) }
        var rows: [(y: Int32, spans: [Int32])] = []
        var index = 2
        while index + 1 < values.count {
            let count = Int(values[index + 1])
            guard count >= 2, index + count <= values.count else { break }
            rows.append((values[index], Array(values[(index + 2)..<(index + count)])))
            index += count
        }
        return rows
    }

    /// 标题栏带（距顶 6 / 14 / 22pt）上每隔 40pt 一个采样点是否可拖。
    private func band(_ rows: [(y: Int32, spans: [Int32])], size: NSSize) -> [Bool] {
        var result: [Bool] = []
        for yFromTop in [CGFloat(6), 14, 22] {
            let y = Int32(size.height - yFromTop)
            let row = rows.last { $0.y <= y }
            for x in stride(from: CGFloat(100), to: size.width - 40, by: 40) {
                let draggable = row.map { row in
                    stride(from: 0, to: row.spans.count - 1, by: 2).contains { CGFloat(row.spans[$0]) <= x && x < CGFloat(row.spans[$0 + 1]) }
                } ?? false
                result.append(draggable)
            }
        }
        return result
    }
}
