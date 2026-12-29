import AppKit
import SwiftUI

extension View {
    /// 双击这块区域时回调，**不影响单击**（U32）：不在手势链上加 `onTapGesture(count: 2)`——单击加双击写在同一条
    /// 手势链上，SwiftUI 要等满双击间隔才发单击（实测 395~630ms）。这里在背景放一个不参与命中测试的 NSView，
    /// 用本地事件监视器旁观 `mouseDown` 的 `clickCount`（照 uTerm `ClickSelectActivate`），事件原样放行。
    func onDoubleClick(perform action: @escaping () -> Void) -> some View {
        background(DoubleClickReader(action: action))
    }
}

extension EnvironmentValues {
    /// 窗口内弹窗（`UDModal` 等，画在页上面的同一个窗口里）正盖着这块内容。
    @Entry var modalCoversContent: Bool = false
}

private struct DoubleClickReader: NSViewRepresentable {
    let action: () -> Void
    /// 保活藏起来的页不响应（opacity 0 的页上，旁观的监视器照样能收到落在原位置的点击）。
    @Environment(\.appKitScreenHidden) private var screenHidden
    /// 窗口内弹窗盖着这页：弹窗和页在同一个窗口里，本地监视器照样收到落在弹窗上的双击。
    @Environment(\.modalCoversContent) private var modalCoversContent

    func makeNSView(context: Context) -> DoubleClickMonitorView {
        let view = DoubleClickMonitorView()
        view.action = action
        return view
    }

    func updateNSView(_ view: DoubleClickMonitorView, context: Context) {
        view.action = action
        view.applyScreenHidden(screenHidden)
        view.isBlocked = modalCoversContent
    }
}

final class DoubleClickMonitorView: NSView {
    var action: (() -> Void)?
    /// 窗口内弹窗盖着时为真：不响应。
    var isBlocked = false
    private var monitor: Any?

    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let monitor { NSEvent.removeMonitor(monitor) }
        monitor = nil
        guard window != nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .leftMouseDown) { [weak self] event in
            self?.observe(event)
            return event
        }
    }

    isolated deinit {
        if let monitor { NSEvent.removeMonitor(monitor) }
    }

    /// 单独拆出来便于测试：只认本窗口、落在自己范围内、第二下的点击。
    func observe(_ event: NSEvent) {
        guard event.clickCount == 2, !isBlocked, let window, event.window === window, !isHiddenOrHasHiddenAncestor else { return }
        let point = convert(event.locationInWindow, from: nil)
        guard bounds.contains(point) else { return }
        action?()
    }
}
