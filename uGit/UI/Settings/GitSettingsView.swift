import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 设置 › Git：git 可执行文件路径（自动检测 / 手动指定 + 校验）、登录 shell 的 PATH、git 身份、Diff。
struct GitSettingsView: View {
    let environment: GitEnvironment
    @Environment(\.diffPreferences) private var diffPreferences

    var body: some View {
        SettingsPage(make: makePage)
    }

    private func makePage() -> SettingsPageView {
        let environment = environment
        let path = UDTextFieldView(label: String(localized: "git 可执行文件"), text: environment.customExecutablePath, monospaced: true)
        let apply = {
            environment.customExecutablePath = path.text.trimmingCharacters(in: .whitespacesAndNewlines)
            Task { await environment.validate() }
            return
        }
        path.onSubmit = apply
        let buttons = UDDialogStack.row([
            UDButtonView(String(localized: "应用并校验"), style: .secondary, height: 28, onPress: apply),
            UDButtonView(String(localized: "恢复自动检测"), style: .ghost, height: 28) {
                path.text = ""
                apply()
            },
            UDDialogStack.spacer(),
        ], spacing: UD.Space.sm)
        let health = DialogStatusLine()
        let reload = UDButtonView(String(localized: "重新读取 PATH"), style: .secondary, height: 28) {
            Task {
                await environment.refreshShellPath()
                await environment.validate()
            }
        }
        let shellPath = UDSettingsRowView(String(localized: "登录 shell 的 PATH"), hintStyle: .monospaced, trailing: reload)
        let identity = GitGlobalConfigModel(client: { environment.client })
        Task { await identity.load() }

        return SettingsPageView(
            title: String(localized: "Git"),
            subtitle: String(localized: "uGit 调用你本机的 git 命令行，hooks、LFS、签名与凭据助手都按你的配置工作。"),
            sections: [
                UDSettingsGroupView(
                    title: String(localized: "可执行文件"),
                    rows: [UDSettingsBlockView(UDDialogStack.group([path, buttons], spacing: UD.Space.sm)), UDSettingsBlockView(health)],
                    footer: String(localized: "留空时自动检测（优先 Xcode 命令行工具里的 git）。修改后按 ↩ 或点击「应用并校验」。")),
                UDSettingsGroupView(
                    title: String(localized: "环境"), rows: [shellPath],
                    footer: String(localized: "git 运行时使用登录 shell 的 PATH，这样从 Finder 启动时 hooks、Git LFS 等工具也能找到。")),
                GitIdentitySettingsView(model: identity),
                DiffSettingsView(preferences: diffPreferences),
            ]
        ) {
            path.placeholder = String(localized: "自动检测：\(environment.detectedExecutablePath ?? "/usr/bin/git")")
            Self.show(environment, in: health)
            shellPath.hint = environment.effectivePATH ?? String(localized: "尚未读取（使用进程自身的 PATH）")
            reload.isLoading = environment.isResolvingShellPath
            reload.title = environment.isResolvingShellPath ? String(localized: "读取中…") : String(localized: "重新读取 PATH")
        }
    }

    private static func show(_ environment: GitEnvironment, in line: DialogStatusLine) {
        switch environment.health {
        case .checking: line.show(String(localized: "正在校验…"), busy: true, color: UDNSColor.text3)
        case .ready(let version): line.show(String(localized: "git \(version)  ·  \(environment.executablePath)"), succeeded: true)
        case .developerToolsMissing: line.show(GitErrorPresentation.developerToolsMissingMessage, succeeded: false, color: UDNSColor.danger)
        case .notFound(let path): line.show(String(localized: "找不到可执行的 git：\(path)"), succeeded: false, color: UDNSColor.danger)
        case .failed(let message): line.show(message, succeeded: false, color: UDNSColor.danger)
        }
    }
}

/// 设置 › Git ›「Git 身份」：用户级的 `user.name` / `user.email` / `init.defaultBranch`（`git config --global`）。
private final class GitIdentitySettingsView: NSView {
    private var observation: UDObservation?

    init(model: GitGlobalConfigModel) {
        super.init(frame: .zero)
        // 改了就清掉上次保存的提示。
        func field(_ label: String, _ placeholder: String, _ keyPath: ReferenceWritableKeyPath<GitGlobalConfigModel, String>, monospaced: Bool = false) -> UDTextFieldView {
            UDTextFieldView(label: label, placeholder: placeholder, monospaced: monospaced) {
                model[keyPath: keyPath] = $0
                model.clearSaveMessage()
            }
        }
        let name = field(String(localized: "姓名（user.name）"), String(localized: "提交里显示的作者名"), \.name)
        let email = field(String(localized: "邮箱（user.email）"), "you@example.com", \.email)
        let branch = field(String(localized: "默认分支名（init.defaultBranch）"), "main", \.defaultBranch, monospaced: true)
        let save = UDButtonView(String(localized: "保存"), style: .secondary, height: 28) { Task { await model.save() } }
        let message = UDLabel(style: .note, yieldsWidth: true)
        let status = DialogStatusLine()
        let statusRow = UDSettingsBlockView(status)
        let form = UDSettingsBlockView(UDDialogStack.group([name, email, branch, UDDialogStack.row([save, message], spacing: UD.Space.sm)], spacing: UD.Space.md))
        UDKeyLoop.connect([name, email, branch, save])
        pin(UDSettingsGroupView(
            title: String(localized: "Git 身份"), rows: [statusRow, form],
            footer: String(localized: "写入用户级 git 配置（~/.gitconfig），对所有仓库生效；单个仓库另行配置的值在该仓库的「配置」页修改。留空即删除该项。默认分支名用于新建仓库。")))
        observation = UDObservation {
            var loaded = false
            switch model.state {
            case .loading: status.show(String(localized: "正在读取…"), busy: true, color: UDNSColor.text3)
            case .failed(let message): status.show(message, succeeded: false, color: UDNSColor.danger)
            case .loaded: loaded = true
            }
            statusRow.isHidden = loaded
            form.isHidden = !loaded
            name.text = model.name
            email.text = model.email
            branch.text = model.defaultBranch
            save.isLoading = model.isSaving
            save.isEnabled = model.hasChanges && model.validationMessage == nil && !model.isSaving
            let result = model.saveMessage
            message.text = model.validationMessage ?? result?.text ?? ""
            message.color = model.validationMessage != nil ? UDNSColor.caution : result?.isError == true ? UDNSColor.danger : UDNSColor.text3
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 设置 › Git › Diff（M6）：与 diff 工具栏是同一份偏好（`DiffPreferences`），两处改哪边都生效。
private final class DiffSettingsView: NSView {
    private var observation: UDObservation?

    init(preferences: DiffPreferences) {
        super.init(frame: .zero)
        let mode = UDPickerView(selection: preferences.viewMode, options: [
            (DiffViewMode.unified, String(localized: "统一")), (DiffViewMode.split, String(localized: "并排")),
        ], menuAlignment: .trailing) { preferences.viewMode = $0 }
        let whitespace = UDPickerView(selection: preferences.whitespace, options: GitDiffWhitespace.allCases.map { ($0, $0.title) }, menuWidth: 240,
                                      menuAlignment: .trailing) { preferences.whitespace = $0 }
        let highlighting = UDToggleView { preferences.syntaxHighlighting = $0 }
        let tabWidth = UDPickerView(selection: preferences.tabWidth, options: DiffLayout.tabWidthChoices.map { ($0, String(localized: "\($0) 列")) },
                                    menuAlignment: .trailing) { preferences.tabWidth = $0 }
        pin(UDSettingsGroupView(title: String(localized: "Diff"), rows: [
            UDSettingsRowView(String(localized: "默认视图"), trailing: mode),
            UDSettingsRowView(String(localized: "空白"), trailing: whitespace),
            UDSettingsRowView(String(localized: "语法高亮"), trailing: highlighting),
            UDSettingsRowView(String(localized: "制表符宽度"), trailing: tabWidth),
        ], footer: String(localized: "忽略空白时不能按行暂存或丢弃（补丁与实际内容不一致）。语法高亮只计算可见行，覆盖 Swift、TS / JS、Go、Python、JSON、YAML、Markdown 等常见语言；跨行的块注释、多行字符串依据新旧两侧全文（各不超过 1 MB）衔接。")))
        observation = UDObservation {
            mode.selection = preferences.viewMode
            whitespace.selection = preferences.whitespace
            highlighting.isOn = preferences.syntaxHighlighting
            tabWidth.selection = preferences.tabWidth
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
