import AppKit
import SwiftUI
import UDesignKit

/// 多行纯文本输入（提交说明），铺满给它的空间，内容多了自己滚。
///
/// 不用 SwiftUI `TextEditor`：它底下同样是 `NSTextView`，但每按一个键都要拿全文在 SwiftUI 与文本存储之间来回对一遍，
/// AI 写的、从 PR 拷来的几百行说明里打字就开始卡（数字见 `UICostSurveyTests`）。这里打字只写一次绑定，
/// 外面改了草稿（AI 生成、撤销提交填回说明、提交后清空）才动文本视图。
struct PlainTextEditor: NSViewRepresentable {
    @Binding var text: String
    var font: NSFont
    var textColor = NSColor(UD.text)
    var accessibilityLabel: String
    var accessibilityIdentifier: String

    func makeCoordinator() -> Coordinator { Coordinator(text: $text) }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = OverlayScrollView()
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.pinContentInsets(NSEdgeInsets())

        // TextKit 2：只排视口里的段落。
        let editor = NSTextView(usingTextLayoutManager: true)
        editor.isRichText = false
        editor.importsGraphics = false
        editor.allowsUndo = true
        editor.drawsBackground = false
        editor.textContainerInset = .zero
        editor.isVerticallyResizable = true
        editor.isHorizontallyResizable = false
        editor.autoresizingMask = [.width]
        editor.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        editor.textContainer?.widthTracksTextView = true
        editor.font = font
        editor.textColor = textColor
        editor.insertionPointColor = textColor
        editor.delegate = context.coordinator
        editor.setAccessibilityLabel(accessibilityLabel)
        editor.setAccessibilityIdentifier(accessibilityIdentifier)
        scrollView.documentView = editor
        context.coordinator.push(text, to: editor)
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let editor = scrollView.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        let isEnabled = context.environment.isEnabled
        if editor.isEditable != isEnabled { editor.isEditable = isEnabled }
        context.coordinator.push(text, to: editor)
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        /// 文本视图里现在是什么。和绑定比它（同一块存储时 O(1)），不和 `editor.string` 比：那是桥接串，每次都要逐字走。
        private var synced = ""

        init(text: Binding<String>) { self.text = text }

        func push(_ new: String, to editor: NSTextView) {
            guard new != synced else { return }
            synced = new
            let caretWasAtEnd = NSMaxRange(editor.selectedRange()) >= (editor.string as NSString).length
            let caret = editor.selectedRange().location
            editor.string = new
            // 草稿整个换了（别的仓库的、提交后清空）：旧的撤销记录对不上新文字，也不该撤回上一份草稿。
            editor.breakUndoCoalescing()
            if let storage = editor.textStorage { editor.undoManager?.removeAllActions(withTarget: storage) }
            let end = (new as NSString).length
            editor.setSelectedRange(NSRange(location: caretWasAtEnd ? end : min(caret, end), length: 0))
        }

        func textDidChange(_ notification: Notification) {
            guard let editor = notification.object as? NSTextView else { return }
            synced = editor.string
            text.wrappedValue = synced
        }
    }
}
