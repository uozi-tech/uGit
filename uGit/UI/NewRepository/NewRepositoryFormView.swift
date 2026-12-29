import AppKit
import UDesignKit

/// 新建仓库弹窗的内容（AppKit）。
///
/// 界面由 `render()` 按模型整个对一遍，模型变了自动重跑（`UDObservation`）；用户操作只写模型，不直接改界面。
final class NewRepositoryFormView: NSView {
    private let model: NewRepositoryModel
    private let onCreate: () -> Void

    let nameField = UDTextFieldView(label: String(localized: "名称"), placeholder: String(localized: "仓库名（也是文件夹名）"))
    let descriptionField = UDTextFieldView(label: String(localized: "说明"), placeholder: String(localized: "可选，写入 README"))
    let branchField = UDTextFieldView(placeholder: "main", monospaced: true)
    let readmeCheckbox = UDCheckboxView(String(localized: "用 README 初始化"))
    let gitignorePicker = UDPickerView(selection: "", options: [("", String(localized: "无"))] + GitignoreTemplate.all.map { ($0.id, $0.name) },
                                       accessibilityName: ".gitignore")
    let licensePicker = UDPickerView(selection: "", options: [("", String(localized: "无"))] + LicenseTemplate.all.map { ($0.id, $0.title) },
                                     menuWidth: 240, accessibilityName: String(localized: "许可证"))
    let chooseButton = UDButtonView(String(localized: "选择…"), style: .secondary, height: 30)
    let cancelButton = UDButtonView(String(localized: "取消"), style: .secondary)
    let createButton = UDButtonView(String(localized: "创建仓库"))
    private let locationLabel = UDLabel(style: .code, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingHead, yieldsWidth: true)
    private let validationLabel = UDLabel(style: .note, color: UDNSColor.caution, yieldsWidth: true)
    private let progress = UDDialogStack.group([UDIndeterminateBarView(), UDLabel(String(localized: "正在创建仓库…"), style: .note, color: UDNSColor.text3)])
    private let failure = UDLabel(style: .note, color: UDNSColor.danger)
    private let output = TerminalOutputView(maxHeight: 260)
    private var observation: UDObservation?

    init(model: NewRepositoryModel, onCancel: @escaping () -> Void, onCreate: @escaping () -> Void) {
        self.model = model
        self.onCreate = onCreate
        super.init(frame: .zero)
        connect(onCancel: onCancel)
        build()
        observation = UDObservation { [weak self] in self?.render() }
        if !model.isInPlace { nameField.focus() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    // MARK: - 用户操作 → 模型

    private func connect(onCancel: @escaping () -> Void) {
        let model = model
        nameField.onChange = { model.name = $0 }
        descriptionField.onChange = { model.description = $0 }
        branchField.onChange = {
            model.defaultBranch = $0
            model.defaultBranchEdited = true
        }
        for field in [nameField, descriptionField, branchField] {
            field.onSubmit = { [weak self] in self?.create() }
        }
        readmeCheckbox.onChange = { model.includeReadme = $0 }
        gitignorePicker.onChange = { id in model.gitignore = GitignoreTemplate.all.first { $0.id == id } }
        licensePicker.onChange = { id in model.license = LicenseTemplate.all.first { $0.id == id } }
        chooseButton.onPress = { [weak self] in self?.chooseParent() }
        cancelButton.onPress = onCancel
        createButton.onPress = { [weak self] in self?.create() }
        createButton.keyEquivalent = "\r"
    }

    private func create() {
        guard model.validationMessage == nil else { return }
        onCreate()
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

    // MARK: - 模型 → 界面

    private func render() {
        nameField.text = model.name
        descriptionField.text = model.description
        branchField.text = model.defaultBranch
        readmeCheckbox.isOn = model.includeReadme
        gitignorePicker.selection = model.gitignore?.id ?? ""
        licensePicker.selection = model.license?.id ?? ""
        locationLabel.text = locationText

        let creating = model.isCreating
        for input in [nameField, descriptionField, branchField] { input.isEnabled = !creating }
        for button in [readmeCheckbox, gitignorePicker, licensePicker, chooseButton, cancelButton] as [NSButton] {
            button.isEnabled = !creating
        }
        createButton.isLoading = creating
        createButton.title = creating ? String(localized: "正在创建…") : String(localized: "创建仓库")

        let problem = model.validationMessage
        createButton.isEnabled = problem == nil && !creating
        // 名称还空着时不催，按钮置灰已经说明问题。
        let quiet = creating || (model.trimmedName.isEmpty && !model.isInPlace)
        validationLabel.text = quiet ? "" : problem ?? ""

        progress.isHidden = !creating
        var message: String?
        var detail: String?
        if case .failed(let reason, let text) = model.phase {
            message = reason
            detail = text.flatMap { $0.isEmpty || $0 == reason ? nil : $0 }
        }
        failure.isHidden = message == nil
        failure.text = message ?? ""
        output.isHidden = detail == nil
        output.text = detail ?? ""
    }

    private var locationText: String {
        if model.isInPlace { return RepositoryListItem.abbreviatingHome(model.target.path) }
        let parent = RepositoryListItem.abbreviatingHome(model.parentDirectory.path) + "/"
        return model.trimmedName.isEmpty ? parent : parent + model.trimmedName
    }

    // MARK: - 布局

    private func build() {
        // 平时 200 宽，窗口很窄时让位。
        let branchWidth = branchField.widthAnchor.constraint(equalToConstant: 200)
        branchWidth.priority = .init(480)
        branchWidth.isActive = true
        let templates = UDDialogStack.group([
            templateRow(String(localized: "README"), file: NewRepositoryModel.readmeFileName, readmeCheckbox),
            templateRow(String(localized: ".gitignore"), file: NewRepositoryModel.gitignoreFileName, gitignorePicker),
            templateRow(String(localized: "许可证"), file: NewRepositoryModel.licenseFileName, licensePicker),
            templateRow(String(localized: "默认分支"), file: nil, branchField),
        ], spacing: UD.Space.md)

        let location = makeLocation()
        let fields = model.isInPlace ? [location, descriptionField] : [nameField, descriptionField, location]
        let stack = UDDialogStack(
            title: model.isInPlace ? String(localized: "在这里创建仓库") : String(localized: "新建仓库"),
            rows: fields + [templates, progress, failure, output],
            footer: UDDialogStack.footer(message: validationLabel, buttons: [cancelButton, createButton])
        )
        pin(stack)
        UDKeyLoop.connect((model.isInPlace ? [descriptionField] : [nameField, descriptionField, chooseButton])
            + [readmeCheckbox, gitignorePicker, licensePicker, branchField, cancelButton, createButton])
    }

    /// 位置：新建时是「父目录 / 名称」+ 选择…；在这里创建时是那个文件夹本身（不可改）。
    private func makeLocation() -> NSView {
        locationLabel.isSelectable = true
        let caption = UDLabel(model.isInPlace ? String(localized: "文件夹") : String(localized: "位置"), style: .label, color: UDNSColor.text3)
        guard model.isInPlace else {
            return UDDialogStack.group([caption, UDDialogStack.row([locationLabel, chooseButton], spacing: UD.Space.sm)])
        }
        return UDDialogStack.group([
            caption, locationLabel,
            UDLabel(String(localized: "不新建子文件夹，直接将此文件夹初始化为仓库；其中已有的文件会一并加入首个提交。"), style: .label, color: UDNSColor.text3),
        ])
    }

    /// 一行模板选项；`file` 是会写的文件，文件夹里已经有就只说明保留，不给选。
    private func templateRow(_ name: String, file: String?, _ control: NSView) -> NSView {
        let label = UDLabel(name, style: .note, color: UDNSColor.text2)
        label.widthAnchor.constraint(equalToConstant: 72).isActive = true
        let keeps = file.map(model.keepsExistingFile) ?? false
        return UDDialogStack.row([
            label, keeps ? UDLabel(String(localized: "已有，保留原文件"), style: .note, color: UDNSColor.text3) : control, UDDialogStack.spacer(),
        ])
    }
}

extension NSView {
    /// 把 `child` 四边贴满自己，可各留一圈边。
    func pin(_ child: NSView, inset: CGFloat = 0) { pin(child, vertical: inset, horizontal: inset) }

    func pin(_ child: NSView, vertical: CGFloat, horizontal: CGFloat) {
        child.translatesAutoresizingMaskIntoConstraints = false
        addSubview(child)
        NSLayoutConstraint.activate([
            child.leadingAnchor.constraint(equalTo: leadingAnchor, constant: horizontal), child.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -horizontal),
            child.topAnchor.constraint(equalTo: topAnchor, constant: vertical), child.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -vertical),
        ])
    }
}
