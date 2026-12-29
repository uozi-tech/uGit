import AppKit
import GitKit
import HostingKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 更改页左栏底部的提交编辑区（照 GitHub Desktop `commit-message.tsx` 的版式）：
///
/// - 标题框左侧是提交者头像（仓库生效的 `user.name` / `user.email`，悬停显示「名字 <邮箱>」）；
/// - 说明框与底部工具条是一个整体（同一圆角底）：共同作者芯片与输入框在说明框里、工具条上方，
///   工具条左起「添加共同作者」│「生成」│ ⚙ 提交选项；
/// - 提交按钮整宽，⌘↩ 同按钮。
struct CommitEditor: View {
    let repository: RepositoryModel
    let draft: CommitDraft

    @Environment(HostingServices.self) private var hosting: HostingServices?
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        AppKitBlock { CommitEditorView(repository: repository, draft: draft, hosting: hosting, openSettings: { openSettings() }) }
            .id(ObjectIdentifier(draft))
    }
}

final class CommitEditorView: BlockView {
    /// 界面自己的状态：「添加 Signed-off-by」（偏好存在 `DefaultsKey.commitSignoff`，出现时读一次）、提交者身份（没读到为 nil）。
    private struct Local {
        var signoff: Bool
        var identity: GitIdentity?
        var coAuthorInput = ""
    }

    private let repository: RepositoryModel
    private let draft: CommitDraft
    private let local: DialogState<Local>

    private let operationHint = DialogStatusLine()
    private let summary = UDTextFieldView(placeholder: String(localized: "提交标题（必填）"))
    private let summaryHint = UDLabel(style: .label, color: UDNSColor.caution)
    private let message = UDTextAreaView(placeholder: String(localized: "详细说明（可选）"), minHeight: 56, maxHeight: 140)
    private let coAuthorButton = UDIconButtonView(systemImage: "person.badge.plus", side: 24, accessibilityName: String(localized: "添加共同作者"))
    private let coAuthors = NSView()
    private let chips = FlowView(spacing: 4)
    private let coAuthorField = NSTextField()
    private let coAuthorError = UDLabel(style: .label, color: UDNSColor.danger)
    private let generate = UDIconButtonView(systemImage: "sparkles", side: 24, accessibilityName: String(localized: "生成"))
    private let generating: NSStackView
    private let options = UDIconButtonView(systemImage: "gearshape", side: 24, accessibilityName: String(localized: "提交选项"))
    private let optionsMenu = UDDropdownMenu(width: 220) { [] }
    private let assistError = DialogStatusLine()
    private let assistRow: NSStackView
    private let commit = UDButtonView("", fillsWidth: true)
    private var shownCoAuthors: [GitCoAuthor] = []
    private var shownHeight: HeightKey?
    private var identityTask: Task<Void, Never>?
    private var notifications: [NSObjectProtocol] = []
    private var observation: UDObservation?

    init(repository: RepositoryModel, draft: CommitDraft, hosting: HostingServices?, openSettings: @escaping () -> Void) {
        self.repository = repository
        self.draft = draft
        local = DialogState(Local(signoff: repository.commitSignoff))
        let spinner = NSProgressIndicator()
        spinner.style = .spinning
        spinner.controlSize = .mini
        spinner.startAnimation(nil)
        let cancel = UDIconButtonView(systemImage: "xmark", side: 24, accessibilityName: String(localized: "取消生成")) { repository.commitAssist.cancel() }
        cancel.toolTip = String(localized: "取消生成")
        generating = UDDialogStack.row([spinner, cancel], spacing: 2)
        let dismissError = UDIconButtonView(systemImage: "xmark", side: 20, accessibilityName: String(localized: "关闭")) { repository.commitAssist.state = .idle }
        dismissError.toolTip = String(localized: "关闭")
        assistRow = UDDialogStack.row([assistError, dismissError], spacing: UD.Space.xs)
        assistRow.alignment = .top
        super.init(frame: .zero)

        let avatar = CommitterAvatarView(endpoint: { CommitAuthors.endpoint(hosting?.model(for: repository)) }, avatars: hosting?.avatars,
                                         identity: { [local] in local.value.identity },
                                         onEditGlobal: {
                                             UserDefaults.standard.set(SettingsRoot.Tab.git.rawValue, forKey: SettingsRoot.tabKey)
                                             openSettings()
                                         }, onEditRepository: { repository.onRequestSection?(.config) })
        summary.onChange = { draft.summary = $0 }
        // 标题里按回车不提交（中文输入法上屏、想换行写正文时容易误触），而是跳到正文；提交只走 ⌘↩ 和按钮（U12）。
        summary.onSubmit = { [weak self] in self?.message.focus() }
        summary.setAccessibilityIdentifier("commit-summary")
        summaryHint.setAccessibilityIdentifier("commit-summary-length")
        message.onChange = { draft.body = $0 }
        message.setAccessibilityIdentifier("commit-body")
        setUpToolbar()
        // 同 GitHub Desktop：按钮只写「提交到 <分支>」，快捷键放进悬停提示，不在按钮里塞键帽。
        commit.toolTip = String(localized: "提交（⌘↩）")
        commit.onPress = { repository.requestCommit() }
        commit.keyEquivalent = "\r"
        commit.keyEquivalentModifierMask = .command
        commit.setAccessibilityIdentifier("commit-button")

        pin(UDDialogStack.group([
            operationHint, UDDialogStack.row([avatar, summary], spacing: UD.Space.sm), summaryHint, message, assistRow, commit,
        ], spacing: UD.Space.sm), inset: UD.Space.md)
        UDKeyLoop.connect([summary, message, coAuthorButton, generate, options, commit])

        // 身份变了（设置 › Git 身份、「设置 git 身份」弹窗、配置页、App 回到前台）就重读一次。
        for name in [Notification.Name.gitIdentityDidChange, NSApplication.didBecomeActiveNotification] {
            notifications.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated { self?.loadIdentity() }
            })
        }
        loadIdentity()
        observation = UDObservation { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit {
        identityTask?.cancel()
        notifications.forEach(NotificationCenter.default.removeObserver)
    }

    private func loadIdentity() {
        identityTask?.cancel()
        let (client, root, local) = (repository.client, repository.root, local)
        identityTask = Task {
            let identity = (try? await client.configuredIdentity(in: root)) ?? GitIdentity()
            if !Task.isCancelled { local.value.identity = identity }
        }
    }

    // MARK: 说明框里的工具条

    /// 说明、共同作者、工具条共用一个外框。
    private func setUpToolbar() {
        let repository = repository
        coAuthorButton.toolTip = String(localized: "添加共同作者")
        coAuthorButton.onPress = { [draft] in draft.showsCoAuthors.toggle() }
        generate.toolTip = String(localized: "用 AI 根据已暂存的改动生成提交说明（在「设置 › AI」中选择模型）")
        generate.onPress = { repository.requestGeneratedCommitMessage() }
        options.setAccessibilityIdentifier("commit-options")
        optionsMenu.items = { [weak self] in self?.optionItems ?? [] }
        options.onPress = { [weak self] in self.map { $0.optionsMenu.toggle(from: $0.options) } }

        coAuthorField.isBordered = false
        coAuthorField.drawsBackground = false
        coAuthorField.focusRingType = .none
        coAuthorField.font = UDTextStyle.note.nsFont
        coAuthorField.textColor = UDNSColor.text
        coAuthorField.placeholderString = String(localized: "共同作者：姓名 <邮箱>，回车添加")
        coAuthorField.cell?.isScrollable = true
        coAuthorField.cell?.sendsActionOnEndEditing = false
        coAuthorField.setContentCompressionResistancePriority(.init(1), for: .horizontal)
        coAuthorField.setAccessibilityIdentifier("commit-co-author")
        coAuthorField.target = self
        coAuthorField.action = #selector(addCoAuthor)
        coAuthorField.delegate = self
        coAuthors.pin(UDDialogStack.group([HairlineView(), chips, coAuthorField, coAuthorError], spacing: UD.Space.xs), vertical: UD.Space.xs, horizontal: UD.Space.md)

        func divider() -> NSView {
            let line = HairlineView(vertical: 14)
            line.setAccessibilityElement(false)
            return line
        }
        let tools = NSView()
        tools.pin(UDDialogStack.row([coAuthorButton, divider(), generate, generating, divider(), options, UDDialogStack.spacer()], spacing: UD.Space.xxs), inset: UD.Space.xs)
        message.footer = UDDialogStack.group([coAuthors, tools], spacing: 0)
    }

    private var optionState: CommitOptionState {
        CommitOptionState(amend: draft.amend, skipHooks: draft.skipHooks, signoff: local.value.signoff, allowEmpty: draft.allowEmpty)
    }

    private var optionItems: [UDMenuItem] {
        let state = optionState
        var items: [UDMenuItem] = []
        for option in CommitOption.available(hasHead: repository.status?.branch.oid != nil) {
            if option == .skipHooks, !items.isEmpty { items.append(.divider()) }
            items.append(UDMenuItem(label: option.title, systemImage: option.systemImage, active: state.isOn(option)) { [weak self] in self?.toggle(option) })
        }
        return items
    }

    private func toggle(_ option: CommitOption) {
        switch option {
        case .amend: repository.setAmend(!draft.amend)
        case .skipHooks: draft.skipHooks.toggle()
        case .signoff:
            local.value.signoff.toggle()
            repository.commitSignoff = local.value.signoff
        case .allowEmpty: draft.allowEmpty.toggle()
        }
    }

    // MARK: 共同作者

    @objc private func addCoAuthor() {
        guard let author = GitCoAuthor(parsing: coAuthorField.stringValue) else { return }
        if !draft.coAuthors.contains(author) { draft.coAuthors.append(author) }
        coAuthorField.stringValue = ""
        local.value.coAuthorInput = ""
    }

    private func renderCoAuthors() {
        coAuthors.isHidden = !draft.showsCoAuthors && draft.coAuthors.isEmpty
        coAuthorButton.style = draft.showsCoAuthors ? .filled : .plain
        let text = local.value.coAuthorInput.trimmingCharacters(in: .whitespaces)
        coAuthorError.text = String(localized: "格式应为：姓名 <邮箱>")
        coAuthorError.isHidden = !text.hasSuffix(">") || GitCoAuthor(parsing: text) != nil
        chips.isHidden = draft.coAuthors.isEmpty
        guard draft.coAuthors != shownCoAuthors else { return }
        shownCoAuthors = draft.coAuthors
        chips.views = draft.coAuthors.map { author in
            let chip = UDButtonView(author.name, style: .secondary, systemImage: "xmark", height: 22) { [draft] in draft.coAuthors.removeAll { $0 == author } }
            chip.toolTip = author.trailerValue
            chip.setAccessibilityLabel(String(localized: "移除 \(author.name)"))
            return chip
        }
    }

    // MARK: 刷新

    private func render() {
        if let state = repository.operationState { operationHint.show(hint(for: state)) }
        operationHint.isHidden = repository.operationState == nil
        summary.text = draft.summary
        // 软提示：不拦提交（git 与托管平台都接受长标题，只是列表里会被截断）。
        let lengthHint = CommitEditorHints.summaryLengthHint(draft.summary)
        summaryHint.text = lengthHint ?? ""
        summaryHint.isHidden = lengthHint == nil
        message.text = draft.body
        renderCoAuthors()

        let isGenerating = repository.commitAssist.isGenerating
        generate.isHidden = isGenerating
        generating.isHidden = !isGenerating
        generate.isEnabled = !repository.isBusy && (repository.changes.sections.contains { $0.kind == .staged } || draft.amend)
        let state = optionState
        options.systemImage = state.anyActive ? "gearshape.fill" : "gearshape"
        options.style = state.anyActive ? .filled : .plain
        options.toolTip = state.anyActive ? String(localized: "提交选项（已启用：\(state.activeSummary)）") : String(localized: "提交选项")
        options.setAccessibilityValue(state.activeSummary)

        let error = repository.commitAssist.errorMessage
        if let error { assistError.show(error, succeeded: false, color: UDNSColor.danger) }
        assistRow.isHidden = error == nil

        commit.title = commitTitle
        commit.systemImage = draft.amend ? "arrow.triangle.2.circlepath" : "checkmark"
        commit.isLoading = repository.activity?.title == committingTitle
        commit.isEnabled = repository.canCommit
        // 量一次高度要把整块的约束解几遍：影响高度的东西没变就不量。
        let height = HeightKey(operation: repository.operationState.map(hint(for:)), summaryHint: lengthHint, body: draft.body,
                               showsCoAuthors: !coAuthors.isHidden, coAuthors: draft.coAuthors, showsCoAuthorError: !coAuthorError.isHidden, error: error)
        guard height != shownHeight else { return }
        shownHeight = height
        message.footerChanged()
        heightChanged()
    }

    /// 决定这一块有多高的全部内容。
    private struct HeightKey: Equatable {
        var operation: String?
        var summaryHint: String?
        var body: String
        var showsCoAuthors: Bool
        var coAuthors: [GitCoAuthor]
        var showsCoAuthorError: Bool
        var error: String?
    }

    private var committingTitle: String {
        draft.amend ? String(localized: "正在修改上一次提交…") : String(localized: "正在提交…")
    }

    private var commitTitle: String {
        if draft.amend { return String(localized: "修改上一次提交") }
        if repository.operationState?.kind == .merge { return String(localized: "提交合并") }
        if let branch = repository.currentBranchName { return String(localized: "提交到 \(branch)") }
        return String(localized: "提交")
    }

    private func hint(for state: GitOperationState) -> String {
        switch state.kind {
        case .merge: String(localized: "合并进行中：解决全部冲突后提交即完成合并。")
        case .rebase: String(localized: "变基进行中：解决冲突后点击上方状态条中的「继续」。")
        case .cherryPick, .revert: String(localized: "\(state.displayName)进行中：解决冲突后点击上方状态条中的「继续」。")
        }
    }
}

extension CommitEditorView: NSTextFieldDelegate {
    func controlTextDidChange(_ notification: Notification) { local.value.coAuthorInput = coAuthorField.stringValue }
}

/// 标题框左侧的提交者头像（28pt 圆，带一圈细边）：托管头像（`AvatarImageStore`，按仓库托管端点）取不到时画首字母。
/// 点开是身份浮层（同 GitHub Desktop）：用谁的名字和邮箱提交，以及去哪里改——设置 › Git（全局）或配置页（只改本仓库）。
private final class CommitterAvatarView: NSView {
    private static let size: CGFloat = 28

    private let picture = AvatarPictureView(size: size)
    private let press: PressableView
    private let panel: UDDropdownPanel
    private var requested: AvatarIdentity?
    private var observation: UDObservation?

    init(endpoint: @escaping () -> HostingEndpoint?, avatars: AvatarImageStore?, identity: @escaping () -> GitIdentity?,
         onEditGlobal: @escaping @MainActor () -> Void, onEditRepository: @escaping @MainActor () -> Void) {
        press = PressableView(picture)
        /// 头像到达时 store 只递增 version（图存在不参与观察的字典里）：读一下，到了才会重画。
        func image() -> NSImage? {
            _ = avatars?.version
            return Self.avatarIdentity(identity(), endpoint: endpoint()).flatMap { avatars?.image(for: $0) }
        }
        panel = UDDropdownPanel(width: 320, becomesKey: false) { panel in
            let identity = identity()
            let picture = AvatarPictureView(size: 40)
            picture.show(image(), fallback: Self.trimmed(identity?.name) ?? "?")
            let name = UDLabel(Self.trimmed(identity?.name) ?? String(localized: "没有设置 user.name"), style: .emphasis,
                               color: Self.trimmed(identity?.name) == nil ? UDNSColor.caution : UDNSColor.text, lines: 1, yieldsWidth: true)
            let email = UDLabel(Self.trimmed(identity?.email) ?? String(localized: "没有设置 user.email"), style: .note,
                                color: Self.trimmed(identity?.email) == nil ? UDNSColor.caution : UDNSColor.text2, lines: 1, yieldsWidth: true)
            for label in [name, email] { label.isSelectable = true }
            @MainActor func button(_ title: String, _ style: UDButtonView.Style, _ symbol: String?, _ run: @escaping @MainActor () -> Void) -> UDButtonView {
                UDButtonView(title, style: style, systemImage: symbol, height: 28) { [weak panel] in
                    panel?.close()
                    run()
                }
            }
            let body = NSView()
            body.pin(UDDialogStack.group([
                UDDialogStack.row([picture, UDDialogStack.group([name, email], spacing: 2)], spacing: UD.Space.md),
                UDLabel(String(localized: "提交会以这个名字和邮箱署名。托管平台按邮箱把提交关联到账号、显示头像。"), style: .note, color: UDNSColor.text3),
                UDDialogStack.row([button(String(localized: "修改全局身份…"), .primary, "gearshape", onEditGlobal),
                                   button(String(localized: "仅修改此仓库…"), .ghost, nil, onEditRepository), UDDialogStack.spacer()], spacing: UD.Space.sm),
            ], spacing: UD.Space.md), inset: UD.Space.lg)
            return body
        }
        super.init(frame: .zero)
        press.onPress = { [weak self] in self.map { $0.panel.toggle(from: $0.press) } }
        press.setAccessibilityIdentifier("commit-author-avatar")
        press.setAccessibilityHelp(String(localized: "查看和修改提交身份"))
        pin(press)
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let current = identity(), avatarIdentity = Self.avatarIdentity(current, endpoint: endpoint())
            picture.show(image(), fallback: Self.trimmed(current?.name) ?? "?")
            press.toolTip = Self.label(current)
            press.setAccessibilityLabel(Self.label(current))
            if let avatarIdentity, avatarIdentity != requested {
                requested = avatarIdentity
                avatars?.request([avatarIdentity])
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func avatarIdentity(_ identity: GitIdentity?, endpoint: HostingEndpoint?) -> AvatarIdentity? {
        guard let email = trimmed(identity?.email) else { return nil }
        return AvatarIdentity(name: trimmed(identity?.name) ?? "", email: email, endpoint: endpoint)
    }

    /// 悬停 / 无障碍：「名字 <邮箱>」；缺项时写清楚去哪里设置。
    private static func label(_ identity: GitIdentity?) -> String {
        guard let identity else { return String(localized: "正在读取提交者身份…") }
        switch (trimmed(identity.name), trimmed(identity.email)) {
        case let (name?, email?): return "\(name) <\(email)>"
        case let (name?, nil): return String(localized: "\(name)（没有设置 user.email）")
        case let (nil, email?): return String(localized: "<\(email)>（没有设置 user.name）")
        case (nil, nil): return String(localized: "还没有设置 git 身份（设置 › Git）")
        }
    }

    private static func trimmed(_ text: String?) -> String? {
        let value = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty ? nil : value
    }
}

/// ⚙ 提交选项里的一项。
enum CommitOption: CaseIterable, Equatable {
    /// 修改上一次提交（`--amend`，草稿上；没有 HEAD 时不出现）。
    case amend
    /// 跳过提交钩子（`--no-verify`，只对这一次草稿）。
    case skipHooks
    /// 添加 Signed-off-by（`--signoff`，App 级偏好）。
    case signoff
    /// 允许空提交（`--allow-empty`，只对这一次草稿）。
    case allowEmpty

    var title: String {
        switch self {
        case .amend: String(localized: "修改上一次提交")
        case .skipHooks: String(localized: "跳过提交钩子")
        case .signoff: String(localized: "添加 Signed-off-by")
        case .allowEmpty: String(localized: "允许空提交")
        }
    }

    var systemImage: String {
        switch self {
        case .amend: "arrow.triangle.2.circlepath"
        case .skipHooks: "forward.end"
        case .signoff: "signature"
        case .allowEmpty: "circle.dashed"
        }
    }

    /// 菜单里出现的项：还没有提交（没有 HEAD）时不能 amend。
    static func available(hasHead: Bool) -> [CommitOption] {
        hasHead ? allCases : allCases.filter { $0 != .amend }
    }
}

/// ⚙ 选项的开关状态（纯值，可单测）。
struct CommitOptionState: Equatable {
    var amend: Bool
    var skipHooks: Bool
    var signoff: Bool
    var allowEmpty: Bool

    func isOn(_ option: CommitOption) -> Bool {
        switch option {
        case .amend: amend
        case .skipHooks: skipHooks
        case .signoff: signoff
        case .allowEmpty: allowEmpty
        }
    }

    /// 有任一项开着：⚙ 图标用强调色提示。
    var anyActive: Bool { CommitOption.allCases.contains(where: isOn) }

    /// 开着的项，按当前语言的列表写法连起来（悬停提示与无障碍值）；都没开时为空串。
    var activeSummary: String {
        CommitOption.allCases.filter(isOn).map(\.title).formatted(.list(type: .and))
    }
}

/// 提交区的提示文案（纯函数，可单测）。
enum CommitEditorHints {
    /// 标题超过 72 字的软提示；没超过是 `nil`。按字符（不是字节）数。
    static func summaryLengthHint(_ summary: String) -> String? {
        let count = summary.trimmingCharacters(in: .whitespaces).count
        guard count > RepositoryModel.summarySoftLimit else { return nil }
        return String(localized: "标题 \(count) 字，建议不超过 \(RepositoryModel.summarySoftLimit) 字（其余可写进详细说明）")
    }
}
