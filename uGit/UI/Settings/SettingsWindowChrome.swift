import AppKit
import SwiftUI

/// 设置窗口只留关闭按钮：最小化 / 缩放对一个定宽的偏好窗口没有意义（同系统设置的做法是灰掉，这里直接藏起来）。
/// 挂在 `SettingsRoot` 的背景里，进窗口时设一次；AppKit 不会再把隐藏的标题栏按钮显示回来。
struct SettingsWindowChrome: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { ProbeView(frame: .zero) }
    func updateNSView(_ nsView: NSView, context: Context) {}

    static func apply(to window: NSWindow) {
        for type in [NSWindow.ButtonType.miniaturizeButton, .zoomButton] {
            window.standardWindowButton(type)?.isHidden = true
        }
    }

    private final class ProbeView: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let window { SettingsWindowChrome.apply(to: window) }
        }
    }
}
