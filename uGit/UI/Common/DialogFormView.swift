import AppKit
import SwiftUI
import UDesignKit

/// 常规对话框的内容（AppKit）：标题、说明、若干行、右下「取消 / 确认」。确认挂回车，禁用时回车不提交。
///
/// 临时输入直接放在控件里，不另存一份状态。`update` 负责按控件和模型的当前值刷新校验、按钮和文案：
/// 建好后跑一次，读到的模型变了自动重跑，控件的 `onChange` 里调 `refresh()` 再跑。
///
/// ```swift
/// let name = UDTextFieldView(placeholder: "分支名")
/// let dialog = DialogFormView(title: "新建分支", confirmTitle: "创建", rows: [name], onCancel: close) { dialog in
///     name.errorMessage = problem(name.text)
///     dialog.canConfirm = !name.text.isEmpty && name.errorMessage == nil
/// } onConfirm: { create(name.text) }
/// ```
///
/// `UDTextFieldView` / `UDTextAreaView` / `UDCheckboxView` 没设 `onChange` 时自动接上 `refresh()`。
final class DialogFormView: NSView {
    var title: String { didSet { titleLabel.text = title } }
    var message: String? {
        didSet {
            messageLabel.text = message ?? ""
            messageLabel.isHidden = message == nil
        }
    }
    var confirmTitle: String { didSet { confirmButton.title = confirmTitle } }
    var cancelTitle: String {
        get { cancelButton.title }
        set { cancelButton.title = newValue }
    }
    var canConfirm = true { didSet { syncButtons() } }
    /// 提交中：确认按钮转圈，两个按钮都不能点。提交中还能停的弹窗另把 `canCancel` 设回 `true`。
    var isBusy = false {
        didSet {
            canCancel = !isBusy
            syncButtons()
        }
    }
    var canCancel = true { didSet { syncButtons() } }

    let confirmButton: UDButtonView
    private let cancelButton: UDButtonView
    private let titleLabel: UDLabel
    private let messageLabel = UDLabel(style: .note, color: UDNSColor.text2)
    private let update: (DialogFormView) -> Void
    private var observation: UDObservation?

    init(title: String, message: String? = nil, confirmTitle: String, confirmStyle: UDButtonView.Style = .primary, rows: [NSView],
         footerLeading: NSView? = nil, onCancel: @escaping () -> Void, update: @escaping (DialogFormView) -> Void = { _ in }, onConfirm: @escaping () -> Void) {
        self.title = title
        self.message = message
        self.confirmTitle = confirmTitle
        self.update = update
        titleLabel = UDLabel(title, style: UDDialogStack.titleStyle)
        confirmButton = UDButtonView(confirmTitle, style: confirmStyle, onPress: onConfirm)
        cancelButton = UDButtonView(String(localized: "取消"), style: .secondary, onPress: onCancel)
        super.init(frame: .zero)
        messageLabel.text = message ?? ""
        messageLabel.isHidden = message == nil
        confirmButton.keyEquivalent = "\r"
        // 左下角放按钮时补一段空白，按钮保持自己的宽度。
        let leading = footerLeading is UDNativeButton ? [footerLeading, UDDialogStack.spacer()].compactMap(\.self) : [footerLeading ?? UDDialogStack.spacer()]
        pin(UDDialogStack(rows: [titleLabel, messageLabel] + rows,
                          footer: UDDialogStack.row(leading + [cancelButton, confirmButton], spacing: UD.Space.sm)))

        for row in rows { connect(row) }
        UDKeyLoop.connect((rows + leading).flatMap(Self.keyViews) + [cancelButton, confirmButton])
        observation = UDObservation { [weak self] in
            guard let self else { return }
            self.update(self)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refresh() { update(self) }

    private func syncButtons() {
        cancelButton.isEnabled = canCancel
        confirmButton.isLoading = isBusy
        confirmButton.isEnabled = canConfirm && !isBusy
    }

    private func connect(_ view: NSView) {
        switch view {
        case let field as UDTextFieldView: if field.onChange == nil { field.onChange = { [weak self] _ in self?.refresh() } }
        case let area as UDTextAreaView: if area.onChange == nil { area.onChange = { [weak self] _ in self?.refresh() } }
        case let box as UDCheckboxView: if box.onChange == nil { box.onChange = { [weak self] _ in self?.refresh() } }
        default: view.subviews.forEach(connect)
        }
    }

    /// 能用 Tab 走到的控件，按排列顺序。
    private static func keyViews(in view: NSView) -> [NSView] {
        if view is UDInputView || view is UDNativeButton { return [view] }
        return view.subviews.flatMap(keyViews)
    }

    /// 勾选框一行：抱紧文字，不占满整行（点空白处不会切换）。
    static func row(_ checkbox: UDCheckboxView) -> NSView { UDDialogStack.row([checkbox, UDDialogStack.spacer()]) }
}

/// 弹窗里还是 SwiftUI 的列表（`NativeList`，底下本来就是 `NSTableView`）：高度由外面定，不参与量尺寸。
final class HostedListView: NSView {
    private let ideal: NSLayoutConstraint
    private let minimum: NSLayoutConstraint

    var contentHeight: CGFloat {
        get { ideal.constant }
        set {
            guard ideal.constant != newValue else { return }
            ideal.constant = newValue
            minimum.constant = min(newValue, 80)
        }
    }

    /// 弹窗放不下时先压矮它，不低于 80。
    init(height: CGFloat, _ content: some View) {
        let host = NSHostingView(rootView: content.frame(maxWidth: .infinity, maxHeight: .infinity))
        host.sizingOptions = []
        ideal = host.heightAnchor.constraint(equalToConstant: height)
        ideal.priority = .init(480)
        minimum = host.heightAnchor.constraint(greaterThanOrEqualToConstant: min(height, 80))
        super.init(frame: .zero)
        pin(host)
        NSLayoutConstraint.activate([ideal, minimum])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 弹窗里还是 SwiftUI 的几行（选标签、负责人）：宽度跟弹窗，高度贴内容。
final class HostedFieldsView: NSView {
    init(_ content: some View) {
        let host = NSHostingView(rootView: content.frame(maxWidth: .infinity, alignment: .leading))
        host.sizingOptions = .intrinsicContentSize
        host.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        host.setContentHuggingPriority(.init(1), for: .horizontal)
        super.init(frame: .zero)
        pin(host)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 行尾还是 SwiftUI 的单个控件：按自己的大小排，窄了让它自己截断。
final class HostedControlView: NSView {
    init(_ content: some View) {
        let host = NSHostingView(rootView: content)
        host.sizingOptions = .intrinsicContentSize
        host.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        host.setContentCompressionResistancePriority(.init(490), for: .horizontal)
        super.init(frame: .zero)
        pin(host)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 界面自己的临时状态（列表勾选、当前选中），给 AppKit 和里面的 SwiftUI 列表一起观察。
@Observable
final class DialogState<Value> {
    var value: Value
    init(_ value: Value) { self.value = value }
}

/// 弹窗里的一次提交：进行中、失败原因。失败时弹窗和输入都留着。
struct DialogSubmission {
    var isRunning = false
    var error: String?
}

extension DialogState where Value == DialogSubmission {
    /// 已经在提交时忽略。
    func run(_ work: @escaping () async throws -> Void, onSuccess: @escaping () -> Void) {
        guard !value.isRunning else { return }
        value = DialogSubmission(isRunning: true)
        Task {
            do {
                try await work()
                onSuccess()
                value = DialogSubmission()
            } catch {
                value = DialogSubmission(error: HostingErrorPresentation.message(for: error))
            }
        }
    }
}

/// 一行状态：可选小转子或对错符号 + 可选中的文字。
final class DialogStatusLine: NSView {
    private let spinner = NSProgressIndicator()
    private let good = UDSymbolView("checkmark.circle.fill", size: 12, color: UDNSColor.success)
    private let bad = UDSymbolView("exclamationmark.triangle.fill", size: 12, color: UDNSColor.danger)
    private let label = UDLabel(style: .note, color: UDNSColor.text2, yieldsWidth: true)

    init() {
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .small
        spinner.isDisplayedWhenStopped = false
        label.isSelectable = true
        let row = UDDialogStack.row([spinner, good, bad, label], spacing: UD.Space.sm)
        row.alignment = .top
        pin(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// - Parameter succeeded: 给了就在前面放一个对 / 错符号。
    func show(_ text: String, busy: Bool = false, succeeded: Bool? = nil, color: NSColor = UDNSColor.text2) {
        good.isHidden = succeeded != true
        bad.isHidden = succeeded != false
        label.text = text
        label.color = color
        spinner.isHidden = !busy
        if busy { spinner.startAnimation(nil) } else { spinner.stopAnimation(nil) }
    }
}

/// 凹槽底（`udWell` 的 AppKit 版），内容贴满。
final class WellView: NSView {
    init(_ content: NSView) {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = UD.Layout.wellRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        pin(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(UD.termBg).setFill()
        bounds.fill()
    }
}
