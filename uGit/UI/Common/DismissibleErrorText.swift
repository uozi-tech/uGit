import SwiftUI

/// SwiftUI 里用的可关掉的错误说明（红字可选中复制，右边 ×）；AppKit 里直接用 `ErrorLineView`。
struct DismissibleErrorText: View {
    let text: String
    let onDismiss: () -> Void

    init(_ text: String, onDismiss: @escaping () -> Void) {
        self.text = text
        self.onDismiss = onDismiss
    }

    var body: some View {
        AppKitBlock(make: { ErrorBlock() }, update: {
            $0.line.onDismiss = onDismiss
            $0.line.text = text
        })
    }
}

private final class ErrorBlock: BlockView {
    let line = ErrorLineView()

    init() {
        super.init(frame: .zero)
        pin(line)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
