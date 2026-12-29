import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 配置页：本地 git config（`<公共 git 目录>/config`）的表单 | 文本。两边改的是同一份草稿：表单的修改即时
/// （去抖）由 git 写进右侧草稿，工具栏的「撤销修改 / 保存」管整份草稿。保存前用 git 校验，不合法不写。
struct ConfigEditorView: View {
    let repository: RepositoryModel

    private var editor: ConfigEditorModel { repository.configEditor }

    var body: some View {
        VStack(spacing: 0) {
            AppKitPane { ConfigToolbar(repository: repository) }
                .id(ObjectIdentifier(repository))
                .frame(height: 44)
            UDPaneDivider(.horizontal)
            if let message = editor.loadError {
                AppKitPane {
                    PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: message, titleColor: UDNSColor.danger,
                                    button: UDButtonView(String(localized: "重新载入"), style: .secondary, height: 28) {
                                        editor.load(layout: repository.layout, client: repository.client, force: true)
                                    })
                }
                .id(message)
            } else if !editor.hasLoaded {
                AppKitPane { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
            } else {
                HStack(spacing: 0) {
                    AppKitPane { ConfigFormView(repository: repository) }
                        .id(ObjectIdentifier(repository))
                        .resizablePane(.configForm)
                    ConfigTextColumn(editor: editor)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
    }
}

/// 标题、文件路径、草稿状态，右边「重新载入 / 丢弃修改 / 保存」。
private final class ConfigToolbar: NSView {
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        super.init(frame: .zero)
        let editor = repository.configEditor
        let path = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingHead, yieldsWidth: true)
        path.isSelectable = true
        let status = ConfigStatusChip()
        let reload = UDButtonView(String(localized: "重新载入"), style: .ghost, height: 26) {
            editor.load(layout: repository.layout, client: repository.client, force: true)
        }
        reload.toolTip = String(localized: "丢弃草稿，重新读取磁盘上的文件")
        let revert = UDButtonView(String(localized: "丢弃修改"), style: .secondary, height: 26) { editor.revert() }
        revert.toolTip = String(localized: "将草稿和表单恢复为磁盘上的内容")
        let save = UDButtonView(String(localized: "保存"), height: 26)
        save.toolTip = String(localized: "校验通过后写入 .git/config（⌘S）")
        save.keyEquivalent = "s"
        save.keyEquivalentModifierMask = .command
        // 这一页切走后仍保活着：看不见时 ⌘S 不该存它。
        save.onPress = { [weak save] in if save?.isHiddenOrHasHiddenAncestor == false { repository.saveConfig() } }
        pin(UDDialogStack.row([UDLabel(String(localized: "配置"), style: .emphasis, lines: 1), path, status, UDDialogStack.spacer(), reload, revert, save], spacing: UD.Space.sm),
            vertical: 0, horizontal: UD.Space.lg)
        observation = UDObservation {
            path.text = editor.fileURL.map { RepositoryListItem.abbreviatingHome($0.path) } ?? ""
            path.toolTip = editor.fileURL?.path
            path.isHidden = editor.fileURL == nil
            var isInvalid = false
            if case .invalid = editor.validation { isInvalid = true }
            if editor.externallyModified {
                status.show(String(localized: "磁盘上的文件已被外部修改"), .warning)
            } else if isInvalid {
                status.show(editor.errorLine.map { String(localized: "第 \($0) 行有语法错误") } ?? String(localized: "有语法错误"), .error)
            } else {
                status.show(editor.hasUnsavedChanges ? String(localized: "有未保存的修改") : nil, .unsaved)
            }
            revert.isEnabled = editor.hasUnsavedChanges
            save.isEnabled = editor.hasUnsavedChanges && !repository.isBusy && !isInvalid
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 草稿的状态：未保存（带小圆点）、被外部修改、有语法错误。没有要说的不占位置。
private final class ConfigStatusChip: NSView {
    enum Kind {
        case unsaved, warning, error

        @MainActor var tint: NSColor {
            switch self {
            case .unsaved: UDNSColor.accentInk
            case .warning: UDNSColor.caution
            case .error: UDNSColor.danger
            }
        }
    }

    private var kind = Kind.unsaved
    private let label = UDLabel(style: UDTextStyle(size: 11, line: 15, weight: .medium), lines: 1, yieldsWidth: true)
    private let dot = UDSymbolView("circle.fill", size: 6)
    private var accent: UDObservation?

    init() {
        super.init(frame: .zero)
        pin(UDDialogStack.row([dot, label], spacing: 5), vertical: 0, horizontal: 7)
        heightAnchor.constraint(equalToConstant: 20).isActive = true
        accent = UDObservation { [weak self] in self?.recolor() }
        isHidden = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ text: String?, _ kind: Kind) {
        isHidden = text == nil
        guard let text else { return }
        self.kind = kind
        label.text = text
        dot.isHidden = kind != .unsaved
        label.cell?.setAccessibilityIdentifier(kind == .unsaved ? "config-unsaved" : "config-status")
        recolor()
    }

    private func recolor() {
        label.color = kind.tint
        dot.color = UDNSColor.accentInk
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        (kind == .unsaved ? UDNSColor.accentTint : UDNSColor.uw04).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 5, yRadius: 5).fill()
    }
}

// MARK: - 文本

private struct ConfigTextColumn: View {
    let editor: ConfigEditorModel

    @State private var reveal: ConfigTextEditor.Reveal?

    var body: some View {
        VStack(alignment: .leading, spacing: UD.Space.sm) {
            ConfigTextEditor(text: Bindable(editor).text,
                             errorLine: editor.errorLine, reveal: reveal, accessibilityIdentifier: "config-text")
                .udWell()
            AppKitBlock {
                ConfigTextFooter(editor: editor) { reveal = ConfigTextEditor.Reveal(line: $0, serial: (reveal?.serial ?? 0) + 1) }
            }
            .id(ObjectIdentifier(editor))
        }
        .padding(UD.Space.md)
    }
}

/// 文本下面：校验错误（带「跳转到第 N 行」），没有错误时说明保存前会先校验。
private final class ConfigTextFooter: BlockView {
    private var observation: UDObservation?

    init(editor: ConfigEditorModel, onReveal: @escaping (Int) -> Void) {
        super.init(frame: .zero)
        let hint = UDLabel(String(localized: "保存前先写入临时文件并用 git config --list 校验，通过后才原子覆盖；校验失败时原文件保持不变。"), style: .label, color: UDNSColor.text4)
        let message = UDLabel(style: .metric, color: UDNSColor.danger, yieldsWidth: true)
        message.isSelectable = true
        message.setContentHuggingPriority(.init(1), for: .horizontal)
        message.cell?.setAccessibilityIdentifier("config-validation-error")
        let jump = UDButtonView("", style: .link) { if let line = editor.errorLine { onReveal(line) } }
        let error = UDDialogStack.row([message, jump], spacing: UD.Space.sm)
        error.alignment = .top
        pin(UDDialogStack.group([hint, error], spacing: 0))
        observation = UDObservation { [weak self] in
            var text: String?
            if case .invalid(let message) = editor.validation { text = message }
            hint.isHidden = text != nil
            error.isHidden = text == nil
            message.text = text ?? ""
            jump.isHidden = editor.errorLine == nil
            jump.title = editor.errorLine.map { String(localized: "跳转到第 \($0) 行") } ?? ""
            self?.heightChanged()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

// MARK: - 表单

/// 表单：user.name / user.email、remote 列表。修改即时（去抖）由 git 写进右侧草稿，没有单独的「应用」一步。
private final class ConfigFormView: NSView {
    private static let nameWidth: CGFloat = 86
    private static let columnSpacing: CGFloat = 6

    private let repository: RepositoryModel
    private let remotes = UDDialogStack.group([], spacing: UD.Space.md)
    private var rows: [UUID: RemoteRow] = [:]
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        self.repository = repository
        let editor = repository.configEditor
        super.init(frame: .zero)
        let name = IdentityField(String(localized: "姓名（user.name）"), key: "user.name") { value in editor.updateForm { $0.name = value } }
        let email = IdentityField(String(localized: "邮箱（user.email）"), key: "user.email") { value in editor.updateForm { $0.email = value } }

        let addRemote = {
            editor.updateForm { form in
                form.remotes.append(ConfigFormRemote(originalName: nil, name: form.remotes.isEmpty ? "origin" : "", url: ""))
            }
        }
        let addFirst = UDDialogStack.row([UDButtonView(String(localized: "添加远端"), style: .ghost, systemImage: "plus", height: 26, onPress: addRemote), UDDialogStack.spacer()], spacing: 0)
        // 列标题行：右端的「+」与每行的复制 / 删除按钮同一列。
        let nameTitle = UDLabel(String(localized: "名称"), style: .label, color: UDNSColor.text3, lines: 1)
        nameTitle.widthAnchor.constraint(equalToConstant: Self.nameWidth).isActive = true
        let add = UDIconButtonView(systemImage: "plus", side: 24, accessibilityName: String(localized: "添加远端"), onPress: addRemote)
        add.toolTip = String(localized: "添加远端")
        let columns = UDDialogStack.row([nameTitle, UDLabel("URL", style: .label, color: UDNSColor.text3, lines: 1), UDDialogStack.spacer(), add], spacing: Self.columnSpacing)

        let error = UDLabel(style: UDTextStyle(size: 11.5, line: 17), color: UDNSColor.danger)
        error.isSelectable = true
        error.cell?.setAccessibilityIdentifier("config-form-error")
        let column = UDDialogStack.group([
            Self.group(String(localized: "提交身份"), [name, email], footer: String(localized: "仅对此仓库生效。留空则使用右上角灰字所示的全局配置。")),
            Self.group(String(localized: "远端"), [addFirst, columns, remotes], footer: String(localized: "重命名、修改 URL、删除都会同步写入草稿；新远端需填写名称和 URL 后才写入。")),
            error,
            Self.footnote(String(localized: "表单的修改由 git 即时写入右侧草稿（转义和节的位置遵循 git 的规则）；点击工具栏的「保存」才写入 .git/config，「丢弃修改」放弃全部改动、恢复为磁盘上的内容。")),
        ], spacing: UDSettingsMetrics.groupSpacing)
        pin(ScrollPageView(column, inset: UD.Space.lg))

        observation = UDObservation { [weak self] in
            let form = editor.form
            name.show(form.name, inherited: editor.inherited["user.name"])
            email.show(form.email, inherited: editor.inherited["user.email"])
            addFirst.isHidden = !form.remotes.isEmpty
            columns.isHidden = form.remotes.isEmpty
            self?.remotes.isHidden = form.remotes.isEmpty
            self?.showRemotes(form.remotes)
            error.text = editor.formError ?? ""
            error.isHidden = editor.formError == nil
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 行按 id 复用：正在打字的那一行不重建，光标不丢。
    private func showRemotes(_ values: [ConfigFormRemote]) {
        if remotes.arrangedSubviews.compactMap({ ($0 as? RemoteRow)?.id }) != values.map(\.id) {
            let old = rows
            rows = [:]
            for row in old.values where !values.contains(where: { $0.id == row.id }) { row.removeFromSuperview() }
            for (index, remote) in values.enumerated() {
                let isNew = old[remote.id] == nil
                let row = old[remote.id] ?? RemoteRow(remote.id, repository: repository, nameWidth: Self.nameWidth, spacing: Self.columnSpacing)
                rows[remote.id] = row
                remotes.insertArrangedSubview(row, at: index)
                if isNew { row.widthAnchor.constraint(equalTo: remotes.widthAnchor).isActive = true }
            }
        }
        for remote in values { rows[remote.id]?.show(remote) }
    }

    /// 表单分组：标题、内容、脚注的排版同设置页，但不套卡——左栏本身就是一张卡里的一栏。
    private static func group(_ title: String, _ content: [NSView], footer: String) -> NSView {
        let heading = UDLabel(title, style: UDTextStyle(size: 13, line: 18, weight: .medium), lines: 1)
        heading.markAsHeading()
        return UDDialogStack.group([heading, UDDialogStack.group(content, spacing: UD.Space.md), footnote(footer)], spacing: UD.Space.sm)
    }

    private static func footnote(_ text: String) -> UDLabel { UDLabel(text, style: .label, color: UDNSColor.text3) }

    /// 身份输入框：标签行右侧灰字写出全局配置里生效的值，占位里也是它——不填就用这个。
    private final class IdentityField: NSView {
        private let inherited = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        private let field: UDTextFieldView

        init(_ label: String, key: String, onChange: @escaping (String) -> Void) {
            field = UDTextFieldView(onChange: onChange)
            super.init(frame: .zero)
            field.setAccessibilityLabel(label)
            inherited.cell?.setAccessibilityIdentifier("config-inherited:\(key)")
            pin(UDDialogStack.group([
                UDDialogStack.row([UDLabel(label, style: .label, color: UDNSColor.text3, lines: 1), UDDialogStack.spacer(), inherited], spacing: UD.Space.sm), field,
            ], spacing: 6))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func show(_ text: String, inherited value: String?) {
            if field.text != text { field.text = text }
            field.placeholder = value.map { String(localized: "\($0)（全局配置）") } ?? String(localized: "未设置（全局配置中也没有）")
            inherited.text = value.map { String(localized: "全局：\($0)") } ?? String(localized: "全局：未设置")
        }
    }

    /// 一个远端：名称、URL、复制、删除。
    private final class RemoteRow: NSView {
        let id: UUID
        private let name: UDTextFieldView
        private let url: UDTextFieldView
        private let copy: UDIconButtonView
        private let remove: UDIconButtonView

        init(_ id: UUID, repository: RepositoryModel, nameWidth: CGFloat, spacing: CGFloat) {
            self.id = id
            let editor = repository.configEditor
            func update(_ keyPath: WritableKeyPath<ConfigFormRemote, String>, _ value: String) {
                editor.updateForm { form in
                    guard let index = form.remotes.firstIndex(where: { $0.id == id }) else { return }
                    form.remotes[index][keyPath: keyPath] = value
                }
            }
            name = UDTextFieldView(placeholder: String(localized: "名称"), monospaced: true) { update(\.name, $0) }
            url = UDTextFieldView(placeholder: "URL", monospaced: true) { update(\.url, $0) }
            copy = UDIconButtonView(systemImage: "doc.on.doc", side: 24) {
                guard let value = editor.form.remotes.first(where: { $0.id == id })?.url else { return }
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(value, forType: .string)
                repository.onNotice?(String(localized: "已复制远端 URL"), .success)
            }
            copy.toolTip = String(localized: "复制 URL")
            remove = UDIconButtonView(systemImage: "minus.circle", side: 24, style: .danger) { editor.updateForm { $0.remotes.removeAll { $0.id == id } } }
            remove.toolTip = String(localized: "删除此远端")
            super.init(frame: .zero)
            name.widthAnchor.constraint(equalToConstant: nameWidth).isActive = true
            url.setContentHuggingPriority(.init(1), for: .horizontal)
            pin(UDDialogStack.row([name, url, copy, remove], spacing: spacing))
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        func show(_ remote: ConfigFormRemote) {
            if name.text != remote.name { name.text = remote.name }
            if url.text != remote.url { url.text = remote.url }
            url.toolTip = remote.url
            copy.isEnabled = !remote.url.isEmpty
            copy.accessibilityName = String(localized: "复制远端 \(remote.name) 的 URL")
            remove.accessibilityName = String(localized: "删除远端 \(remote.name)")
        }
    }
}
