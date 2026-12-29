import AgentKit
import AgentRuntime
import AgentRuntimeUI
import AppKit
import SwiftUI
import UDesignKit

/// 内置助手面板的 SwiftUI 外壳，内容见 `AssistantPanelView`。
struct AssistantPanel: View {
    let assistant: AssistantModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        AppKitPane {
            AssistantPanelView(assistant: assistant, openAISettings: {
                UserDefaults.standard.set(SettingsRoot.Tab.ai.rawValue, forKey: SettingsRoot.tabKey)
                openSettings()
            })
        }
    }

    static let text = UDAgentPanelText(
        placeholder: String(localized: "问问仓库的事，或让助手帮你暂存、提交…"),
        emptyTitle: String(localized: "Git 助手"),
        emptyMessage: String(localized: "能看状态、历史、diff、PR 与 CI；暂存、提交、推送等改动会先请你确认。"),
        capabilities: [],
        suggestions: [
            String(localized: "总结一下当前的改动"),
            String(localized: "帮我写一条提交信息"),
            String(localized: "最近一周谁改了什么？"),
        ],
        emptySystemImage: AssistantSymbol.outline
    )
}

/// 内置助手面板（窗口卡片里可开关的右侧栏，分区 v3.3：与左侧只用 `UDPaneDivider` 分开）。
///
/// 头部：标题、仓库级「只读」开关、历史对话、新对话。主体是 uAppKit 的 `UDAgentPanelView`（消息流、审批卡、
/// 排队条、输入区；输入区工具栏放模型与思考深度下拉）。助手回复用 PR 正文同一套块级排版（`MarkdownBodyView`）。
/// 会话还建不起来（没配模型 / 没开仓库）时显示原因和去设置的入口。
final class AssistantPanelView: NSView {
    private let assistant: AssistantModel
    private let openAISettings: () -> Void
    private let readOnly = UDToggleView(accessibilityName: String(localized: "只读模式"))
    private let readOnlyRow: NSStackView
    private let newChat: UDIconButtonView
    private let history: UDAgentHistoryButton
    private let content = NSView()
    /// 正显示的会话；nil 表示显示的是「不可用」。
    private var shown: ObjectIdentifier??
    private var shownReason: String?
    private var observations: [UDObservation] = []

    init(assistant: AssistantModel, openAISettings: @escaping () -> Void) {
        self.assistant = assistant
        self.openAISettings = openAISettings
        readOnlyRow = NSStackView(views: [UDLabel(String(localized: "只读"), style: .label, color: UDNSColor.text3, lines: 1), readOnly])
        newChat = UDIconButtonView(systemImage: "square.and.pencil", side: 26, accessibilityName: String(localized: "新对话"), onPress: { assistant.newChat() })
        history = UDAgentHistoryButton(store: assistant.store, scopeID: assistant.scopeID, newTitle: String(localized: "新建对话"), emptyTitle: String(localized: "还没有历史对话"))
        super.init(frame: .zero)

        readOnlyRow.spacing = 6
        readOnlyRow.toolTip = String(localized: "只读模式：助手只能查看，不能改动这个仓库（命令行的审阅与新建 PR 也一并拒绝）")
        readOnly.onChange = { assistant.isReadOnly = $0 }
        newChat.toolTip = String(localized: "新对话")
        history.onSelect = { assistant.load($0) }
        history.onNew = { assistant.newChat() }
        history.onDelete = { assistant.delete($0) }
        let close = UDIconButtonView(systemImage: "xmark", side: 26, accessibilityName: String(localized: "关闭助手"), onPress: { assistant.isPresented = false })
        close.toolTip = String(localized: "关闭助手（⇧⌘I）")

        let title = UDLabel(String(localized: "助手"), style: .emphasis, lines: 1, yieldsWidth: true)
        title.markAsHeading()
        let header = UDDialogStack.row([UDSymbolView(AssistantSymbol.outline, size: 13), title, readOnlyRow, history, newChat, close], spacing: UD.Space.sm)
        let rule = BorderLineView()
        for view in [header, rule, content] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: topAnchor), header.heightAnchor.constraint(equalToConstant: 40),
            header.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.md), header.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.md),
            rule.topAnchor.constraint(equalTo: header.bottomAnchor), rule.heightAnchor.constraint(equalToConstant: 1),
            rule.leadingAnchor.constraint(equalTo: leadingAnchor), rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            content.topAnchor.constraint(equalTo: rule.bottomAnchor), content.leadingAnchor.constraint(equalTo: leadingAnchor),
            content.trailingAnchor.constraint(equalTo: trailingAnchor), content.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
        observations = [
            UDObservation(reading: { assistant.desiredKey }, apply: { _ in assistant.ensureSession() }),
            UDObservation(reading: { (assistant.session, assistant.unavailableReason, assistant.isReadOnly) }, apply: { [weak self] in self?.show(session: $0.0, reason: $0.1, isReadOnly: $0.2) }),
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func show(session: AgentRuntimeSession<GitAgentContext>?, reason: String?, isReadOnly: Bool) {
        readOnlyRow.isHidden = assistant.repository == nil
        readOnly.isOn = isReadOnly
        newChat.isEnabled = session != nil
        history.scopeID = assistant.scopeID
        let id = session.map { ObjectIdentifier($0) }
        guard shown != .some(id) || (session == nil && reason != shownReason) else { return }
        shown = .some(id)
        shownReason = reason
        content.subviews.forEach { $0.removeFromSuperview() }
        content.pin(session.map(makePanel) ?? makeUnavailable(reason))
    }

    private func makePanel(_ session: AgentRuntimeSession<GitAgentContext>) -> NSView {
        let panel = UDAgentPanelView(session: session, approvals: assistant.approvals, text: AssistantPanel.text)
        panel.makeMessage = { AssistantMessageView() }
        panel.toolbarItems = AssistantModelControls.make(ai: assistant.hub.ai, openAISettings: openAISettings)
        return panel
    }

    private func makeUnavailable(_ reason: String?) -> NSView {
        PlaceholderView(symbol: AssistantSymbol.outline, symbolColor: UDNSColor.text3, title: reason ?? String(localized: "助手暂时不可用"), titleStyle: .body, titleColor: UDNSColor.text2,
                        button: UDButtonView(String(localized: "打开设置"), style: .secondary, onPress: openAISettings))
    }
}

/// 助手的一段回复：缺省的只认行内语法，标题、列表、代码块、表格会原样露出 `##` / `-`，换成 PR 正文同一套块级排版。
private final class AssistantMessageView: NSView, UDAgentMessageRendering {
    private let body = MarkdownBodyView()
    private lazy var height = heightAnchor.constraint(equalToConstant: 0)

    init() {
        super.init(frame: .zero)
        pin(body)
        height.isActive = true
        body.onChange = { [weak self] in self?.measure() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ markdown: String, isStreaming: Bool) { body.show(markdown, onOpen: nil) }

    override func layout() {
        super.layout()
        measure()
    }

    private func measure() {
        guard bounds.width > 0 else { return }
        let value = body.height(width: bounds.width)
        if height.constant != value { height.constant = value }
    }
}

/// 助手输入区工具栏：模型下拉 + 思考深度下拉（uAppKit 的 `UDComposerModelMenuView` / `UDComposerEffortMenuView`，
/// 与 uTerm / uTable 同一套）。窄面板里先截短模型名、思考深度再只剩图标，由控件自己处理。
///
/// - 模型下拉列出全部模型服务的可用模型（按服务分组、可搜索），选中写回 uGit 本地的选择（`AIServices.select`），
///   会话随 `AssistantModel.desiredKey` 重建、聊天记录接续。打开时刷新过期的列表。
/// - 思考深度只在当前模型支持时出现；按「服务 + 模型」记在本机，下一次请求就生效。
enum AssistantModelControls {
    static func make(ai: AIServices, openAISettings: @escaping () -> Void) -> [NSView] {
        let models = ObservedModelMenu(ai: ai, openAISettings: openAISettings)
        let effort = ObservedEffortMenu(ai: ai)
        // 输入区一出现就刷新过期的列表：等点开再拉，第一次只看得到「加载中」。
        ai.refreshModels()
        return [models, effort]
    }

    private final class ObservedModelMenu: NSView {
        private var observation: UDObservation?

        init(ai: AIServices, openAISettings: @escaping () -> Void) {
            func state() -> UDComposerModelMenuView.State {
                .init(label: AIModelMenu.label(ai), help: AIModelMenu.help(ai), groups: AIModelMenu.groups(ai), selection: AIModelMenu.selection(ai), isRefreshing: ai.catalog.isRefreshing)
            }
            let control = UDComposerModelMenuView(state: state())
            control.onOpen = { ai.refreshModels() }
            control.onRefresh = { ai.refreshModels(force: true) }
            control.actions = [UDModelPickerAction(title: String(localized: "管理模型服务…"), systemImage: "slider.horizontal.3", action: openAISettings)]
            control.onSelect = { AIModelMenu.select($0, in: ai) }
            super.init(frame: .zero)
            pin(control)
            observation = UDObservation(reading: state, apply: { [weak control] in control?.state = $0 })
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }

    private final class ObservedEffortMenu: NSView {
        private var observation: UDObservation?

        init(ai: AIServices) {
            let control = UDComposerEffortMenuView(options: [], selection: nil)
            control.onSelect = { ai.setReasoningEffort($0.flatMap(AgentReasoningEffort.init(rawValue:))) }
            super.init(frame: .zero)
            pin(control)
            observation = UDObservation(reading: { (ai.reasoningSupport.map(AIModelMenu.effortOptions) ?? [], ai.reasoningEffort?.rawValue) }, apply: { [weak self, weak control] options, selection in
                control?.options = options
                control?.selection = selection
                self?.isHidden = options.isEmpty
            })
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
    }
}
