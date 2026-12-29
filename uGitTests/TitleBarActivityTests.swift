import AppKit
import SwiftUI
import Testing
@testable import uGit

/// 标题栏文字失焦变灰：打开标题栏的下拉（本窗口的子窗口成为 key）不算失焦；别的窗口成为 key、app 退到后台才算。
@MainActor
@Suite("标题栏前台状态")
struct TitleBarActivityTests {
    private func makeWindow() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 200, height: 100),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        return window
    }

    @Test("本窗口的下拉面板（子窗口，含多层）成为 key：仍在前台")
    func childPanelKeepsWindowActive() {
        let window = makeWindow()
        let panel = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        let nested = NSPanel(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
        window.addChildWindow(panel, ordered: .above)
        panel.addChildWindow(nested, ordered: .above)
        defer { panel.removeChildWindow(nested); window.removeChildWindow(panel) }

        #expect(WindowActivityReader.isActive(window, keyWindow: window, appIsActive: true))
        #expect(WindowActivityReader.isActive(window, keyWindow: panel, appIsActive: true))
        #expect(WindowActivityReader.isActive(window, keyWindow: nested, appIsActive: true))
    }

    @Test("别的窗口成为 key，或 app 退到后台：变灰")
    func otherWindowOrBackgroundIsInactive() {
        let window = makeWindow()
        let other = makeWindow()
        #expect(!WindowActivityReader.isActive(window, keyWindow: other, appIsActive: true))
        #expect(!WindowActivityReader.isActive(window, keyWindow: nil, appIsActive: true))
        #expect(!WindowActivityReader.isActive(window, keyWindow: window, appIsActive: false))
    }
}
