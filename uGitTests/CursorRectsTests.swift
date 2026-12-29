import AppKit
import Testing
@testable import uGit

/// `addCursorRect` 收到 null / 无穷 / 空矩形会抛 NSInternalInconsistencyException 闪退（PR 正文里点开链接撞到过）。
@Suite("光标矩形：与可见区求交，只留非空有限的")
struct CursorRectsTests {
    @Test("不相交（交集是 CGRect.null）、可见区为空、无穷大可见区都不产出矩形")
    func dropsUnusable() {
        let visible = NSRect(x: 0, y: 0, width: 100, height: 20)
        #expect(CursorRects.clipped([NSRect(x: 0, y: 50, width: 30, height: 10)], to: visible).isEmpty)
        #expect(CursorRects.clipped([NSRect(x: 0, y: 0, width: 30, height: 10)], to: .zero).isEmpty)
        #expect(CursorRects.clipped([NSRect(x: 0, y: 0, width: 30, height: 10)], to: .null).isEmpty)
        #expect(CursorRects.clipped([NSRect(x: 0, y: 0, width: 30, height: 10)], to: .infinite).isEmpty)
        #expect(CursorRects.clipped([NSRect(x: 0, y: 0, width: 0, height: 10)], to: visible).isEmpty)
    }

    @Test("部分相交只留可见那段；超宽（不折行的文字容器）被截到可见区")
    func clipsToVisible() {
        let visible = NSRect(x: 0, y: 0, width: 100, height: 20)
        #expect(CursorRects.clipped([NSRect(x: 80, y: 0, width: 50, height: 10)], to: visible) == [NSRect(x: 80, y: 0, width: 20, height: 10)])
        #expect(CursorRects.clipped(NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: 10), to: visible) == NSRect(x: 0, y: 0, width: 100, height: 10))
    }
}
