import AppKit
import SwiftUI
import UDesignKit

/// 把一页 AppKit 设置（`SettingsPageView`）铺进设置窗口。
///
/// 页面只建一次。读模型的部分由页面自己观察；读 `@AppStorage` / `@State` 的部分靠 `tracking`：把读到的值列进来，
/// 值变了 SwiftUI 重算，页面随之 `refresh()`。
struct SettingsPage: NSViewRepresentable {
    var tracking: [AnyHashable?] = []
    let make: () -> SettingsPageView

    func makeNSView(context: Context) -> SettingsPageView { make() }
    func updateNSView(_ view: SettingsPageView, context: Context) { view.refresh() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SettingsPageView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

/// 一页设置：页头 + 分组，窄了跟着缩、高了自己滚。`update` 把模型和偏好的当前值写进控件，读到的模型变了自动重跑。
final class SettingsPageView: NSView {
    private let update: () -> Void
    private var observation: UDObservation?

    init(title: String? = nil, subtitle: String? = nil, sections: [NSView], update: @escaping () -> Void = {}) {
        self.update = update
        super.init(frame: .zero)
        pin(UDSettingsPageView(title: title, subtitle: subtitle, sections: sections))
        observation = UDObservation { update() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func refresh() { update() }
}

/// 会增减的行：`key` 没变就不重建，免得按钮按到一半被换掉、焦点丢掉。
final class SettingsRowList<Key: Equatable> {
    let group: UDSettingsGroupView
    private var key: Key?

    init(_ group: UDSettingsGroupView) { self.group = group }

    func update(_ key: Key, rows: () -> [NSView]) {
        guard key != self.key else { return }
        self.key = key
        group.setRows(rows())
    }
}

/// 设置窗口的侧栏。
final class SettingsSidebarView: NSView {
    private var rows: [(tab: SettingsRoot.Tab, row: UDSidebarRowView)] = []

    var selection: SettingsRoot.Tab? {
        didSet { for (tab, row) in rows { row.isSelected = tab == selection } }
    }

    init(onSelect: @escaping (SettingsRoot.Tab) -> Void) {
        super.init(frame: .zero)
        rows = SettingsRoot.Tab.allCases.map { tab in (tab, UDSidebarRowView(tab.title, systemImage: tab.symbol) { onSelect(tab) }) }
        let list = UDDialogStack.group(rows.map(\.row), spacing: 2)
        list.translatesAutoresizingMaskIntoConstraints = false
        addSubview(list)
        NSLayoutConstraint.activate([
            list.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 10), list.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -10),
            list.topAnchor.constraint(equalTo: topAnchor, constant: 12),
        ])
        UDKeyLoop.connect(rows.map(\.row))
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

struct SettingsSidebar: NSViewRepresentable {
    @Binding var selection: SettingsRoot.Tab

    func makeNSView(context: Context) -> SettingsSidebarView { SettingsSidebarView { selection = $0 } }
    func updateNSView(_ view: SettingsSidebarView, context: Context) { view.selection = selection }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: SettingsSidebarView, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}
