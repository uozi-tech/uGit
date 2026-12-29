import AppKit
import SwiftUI
import UAppKitBridge
import XCTest
@testable import uGit

// 类型来自 uAppKit 的 UAppKitBridge（那边有同一组测试）。这里保留一份，确认 uGit 实际链接的
// 版本在本机的 AppKit / SwiftUI 上仍能把标题栏带摘出拖动区。

/// 读 AppKit 真正交给 WindowServer 的拖动区，确认 `TitlebarDragRegion` 摘掉了标题栏带。
///
/// 铺满窗口的底色是这条用例的关键条件：真实窗口都铺满了可命中内容，会触发 SwiftUI 的
/// 「防拖动区覆盖整窗就作废」。对照组先证明这个条件确实让标题栏带可拖，也证明读数有效。
/// 用 XCTest 而不是 Swift Testing：读不到私有数据时要 `XCTSkip`。
nonisolated final class WindowDragRegionTests: XCTestCase {
    private let size = NSSize(width: 800, height: 400)

    @MainActor func testFullWindowContentLeavesTitlebarBandDraggableWithoutModifier() throws {
        let rows = try dragRegionRows(for: Color.black)
        XCTAssertTrue(contains(rows, x: size.width / 2, yFromTop: 14))
    }

    @MainActor func testModifierRemovesTitlebarBandFromDragRegion() throws {
        // 先确认同样的读法能读到拖动区，否则下面的「不包含」没有意义。
        _ = try dragRegionRows(for: Color.black)

        let rows = try dragRegionRows(for: Color.black.titlebarDragRegion())
        for x in [CGFloat(100), size.width / 2, size.width - 100] {
            XCTAssertFalse(contains(rows, x: x, yFromTop: 14), "x=\(x)")
        }
    }

    @MainActor func testInactiveModifierKeepsTitlebarBandDraggable() throws {
        let rows = try dragRegionRows(for: Color.black.modifier(TitlebarDragRegion(isActive: false)))
        XCTAssertTrue(contains(rows, x: size.width / 2, yFromTop: 14))
    }

    @MainActor func testWindowMoveDoesNotAdjustFrameForScreenLayout() {
        let suite = "WindowMoveBehaviorTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }

        WindowMoveBehavior.disableScreenLayoutAdjustment(in: defaults)

        XCTAssertEqual(defaults.object(forKey: "NSScreenLayoutAdjustOnWindowMove") as? Bool, false)
        XCTAssertEqual(WindowMoveBehavior.screenLayoutAdjustKey, "NSScreenLayoutAdjustOnWindowMove")
        // App 启动时已经注册到标准域。
        XCTAssertEqual(UserDefaults.standard.object(forKey: "NSScreenLayoutAdjustOnWindowMove") as? Bool, false)
    }

    /// `_lastDragRegionData` 的格式：Int32 数组，前两项是头，之后每行
    /// `[y, 本行元素总数, x0, x1, x2, x3...]`，y 从窗口底部算起。
    @MainActor private func dragRegionRows(for content: some View) throws -> [(y: Int32, spans: [Int32])] {
        let selector = NSSelectorFromString("_lastDragRegionData")
        // 摆在所有屏幕之外：判据是 WindowServer 的拖动区数据，不需要被看见（不抢屏）。
        let window = NSWindow(
            contentRect: NSRect(origin: NSPoint(x: -20000, y: -20000), size: size),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        guard window.responds(to: selector) else {
            throw XCTSkip("这版 AppKit 没有 _lastDragRegionData")
        }
        defer { window.orderOut(nil) }
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.contentView = NSHostingView(rootView: content)
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))
        window.orderFrontRegardless()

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

    private func contains(_ rows: [(y: Int32, spans: [Int32])], x: CGFloat, yFromTop: CGFloat) -> Bool {
        let y = Int32(size.height - yFromTop)
        guard let row = rows.last(where: { $0.y <= y }) else { return false }
        return stride(from: 0, to: row.spans.count - 1, by: 2).contains { index in
            CGFloat(row.spans[index]) <= x && x < CGFloat(row.spans[index + 1])
        }
    }
}
