import AgentKit
import AgentProviders
import AppKit
import SwiftUI
import UDesignKit

/// 设置 › AI：共享的模型服务（增删改、API Key、测试连接）、uGit 本机用哪个模型、提交信息提示词。
struct AISettingsView: View {
    let ai: AIServices

    @State private var editing: EditorTarget?
    @State private var deletion: ProviderSnapshot?
    @State private var note = DialogState<String?>(nil)

    /// 正在编辑的对象：新建（带预置）或已有的一条。
    struct EditorTarget: Identifiable {
        let id: UUID
        let draft: ProviderDraft
        let isNew: Bool
    }

    var body: some View {
        SettingsPage(make: makePage)
            .overlay { modals }
            .onAppear {
                ai.reload()   // 连同各 provider 有没有 Key 一起重查
                ai.refreshModels()
            }
    }

    private func makePage() -> SettingsPageView {
        let (ai, note) = (ai, note)
        let providers = SettingsRowList<[ProviderRowKey]>(UDSettingsGroupView(title: String(localized: "模型服务"), rows: []))
        let addRow = makeAddRow()
        let modelRow = UDSettingsRowView(String(localized: "模型"), trailing: HostedControlView(ModelDropdown(ai: ai)))
        let prompt = CommitPromptView(ai: ai)
        return SettingsPageView(
            title: String(localized: "AI"),
            subtitle: String(localized: "模型服务与 uTerm、uTable 共享（经 iCloud 同步，API Key 存在 iCloud 钥匙串）；uGit 用哪个模型只记在本机。"),
            sections: [
                providers.group,
                UDSettingsGroupView(title: String(localized: "uGit 使用的模型"), rows: [modelRow], footer: String(localized: "生成提交说明与内置助手共用此模型。")),
                prompt,
            ]
        ) {
            providers.group.footer = note.value ?? ai.syncFallbackReason
                ?? String(localized: "删除服务会同时删除它在钥匙串中的 API Key，uTerm、uTable 中也会一并消失。")
            let keys = ai.providers.map { ProviderRowKey(provider: $0, hasKey: ai.hasKey(for: $0.id), isActive: ai.activeProvider?.id == $0.id) }
            providers.update(keys) {
                let empty = UDSettingsEmptyRowView(symbol: AssistantSymbol.outline, text: String(localized: "还没有模型服务。用下面的「添加服务」新增一个。"))
                return (keys.isEmpty ? [empty] : keys.map(providerRow)) + [addRow]
            }
            modelRow.hint = ai.configurationIssue?.description
        }
    }

    // MARK: - 模型服务

    private func providerRow(_ key: ProviderRowKey) -> NSView {
        let provider = key.provider
        var parts = [provider.summary]
        if !key.hasKey, !AIConfiguration.isLocal(provider.endpoint) { parts.append(String(localized: "未保存 API Key")) }
        if key.isActive { parts.append(String(localized: "uGit 正在使用")) }
        return UDSettingsListRowView(
            icon: .monogram(String(provider.name.prefix(1)).uppercased()), tint: UDNSColor.accentInk,
            title: provider.name.isEmpty ? String(localized: "未命名") : provider.name, subtitle: parts.joined(separator: " · "),
            trailing: [UDDialogStack.row([
                UDButtonView(String(localized: "编辑…"), style: .secondary, height: 28) {
                    editing = EditorTarget(id: provider.id, draft: ProviderDraft(provider), isNew: false)
                },
                UDMoreButtonView(help: String(localized: "更多操作")) {
                    [UDMenuItem(label: String(localized: "删除"), systemImage: "trash", danger: true) { deletion = provider }]
                },
            ], spacing: UD.Space.xs)])
    }

    private func makeAddRow() -> NSView {
        func add(_ draft: ProviderDraft) { editing = EditorTarget(id: UUID(), draft: draft, isNew: true) }
        let menu = UDDropdownMenu(width: 220, alignment: .trailing) {
            ProviderPreset.all.map { preset in UDMenuItem(label: preset.name) { add(ProviderDraft(preset: preset)) } }
                + [UDMenuItem(label: String(localized: "自定义…"), systemImage: "slider.horizontal.3") { add(ProviderDraft()) }]
        }
        let button = UDButtonView(String(localized: "添加服务"), style: .secondary, systemImage: "plus", height: 28)
        button.onPress = { [weak button] in button.map(menu.toggle(from:)) }
        return UDSettingsRowView(String(localized: "添加服务"), hint: String(localized: "从常用服务开始，之后可以改任何字段。"), trailing: button)
    }

    // MARK: - 弹层

    @ViewBuilder
    private var modals: some View {
        if let target = editing {
            ProviderEditorSheet(ai: ai, target: target) { editing = nil }
                .id(target.id)
        } else if let provider = deletion {
            AppKitConfirmModal(
                title: String(localized: "删除模型服务「\(provider.name)」？"),
                message: String(localized: "服务与它的 API Key 会从 iCloud 删除，uTerm、uTable 里也一并消失。这一步不能撤销。"),
                confirmTitle: String(localized: "删除"),
                onCancel: { deletion = nil },
                onConfirm: {
                    note.value = ai.delete(provider.id).map { String(localized: "已删除，但钥匙串中的 API Key 未能删除：\($0)") }
                    deletion = nil
                }
            )
        }
    }
}

/// 一行模型服务要显示的内容；没变就不重建那几行（iCloud 合并时常常整份重读）。
private struct ProviderRowKey: Equatable {
    let provider: ProviderSnapshot
    let hasKey: Bool
    let isActive: Bool
}

/// 「提交说明」提示词。不进设置卡片：输入框自带填充底，本身就是一块输入区，再套一层卡片描边就成了「框里套框」。
/// 标题、间距、脚注照 `UDSettingsGroupView` 的排法。
private final class CommitPromptView: NSView {
    private var observation: UDObservation?

    init(ai: AIServices) {
        super.init(frame: .zero)
        let prompt = UDTextAreaView(placeholder: String(localized: "自定义提示词（可选）"), text: ai.commitPrompt, minHeight: 72, maxHeight: 180) { ai.commitPrompt = $0 }
        let reset = UDButtonView(String(localized: "恢复默认"), style: .ghost, height: 24) { ai.commitPrompt = "" }
        let note = UDLabel(String(localized: "留空使用默认提示词（中文 Conventional Commits）。可以用占位符 [将你的 git diff 粘贴到这里] 指定 diff 的位置，否则附在末尾。"),
                           style: .note, color: UDNSColor.text3, yieldsWidth: true)
        let footer = UDDialogStack.row([note, reset], spacing: UD.Space.sm)
        footer.alignment = .top
        pin(UDDialogStack.group([UDLabel(String(localized: "提交说明"), style: .emphasis), prompt, footer], spacing: 8))
        observation = UDObservation {
            prompt.text = ai.commitPrompt
            reset.isHidden = ai.commitPrompt.isEmpty
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 行尾的模型下拉。面板（`UDModelPicker`）还是 SwiftUI。
private struct ModelDropdown: View {
    let ai: AIServices

    var body: some View {
        UDDropdown(anchor: .trailing, becomesKey: true) { open in
            HStack(spacing: 8) {
                Text(currentModelLabel)
                    .udTextStyle(.body)
                    .foregroundStyle(UD.text)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(UD.text3)
            }
            .padding(.horizontal, 10)
            .frame(height: 28)
            .background { RoundedRectangle(cornerRadius: 7, style: .continuous).fill(open ? UD.button2Hover : UD.button2) }
            .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
        } content: {
            ModelPickerContent(ai: ai)
        }
        .disabled(ai.providers.isEmpty)
        .accessibilityLabel(Text("模型"))
    }

    private var currentModelLabel: String {
        guard let provider = ai.activeProvider else { return String(localized: "未配置") }
        let model = ai.activeModel
        return model.isEmpty ? String(localized: "\(provider.name) · 选择模型") : "\(provider.name) · \(model)"
    }
}

/// 模型下拉：全部服务的模型列表（从端点实时拉，缓存在本机）。分组规则与助手输入区同一份（`AIModelMenu`）。
private struct ModelPickerContent: View {
    let ai: AIServices

    var body: some View {
        UDModelPicker(
            groups: AIModelMenu.groups(ai),
            selection: AIModelMenu.selection(ai),
            isRefreshing: ai.catalog.isRefreshing,
            onRefresh: { ai.refreshModels(force: true) }
        ) { item in
            AIModelMenu.select(item, in: ai)
        }
        .onAppear { ai.refreshModels() }
    }
}

/// 新建 / 编辑一条模型服务：名称、类型、Base URL、API Key、测试连接（uAppKit `ProviderEditorForm`）。
struct ProviderEditorSheet: View {
    let ai: AIServices
    let target: AISettingsView.EditorTarget
    let onClose: () -> Void
    @State private var model: ProviderEditorModel

    init(ai: AIServices, target: AISettingsView.EditorTarget, onClose: @escaping () -> Void) {
        self.ai = ai
        self.target = target
        self.onClose = onClose
        _model = State(initialValue: ProviderEditorModel(providerID: target.id, draft: target.draft, secrets: ai.store.secrets))
    }

    var body: some View {
        AppKitModal(id: target.id, width: 460, onDismiss: onClose) {
            let close = UDIconButtonView(systemImage: "xmark", side: 24, onPress: onClose)
            close.toolTip = String(localized: "关闭")
            close.setAccessibilityLabel(String(localized: "关闭"))
            let heading = UDLabel(target.isNew ? String(localized: "添加模型服务") : String(localized: "编辑模型服务"), style: UDDialogStack.titleStyle)
            return UDDialogStack(rows: [
                UDDialogStack.row([heading, UDDialogStack.spacer(), close]),
                ProviderEditorFormView(model: model, requiresAPIKey: { !AIConfiguration.isLocal(model.draft.endpoint) }, onSave: save),
            ])
        }
    }

    private func save(_ draft: ProviderDraft) {
        if model.canSaveKey {
            model.saveKey()
            // Key 直接写进钥匙串，provider 快照不变：告诉助手配置可能变了（否则它一直拿着旧 Key / 停在「还没有 Key」）。
            ai.credentialsDidChange()
        }
        if target.isNew {
            _ = try? ai.add(draft, id: target.id)
        } else {
            ai.update(target.id, with: draft)
        }
        ai.refreshModels(force: true)
        onClose()
    }
}
