import AppKit
import SwiftUI

/// 读本窗口当前的第一响应者：切页后把焦点交给主列表之前，先确认用户没在某个文本框里打字
/// （ux-lessons U13 / G1：切页后焦点给主列表，但不抢正在编辑的文本框）。
final class WindowFocusProbe {
    fileprivate weak var view: NSView?

    var window: NSWindow? { view?.window }

    /// 有文本框 / 文本视图正在编辑（字段编辑器或 `NSTextView` 是第一响应者）。
    var isEditingText: Bool { window?.firstResponder is NSText }
}

/// 把 `WindowFocusProbe` 接进视图树（挂在 `.background` 里，不占位、不接收事件）。
struct WindowFocusProbeView: NSViewRepresentable {
    let probe: WindowFocusProbe

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        probe.view = view
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        probe.view = view
    }
}
