import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 48pt 图标导航轨（分区方案 v3.3）：坐在画布上，无底色、无边线。
///
/// 选中 = 实心符号 + `UD.accentInk` + `UD.rowSelected` 底；未选中 = 描边符号 + text3，悬停
/// `UD.panelHover`。页顺序 = `WorkspaceSection.allCases`（更改 / 历史 / 分支 / 储藏 / PR / Issue / 图谱 / 工作树 / 配置，
/// ⌘1–⌘9），菜单「前往」用同一张表，两边不会对不上。
struct NavRail: View {
    let window: WindowModel
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        AppKitPane { NavRailView(window: window, openSettings: { openSettings() }) }
            .frame(width: UD.Layout.railWidth)
    }
}

final class NavRailView: NSView {
    private var observation: UDObservation?

    init(window: WindowModel, openSettings: @escaping () -> Void) {
        super.init(frame: .zero)
        let buttons = WorkspaceSection.allCases.map { section in
            let button = UDRailButtonView(section.title, symbol: section.symbol.outline, selectedSymbol: section.symbol.filled) { window.selectSection(section) }
            button.toolTip = String(localized: "\(section.title)（⌘\(String(section.shortcut))）")
            return button
        }
        let settings = UDRailButtonView(String(localized: "设置"), symbol: "gearshape", onPress: openSettings)
        settings.toolTip = String(localized: "设置（⌘,）")
        let sections = NSStackView(views: buttons)
        sections.orientation = .vertical
        sections.spacing = 6
        for view in [sections, settings] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            view.centerXAnchor.constraint(equalTo: centerXAnchor).isActive = true
        }
        NSLayoutConstraint.activate([
            sections.topAnchor.constraint(equalTo: topAnchor, constant: 4), settings.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -8),
        ])
        observation = UDObservation {
            let enabled = window.repository != nil
            for (section, button) in zip(WorkspaceSection.allCases, buttons) {
                button.isEnabled = enabled
                button.isSelected = window.section == section
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
