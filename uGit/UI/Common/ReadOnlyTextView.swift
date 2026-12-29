import AppKit
import SwiftUI

/// 只读、可选中的长文本（命令输出、展开的提交说明）：矮于 `maxHeight` 时贴内容高，超过就限高内滚。
///
/// 不用 `ScrollView { Text(…).textSelection(.enabled) }`：`Text` 要把全文排完才出首帧，两千行的钩子输出约 0.4 秒、
/// 两万行近 3 秒，全在主线程。这里是 TextKit 2 的 `NSTextView`，只排视口里的几行，高度也只量到上限为止。
struct ReadOnlyTextView: NSViewRepresentable {
    /// 内容的身份：变了才重建富文本（富文本本身逐字比较太贵）。
    var source: [String]
    var maxHeight: CGFloat
    var inset: CGFloat = 0
    var accessibilityLabel: String?
    let content: () -> NSAttributedString

    final class Coordinator {
        var source: [String]?
        var content = NSAttributedString()
        var measured: (width: CGFloat, maxHeight: CGFloat, height: CGFloat)?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> ReadOnlyTextScrollView {
        let view = ReadOnlyTextScrollView()
        update(view, context.coordinator)
        return view
    }

    func updateNSView(_ view: ReadOnlyTextScrollView, context: Context) { update(view, context.coordinator) }

    private func update(_ view: ReadOnlyTextScrollView, _ coordinator: Coordinator) {
        view.textView.textContainerInset = NSSize(width: inset, height: inset)
        view.textView.setAccessibilityLabel(accessibilityLabel)
        guard coordinator.source != source else { return }
        coordinator.source = source
        coordinator.content = content()
        coordinator.measured = nil
        view.textView.textStorage?.setAttributedString(coordinator.content)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: ReadOnlyTextScrollView, context: Context) -> CGSize? {
        let width = min(max(proposal.width ?? 300, 0), 10_000)
        let coordinator = context.coordinator
        if let measured = coordinator.measured, measured.width == width, measured.maxHeight == maxHeight {
            return CGSize(width: width, height: measured.height)
        }
        let height = Self.height(of: coordinator.content, width: width - inset * 2, cap: maxHeight - inset * 2) + inset * 2
        coordinator.measured = (width, maxHeight, height)
        return CGSize(width: width, height: height)
    }

    /// 按 `width` 折行后的高度，量到 `cap` 为止：只拿装得满 `cap` 的那一段去量，与全文多长无关。
    static func height(of content: NSAttributedString, width: CGFloat, cap: CGFloat) -> CGFloat {
        guard content.length > 0, width > 0 else { return 0 }
        // 一行最少 10pt 高、一个字最少 3pt 宽，再宽松一倍。
        let lines = Int(cap / 10) + 1
        let limit = min(content.length, lines * Int(width / 3 + 1))
        let sample = limit < content.length ? content.attributedSubstring(from: NSRange(location: 0, length: limit)) : content
        let rect = sample.boundingRect(with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin, .usesFontLeading])
        return min(ceil(rect.height), cap)
    }
}

final class ReadOnlyTextScrollView: NSScrollView {
    let textView = NSTextView(usingTextLayoutManager: true)

    init() {
        super.init(frame: .zero)
        drawsBackground = false
        borderType = .noBorder
        hasVerticalScroller = true
        autohidesScrollers = true
        scrollerStyle = .overlay
        textView.isEditable = false
        textView.isSelectable = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textView.textContainer?.widthTracksTextView = true
        textView.textContainer?.lineFragmentPadding = 0
        documentView = textView
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// 内容放得下时把滚轮交给外层。
    override func scrollWheel(with event: NSEvent) {
        if textView.frame.height <= contentView.bounds.height + 1 {
            nextResponder?.scrollWheel(with: event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}
