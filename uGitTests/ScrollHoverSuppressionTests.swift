import AppKit
import Testing
@testable import uGit

@Suite("AppKit 表格的滚动悬停门控")
@MainActor
struct ScrollHoverSuppressionTests {
    /// 等条件成立（最多 10 秒，同 UIProbe），不用固定 sleep：整套并行时主线程可能被别的套件占住好几秒。
    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition(), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test("连续滚动只触发一次开始；停下后补发一次")
    func beginOnceSettleOnce() async throws {
        let gate = ScrollHoverSuppression()
        var begins = 0
        var settles = 0
        gate.onBegin = { begins += 1 }
        gate.onSettle = { settles += 1 }
        gate.noteScroll()
        gate.noteScroll()
        gate.noteScroll()
        #expect(gate.isScrolling)
        #expect(begins == 1)
        #expect(settles == 0)
        try await waitUntil { !gate.isScrolling }
        #expect(!gate.isScrolling)
        #expect(begins == 1)
        #expect(settles == 1)
    }

    @Test("clip view 的 bounds 变化（滚轮、惯性、拖滚动条都经过这里）就算滚动")
    func boundsChangeCountsAsScroll() async throws {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 200, height: 100))
        scrollView.documentView = NSView(frame: NSRect(x: 0, y: 0, width: 200, height: 1000))
        let gate = ScrollHoverSuppression()
        var begins = 0
        gate.onBegin = { begins += 1 }
        gate.attach(to: scrollView)
        gate.attach(to: scrollView) // 重复挂不重复监听
        scrollView.contentView.scroll(to: NSPoint(x: 0, y: 300))
        #expect(gate.isScrolling)
        #expect(begins == 1)
        try await waitUntil { !gate.isScrolling }
        #expect(!gate.isScrolling)
    }
}
