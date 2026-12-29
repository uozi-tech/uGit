import AppKit
import GitKit
import HostingKit
import SwiftUI
import UDesignKit

/// 克隆弹窗里的一个来源 tab。
///
/// 「URL」（`URLCloneSourceTab`）与 GitHub / Gitea 仓库选择器（`HostedCloneSourceTab`）。tab 的视图里
/// 选中仓库后调用 `model.choose(url:suggestedName:)`，目标位置、克隆按钮、进度与凭据由弹窗统一处理。
protocol CloneSourceTab {
    var id: String { get }
    var title: String { get }
    var systemImage: String { get }
    @MainActor func makeView(model: CloneModel, hosting: HostingServices?) -> NSView
}

enum CloneSourceTabs {
    /// 弹窗里的 tab，按顺序显示。
    @MainActor static var all: [any CloneSourceTab] = [URLCloneSourceTab(), HostedCloneSourceTab.gitHub, HostedCloneSourceTab.gitea]
}

/// 「URL」tab：直接填仓库地址。
struct URLCloneSourceTab: CloneSourceTab {
    static let identifier = "url"
    var id: String { Self.identifier }
    var title: String { String(localized: "URL") }
    var systemImage: String { "link" }

    func makeView(model: CloneModel, hosting: HostingServices?) -> NSView {
        let field = UDTextFieldView(label: String(localized: "仓库地址"),
                                    placeholder: String(localized: "https://git.example.com/org/repo.git 或 git@host:org/repo.git"),
                                    text: model.url, monospaced: true) { model.url = $0 }
        field.focus()
        return field
    }
}

/// 克隆弹窗：tab（来源）+ 目标位置 + 进度。完成后加入仓库列表并打开。
struct CloneSheet: View {
    let window: WindowModel
    let model: CloneModel
    /// 可选：部分界面测试不注入托管服务。
    @Environment(HostingServices.self) private var hosting: HostingServices?

    var body: some View {
        let dismiss = { if !model.isCloning { window.clone = nil } }
        AppKitModal(id: ObjectIdentifier(model), width: 520, onDismiss: dismiss) {
            CloneDialog.content(model: model, hosting: hosting, onDismiss: dismiss) { url in
                Task { await window.finishClone(at: url) }
            }
        }
    }
}

enum CloneDialog {
    static func content(model: CloneModel, hosting: HostingServices?, onDismiss: @escaping () -> Void,
                        onFinish: @escaping (URL) -> Void) -> DialogFormView {
        let tabs = CloneSourceTabs.all
        let picker = UDSegmentedView(selection: model.selectedTab, options: tabs.map { ($0.id, $0.title) }) { model.selectedTab = $0 }
        let source = CloneSourceContainer(model: model, hosting: hosting, tabs: tabs)
        let destination = CloneDestinationView(model: model)
        let progress = CloneProgressView(model: model)
        let problem = UDLabel(style: .note, color: UDNSColor.caution, yieldsWidth: true)
        return DialogFormView(
            title: String(localized: "克隆仓库"), confirmTitle: String(localized: "克隆"),
            rows: (tabs.count > 1 ? [UDDialogStack.row([picker, UDDialogStack.spacer()], spacing: 0)] : []) + [source, destination, progress],
            footerLeading: problem, onCancel: { if model.isCloning { model.cancel() } else { onDismiss() } }
        ) { dialog in
            let message = model.validationMessage
            picker.selection = model.selectedTab
            problem.text = model.url.isEmpty || model.isCloning ? "" : message ?? ""
            dialog.isBusy = model.isCloning
            dialog.canCancel = true
            dialog.cancelTitle = model.isCloning ? String(localized: "停止") : String(localized: "取消")
            dialog.confirmTitle = model.isCloning ? String(localized: "正在克隆…") : String(localized: "克隆")
            dialog.canConfirm = message == nil
        } onConfirm: { model.start(onSuccess: onFinish) }
    }
}

/// 当前来源 tab 的内容；换 tab 时换掉。
private final class CloneSourceContainer: NSView {
    private let model: CloneModel
    private let hosting: HostingServices?
    private let tabs: [any CloneSourceTab]
    private var shownID: String?
    private var observation: UDObservation?

    init(model: CloneModel, hosting: HostingServices?, tabs: [any CloneSourceTab]) {
        self.model = model
        self.hosting = hosting
        self.tabs = tabs
        super.init(frame: .zero)
        observation = UDObservation { [weak self] in self?.show(model.selectedTab) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func show(_ id: String) {
        guard let tab = tabs.first(where: { $0.id == id }) ?? tabs.first, tab.id != shownID else { return }
        shownID = tab.id
        subviews.forEach { $0.removeFromSuperview() }
        pin(tab.makeView(model: model, hosting: hosting))
    }
}

/// 「保存到」：上级目录 + 文件夹名 + 「选择…」。
private final class CloneDestinationView: NSView {
    private let model: CloneModel
    private let parent = UDLabel(style: .code, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingHead)
    private let folder: UDTextFieldView
    private var observation: UDObservation?

    init(model: CloneModel) {
        self.model = model
        folder = UDTextFieldView(placeholder: String(localized: "文件夹名"), monospaced: true) {
            model.folderName = $0
            model.folderNameEdited = true
        }
        super.init(frame: .zero)
        folder.setAccessibilityLabel(String(localized: "文件夹名"))
        folder.trailingButton = UDButtonView(String(localized: "选择…"), style: .secondary, height: 34) { [weak self] in self?.chooseParent() }
        // 路径贴着内容、不够宽时从头截断；余下的宽度归输入框。
        parent.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        parent.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        folder.widthAnchor.constraint(greaterThanOrEqualToConstant: 190).isActive = true
        pin(UDDialogStack.group([
            UDLabel(String(localized: "保存到"), style: .label, color: UDNSColor.text3),
            UDDialogStack.row([parent, folder], spacing: UD.Space.sm),
        ]))
        observation = UDObservation { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func render() {
        let path = RepositoryListItem.abbreviatingHome(model.parentDirectory.path) + "/"
        parent.text = path
        parent.toolTip = path
        folder.text = model.folderName
        folder.isEnabled = !model.isCloning
        folder.trailingButton?.isEnabled = !model.isCloning
    }

    private func chooseParent() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = model.parentDirectory
        panel.prompt = String(localized: "选择")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        model.parentDirectory = url
    }
}

/// 克隆进度，或失败原因与 git 的原始输出；还没开始时不占位。
private final class CloneProgressView: NSView {
    private let model: CloneModel
    private let bar = UDLinearBarView()
    private let waiting = UDIndeterminateBarView()
    private let label = UDLabel(style: .note)
    private let output = TerminalOutputView(maxHeight: 140)
    private var observation: UDObservation?

    init(model: CloneModel) {
        self.model = model
        super.init(frame: .zero)
        label.isSelectable = true
        pin(UDDialogStack.group([bar, waiting, label, output]))
        observation = UDObservation { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func render() {
        var progress: GitProgress?
        var detail: String?
        switch model.phase {
        case .editing:
            isHidden = true
            return
        case .cloning(let value):
            progress = value
            label.text = value.map(Self.text) ?? String(localized: "正在连接…")
            label.color = UDNSColor.text3
        case .failed(let message, let output):
            detail = output.flatMap { $0.isEmpty || $0 == message ? nil : $0 }
            label.text = message
            label.color = UDNSColor.danger
        }
        isHidden = false
        bar.progress = progress?.fraction ?? 0
        bar.isHidden = progress == nil
        waiting.isHidden = !model.isCloning || progress != nil
        // 进度每秒变好几次：限一行，免得弹窗跟着忽高忽低。
        label.maximumNumberOfLines = model.isCloning ? 1 : 0
        output.text = detail ?? ""
        output.isHidden = detail == nil
    }

    private static func text(_ progress: GitProgress) -> String {
        var text = ActivityPhaseNames.name(progress.line.phase)
        if let percent = progress.line.percent { text += " \(percent)%" }
        if !progress.line.detail.isEmpty { text += " · " + progress.line.detail }
        return text
    }
}
