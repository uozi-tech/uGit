import AppKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// 「?」说明按钮：是可按的按钮，按下弹出说明浮层，再按收起（以前是只挂 `.help` 的静态图标，点了没反应）。
    @Suite("说明按钮")
    struct HelpButtonUI {
        @Test("按下弹出说明浮层，再按收起")
        func togglesPanel() async throws {
            let view = HStack { HelpButton(title: "仓库下拉里的工作树", message: "说明正文：隐藏或挂在主仓库下。") }
                .frame(width: 320, height: 120)
            let window = await UIProbe.mount(view, size: NSSize(width: 320, height: 120))
            defer { UIProbe.close(window) }

            let button = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "仓库下拉里的工作树" })
            #expect((window.childWindows ?? []).isEmpty)
            #expect(button.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            let panel = try #require(window.childWindows?.first?.contentView)
            #expect(await UIProbe.waitUntil {
                UIProbe.nodes(in: panel).contains { $0.label.contains("说明正文") }
            })
            #expect(button.press())
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty }, "再按收起")
        }
    }
}
