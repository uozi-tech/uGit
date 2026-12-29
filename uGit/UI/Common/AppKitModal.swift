import AppKit
import SwiftUI
import UDesignKit

/// 把 AppKit 弹窗（`UDModalView`）铺进还是 SwiftUI 的窗口外壳。
///
/// 弹窗自己铺满可用区域、自己居中和随窗口伸缩，SwiftUI 不参与量内容尺寸。`id` 变了就重建内容：
/// 内容只在建的时候取一次值，之后靠 `UDObservation` 跟着模型走。
struct AppKitModal<ID: Hashable>: View {
    let id: ID
    let width: CGFloat
    let onDismiss: () -> Void
    let content: () -> NSView

    var body: some View {
        Host(make: { UDModalView(content: content(), width: width, onDismiss: onDismiss) })
            .id(id)
    }
}

/// 确认弹窗（`UDModalView.confirm`）。同一处可能接连弹出文案相同、动作不同的确认时传 `id` 区分。
struct AppKitConfirmModal: View {
    var id: AnyHashable = 0
    let title: String
    let message: String
    let confirmTitle: String
    var width: CGFloat = 380
    let onCancel: () -> Void
    let onConfirm: () -> Void

    var body: some View {
        Host(make: {
            .confirm(title: title, message: message, confirmTitle: confirmTitle, cancelTitle: String(localized: "取消"),
                     width: width, onCancel: onCancel, onConfirm: onConfirm)
        })
        .id([id, title, message, confirmTitle] as [AnyHashable])
    }
}

private struct Host: NSViewRepresentable {
    let make: () -> UDModalView

    func makeNSView(context: Context) -> UDModalView { make() }
    func updateNSView(_ view: UDModalView, context: Context) {}

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: UDModalView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}
