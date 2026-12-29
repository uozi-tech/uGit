import SwiftUI
import UControlKit
import UDesignKit

/// 设置窗口（U28）：左侧栏 + 右侧页面，两边都是 AppKit（`SettingsSidebarView` / `SettingsPageView`），页面用 uAppKit 的 `UDSettings…View` 拼，结构照 uTerm（通用 / Git / 集成 / 账号 / AI / 命令行与技能 / 关于）。
struct SettingsRoot: View {
    /// 页签。`rawValue` 存在 `tabKey` 里（记住上次打开的页），**已有的值不改**：`git`、`accounts` 是 M1 / M3 就有的。
    enum Tab: String, CaseIterable, Identifiable {
        case general, git, integrations, accounts, ai, cli, about

        var id: String { rawValue }

        var title: String {
            switch self {
            case .general: String(localized: "通用")
            case .git: String(localized: "Git")
            case .integrations: String(localized: "集成")
            case .accounts: String(localized: "账号")
            case .ai: String(localized: "AI")
            case .cli: String(localized: "命令行与技能")
            case .about: String(localized: "关于")
            }
        }

        var symbol: String {
            switch self {
            case .general: "gearshape"
            case .git: "terminal"
            case .integrations: "square.on.square"
            case .accounts: "person.crop.circle"
            case .ai: AssistantSymbol.outline
            case .cli: "apple.terminal"
            case .about: "info.circle"
            }
        }
    }

    /// 当前页签。别处（例如「去设置登录」）先写这个键再打开设置窗口，就能直接落到对应页签。
    static let tabKey = DefaultsKey.settingsTab

    /// 系统通知（M6，通用页的开关打开时请求授权）；测试里可以不给。
    var notifier: AppNotifier? = nil
    let environment: GitEnvironment
    let ai: AIServices
    let control: ControlGateSettings
    let background: BackgroundServiceSettings
    let skills: SkillManagerModel
    /// 清理的偏好（「命令行与技能」页）；测试里可以不给。
    var cleanup: CleanupSettings? = nil
    /// 自动更新（「关于」页的「更新」组）；测试里可以不给。
    var updater: SoftwareUpdater? = nil
    /// 外部编辑器 / 终端（集成页的检测与自选）；测试里可以注入只查假应用的实例。
    var externalApps: ExternalAppIntegration? = nil
    /// 读写 `defaultAppStorage`：App 里是 `.standard`，测试注入私有 suite。
    @AppStorage(SettingsRoot.tabKey) private var tab: Tab = .general

    var body: some View {
        HStack(spacing: 0) {
            sidebar
            Rectangle().fill(UD.border).frame(width: 1)
            page
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(UD.bg)
                .clipped()
        }
        .frame(minWidth: 820, idealWidth: 860, minHeight: 560, idealHeight: 620)
        .background(UD.bg)
        .background { SettingsWindowChrome() }
    }

    private var sidebar: some View {
        SettingsSidebar(selection: $tab)
            .frame(width: 190)
            .background(UD.bg)
    }

    /// 当前页签的页面（测试也单独挂它量宽窄）。
    @ViewBuilder
    var page: some View {
        switch tab {
        case .general: GeneralSettingsView(notifier: notifier)
        case .git: GitSettingsView(environment: environment)
        case .integrations: IntegrationsSettingsView(integration: externalApps ?? ExternalAppIntegration())
        case .accounts: AccountsSettingsView()
        case .ai: AISettingsView(ai: ai)
        case .cli: CLISettingsView(control: control, background: background, skills: skills, cleanup: cleanup)
        case .about: AboutSettingsView(updater: updater)
        }
    }
}
