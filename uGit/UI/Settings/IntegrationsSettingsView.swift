import AppKit
import SwiftUI
import UDesignKit
import UniformTypeIdentifiers

/// 设置 › 集成：外部编辑器与终端（对应 GitHub Desktop 的「Integrations」）。
///
/// 选择存在 `DefaultsKey.integrationEditor` / `integrationTerminal`（`ExternalAppChoice.rawValue`），走
/// `defaultAppStorage`：App 里是 `.standard`，`ExternalAppIntegration` 读的也是它；测试注入私有 suite。
struct IntegrationsSettingsView: View {
    let integration: ExternalAppIntegration
    /// 选「其他应用…」时弹的面板；测试换成直接返回一个 `.app`。
    var pickApplication: @MainActor (ExternalAppRole) -> URL? = IntegrationsSettingsView.runApplicationPanel

    @AppStorage(DefaultsKey.integrationEditor) private var editor: ExternalAppChoice = .automatic
    @AppStorage(DefaultsKey.integrationTerminal) private var terminal: ExternalAppChoice = .automatic

    var body: some View {
        SettingsPage(tracking: [editor, terminal], make: makePage)
    }

    private func makePage() -> SettingsPageView {
        let groups = [makeGroup(.editor, selection: $editor), makeGroup(.terminal, selection: $terminal)]
        return SettingsPageView(
            title: String(localized: "集成"),
            subtitle: String(localized: "「在编辑器中打开」（⇧⌘A）与「在终端中打开」（⌃`）使用的应用。"),
            sections: groups.map(\.view)
        ) { for group in groups { group.update() } }
    }

    private func makeGroup(_ role: ExternalAppRole, selection: Binding<ExternalAppChoice>) -> (view: NSView, update: () -> Void) {
        let apps = integration.availableApps(role)
        let picker = UDPickerView(selection: selection.wrappedValue, options: [], menuWidth: 260, menuAlignment: .trailing) { selection.wrappedValue = $0 }
        let row = UDSettingsRowView(Self.rowLabel(role), trailing: picker)
        let choose = UDButtonView(String(localized: "选择应用…"), style: .secondary, height: 28) {
            if let url = pickApplication(role) { selection.wrappedValue = .custom(path: url.path) }
        }
        let missing = UDSettingsNoteView(tone: .warning, text: Self.noneDetected(role))
        let group = UDSettingsGroupView(title: Self.groupTitle(role), rows: [
            row,
            UDSettingsRowView(String(localized: "其他应用"), hint: String(localized: "列表中没有的应用：选择一个 .app，打开时将仓库目录或文件交给它。"), trailing: choose),
            missing,
        ], footer: Self.footer(role))
        return (group, {
            let choice = selection.wrappedValue
            picker.options = options(role, apps: apps, choice: choice)
            picker.selection = choice
            row.hint = hint(role, apps: apps, choice: choice)
            missing.isHidden = resolved(role, apps: apps, choice: choice) != nil
        })
    }

    /// 选项：自动（第一个检测到的）+ 检测到的已知应用 + 当前的自选 / 未安装项。
    private func options(_ role: ExternalAppRole, apps: [ExternalApp], choice: ExternalAppChoice) -> [(value: ExternalAppChoice, label: String)] {
        var options: [(value: ExternalAppChoice, label: String)] = [(
            .automatic,
            apps.first.map { String(localized: "自动（\($0.name)）") } ?? String(localized: "自动（未检测到）")
        )]
        options += apps.map { ($0.choice, $0.name) }
        if !options.contains(where: { $0.value == choice }) {
            switch choice {
            case .automatic:
                break
            case .bundle(let identifier):
                let name = ExternalAppCatalog.definitions(for: role).first { $0.bundleIdentifiers.contains(identifier) }?.name ?? identifier
                options.append((choice, String(localized: "\(name)（未安装）")))
            case .custom(let path):
                let url = URL(fileURLWithPath: path)
                let name = ExternalAppIntegration.displayName(of: url)
                options.append((choice, integration.app(for: choice, role: role) == nil ? String(localized: "\(name)（找不到）") : name))
            }
        }
        return options
    }

    private func hint(_ role: ExternalAppRole, apps: [ExternalApp], choice: ExternalAppChoice) -> String? {
        guard let app = resolved(role, apps: apps, choice: choice) else {
            return choice == .automatic ? nil : String(localized: "所选应用已不存在，打开时会提示；请另选一个或改回「自动」。")
        }
        return RepositoryListItem.abbreviatingHome(app.url.path)
    }

    /// 当前选择对应的应用。自动 = 检测到的第一个（不再查一遍 LaunchServices）。
    private func resolved(_ role: ExternalAppRole, apps: [ExternalApp], choice: ExternalAppChoice) -> ExternalApp? {
        choice == .automatic ? apps.first : integration.app(for: choice, role: role)
    }

    private static func groupTitle(_ role: ExternalAppRole) -> String {
        switch role {
        case .editor: String(localized: "外部编辑器")
        case .terminal: String(localized: "终端")
        }
    }

    private static func rowLabel(_ role: ExternalAppRole) -> String {
        switch role {
        case .editor: String(localized: "编辑器")
        case .terminal: String(localized: "终端")
        }
    }

    private static func footer(_ role: ExternalAppRole) -> String {
        switch role {
        case .editor:
            String(localized: "仓库菜单、仓库列表与文件的右键菜单、冲突面板都用它打开。按 bundle id 检测已安装的 VS Code、Cursor、Zed、Sublime Text、Xcode、JetBrains IDE、Nova、BBEdit 等。")
        case .terminal:
            String(localized: "在仓库目录中打开终端窗口。支持 Terminal、iTerm2、Ghostty、Warp、uTerm、kitty、Alacritty、WezTerm 等。")
        }
    }

    private static func noneDetected(_ role: ExternalAppRole) -> String {
        switch role {
        case .editor: String(localized: "没有检测到已知的编辑器，用「选择应用…」指定一个。")
        case .terminal: String(localized: "没有检测到已知的终端，用「选择应用…」指定一个。")
        }
    }

    static func runApplicationPanel(_ role: ExternalAppRole) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = String(localized: "选择")
        panel.message = role == .editor ? String(localized: "选择用来打开仓库与文件的编辑器") : String(localized: "选择用来打开仓库目录的终端")
        return panel.runModal() == .OK ? panel.url : nil
    }
}
