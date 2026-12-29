import SwiftUI

/// 只在悬停时给 tooltip 文字（U7 / ux-lessons E3）：`NSToolTipManager` 每个滚动 tick 都全量重算全窗的 tooltip 区域，
/// 上千行每行常驻带文字的 `.help` 时这笔账很重。
///
/// 一直挂着同一个 `.help`，只换文字（不悬停时为空串，同 `WorktreeRow`）：写成
/// `if active { content.help(text) } else { content }` 会让悬停进出时整行换身份、重建，行里的 `@State`
/// （比如「…」下拉的展开状态）和平台视图跟着丢掉。E3 实测每行一个 `.help` 的开销在噪声里。
struct HoverHelp: ViewModifier {
    let text: String
    let active: Bool

    func body(content: Content) -> some View {
        content.help(active ? text : "")
    }
}
