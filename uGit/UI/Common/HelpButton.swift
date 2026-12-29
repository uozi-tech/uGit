import SwiftUI
import UAppKitBridge
import UDesignKit

/// 「?」说明按钮：悬停变亮并给出系统提示，点开是一张说明浮层（再点或点别处收起）。
/// 用在设置项、筛选控件旁边，替代只挂 `.help` 的静态图标——后者点了没反应，旁边有按钮时悬停也常被吃掉。
struct HelpButton: View {
    let title: String
    let message: String

    @State private var showsPanel = false
    @State private var hovering = false

    var body: some View {
        Button { showsPanel.toggle() } label: {
            Image(systemName: "questionmark.circle")
                .font(UD.font(12))
                .foregroundStyle(hovering || showsPanel ? UD.text2 : UD.text3)
                .frame(width: 22, height: 22)
                .contentShape(Rectangle())
        }
        .buttonStyle(.udPlain)
        .hoverGated { hovering = $0 }
        .udHelp(title)
        .accessibilityHint(String(localized: "显示说明"))
        .anchoredPanel(isPresented: $showsPanel, gap: 6, alignment: .leading) { _ in
            VStack(alignment: .leading, spacing: UD.Space.xs) {
                Text(title)
                    .font(UD.font(12.5, weight: .semibold))
                    .foregroundStyle(UD.text)
                Text(message)
                    .font(UD.font(12))
                    .foregroundStyle(UD.text2)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(UD.Space.lg)
            .frame(width: 300, alignment: .leading)
            .background { RoundedRectangle(cornerRadius: 9).fill(UD.overlay) }
            .overlay { RoundedRectangle(cornerRadius: 9).strokeBorder(UD.border, lineWidth: 1) }
            .accessibilityElement(children: .combine)
        }
    }
}
