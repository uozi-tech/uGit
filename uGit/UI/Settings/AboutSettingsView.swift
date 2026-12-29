import AppKit
import SwiftUI
import UDesignKit

/// 设置 › 关于（同 uTable / uTerm）：图标、版本与构建号、检查更新与自动检查开关、版权。
/// 系统的「关于 uGit」面板不再使用：app 菜单的「关于 uGit」（`AboutCommands`）直接打开这一页。
struct AboutSettingsView: View {
    /// 自动更新；测试里可以不给（「更新」组就不显示）。
    var updater: SoftwareUpdater? = nil

    var body: some View {
        SettingsPage(make: makePage)
    }

    private func makePage() -> SettingsPageView {
        func centered(_ views: [NSView], spacing: CGFloat, top: CGFloat, bottom: CGFloat = 0) -> NSView {
            let stack = NSStackView(views: views)
            stack.orientation = .vertical
            stack.alignment = .centerX
            stack.spacing = spacing
            stack.edgeInsets = NSEdgeInsets(top: top, left: 0, bottom: bottom, right: 0)
            return stack
        }
        func value(_ text: String) -> UDLabel {
            let label = UDLabel(text, style: .code, color: UDNSColor.text2, lines: 1)
            label.isSelectable = true
            return label
        }
        let header = centered([
            AboutLogoView(), UDLabel("uGit", style: .page), UDLabel(String(localized: "原生 macOS Git 客户端"), color: UDNSColor.text3),
        ], spacing: UD.Space.sm, top: UD.Space.xl, bottom: UD.Space.md)
        var sections = [header, UDSettingsGroupView(title: String(localized: "版本"), rows: [
            UDSettingsRowView(String(localized: "版本"), trailing: value(Self.version)),
            UDSettingsRowView(String(localized: "构建"), trailing: value(Self.build)),
        ])]
        let updater = updater
        let check = UDButtonView(String(localized: "检查"), style: .secondary, height: 28) { updater?.checkForUpdates() }
        let checkRow = UDSettingsRowView(String(localized: "检查更新"), trailing: check)
        let automatic = UDToggleView { updater?.setAutomaticallyChecksForUpdates($0) }
        if updater != nil {
            sections.append(UDSettingsGroupView(title: String(localized: "更新"), rows: [
                checkRow,
                UDSettingsRowView(String(localized: "自动检查更新"), hint: String(localized: "每 4 小时在后台检查一次，有新版本时弹窗询问是否安装。"), trailing: automatic),
            ]))
        }
        sections.append(centered([UDLabel(String(localized: "© \(Self.thisYear) 柚子星云科技（深圳）有限公司"), style: .label, color: UDNSColor.text4)], spacing: 0, top: 32))
        return SettingsPageView(sections: sections) {
            guard let updater else { return }
            checkRow.hint = updater.availability.disabledReason
            check.isEnabled = updater.isCheckMenuEnabled
            automatic.isOn = updater.automaticallyChecksForUpdates
            automatic.isEnabled = updater.isActive
        }
    }

    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
    static var build: String { Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "?" }
    static var thisYear: String { String(Calendar(identifier: .gregorian).component(.year, from: Date())) }
}

/// 图标用满出血的原图自己裁圆角（同 uTable 欢迎页 / uTerm 的 ULogo）：`NSApp.applicationIconImage`
/// 带系统加的外圈留白和投影，放在设置页里显得糊、重。米色底在浅色页上边缘发虚，补一圈细描边
/// 和很淡的投影。
private final class AboutLogoView: NSView {
    private static let side: CGFloat = 96
    private let picture = NSImageView()

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.shadowColor = .black
        layer?.shadowOpacity = 0.08
        layer?.shadowRadius = 6
        layer?.shadowOffset = CGSize(width: 0, height: -2)
        picture.image = NSImage(named: "AboutLogo")
        picture.imageScaling = .scaleProportionallyUpOrDown
        picture.wantsLayer = true
        picture.layer?.cornerRadius = 22
        picture.layer?.cornerCurve = .continuous
        picture.layer?.masksToBounds = true
        picture.layer?.borderWidth = 0.5
        pin(picture)
        picture.setAccessibilityElement(false)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: Self.side), heightAnchor.constraint(equalToConstant: Self.side)])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() { picture.layer?.borderColor = NSColor(UD.border).cgColor }
}
