import SwiftUI
import UDesignKit

/// 可拖宽的栏（U15）。各页的固定宽侧栏用 `.resizablePane(.xxx)` 代替 `.frame(width:)` + `UDPaneDivider()`：
/// 栏本身按持久化的宽度排，右侧（或左侧）跟一条可拖的分隔线。
///
/// 宽度存在 `UserDefaults`（`PaneWidth.defaultsKey`），拖动中只改本地状态，松手才写一次。
enum PaneWidth: String, CaseIterable {
    case changesList
    case historyList
    case historyDetail
    case branchesList
    case stashList
    case graphList
    case graphDetail
    /// 提交详情（`CommitInspector`）里改动文件那一列，图谱页与分支页共用。
    case commitFiles
    case worktreesList
    /// 工作树页详情「提交」标签的提交表格。
    case worktreeCommits
    /// 工作树页详情「图谱」标签的图谱表格。
    case worktreeGraph
    case configForm
    /// 清理窗口的分支 / 工作树列表。
    case cleanupList

    /// 偏好键。值一旦发布就不改（改了用户的设置就丢了）；待并进 `DefaultsKey` 表（U27）。
    var defaultsKey: String {
        switch self {
        case .changesList: DefaultsKey.paneWidthChangesList
        case .historyList: DefaultsKey.paneWidthHistoryList
        case .historyDetail: DefaultsKey.paneWidthHistoryDetail
        case .branchesList: DefaultsKey.paneWidthBranchesList
        case .stashList: DefaultsKey.paneWidthStashList
        case .graphList: DefaultsKey.paneWidthGraphList
        case .graphDetail: DefaultsKey.paneWidthGraphDetail
        case .commitFiles: DefaultsKey.paneWidthCommitFiles
        case .worktreesList: DefaultsKey.paneWidthWorktreesList
        case .worktreeCommits: DefaultsKey.paneWidthWorktreeCommits
        case .worktreeGraph: DefaultsKey.paneWidthWorktreeGraph
        case .configForm: DefaultsKey.paneWidthConfigForm
        case .cleanupList: DefaultsKey.paneWidthCleanupList
        }
    }

    var defaultWidth: Double {
        switch self {
        case .changesList, .branchesList, .stashList: 320
        case .historyList: 340
        case .historyDetail, .graphDetail: 300
        case .commitFiles: 280
        case .graphList: 620
        // 详情有了提交 / 图谱标签后列表让出宽度（已存过宽度的用户不受影响）。
        case .worktreesList: 320
        case .worktreeCommits: 340
        case .worktreeGraph: 480
        case .configForm: 420
        case .cleanupList: 520
        }
    }

    var range: ClosedRange<Double> {
        switch self {
        case .graphList: 360...1400
        case .worktreeGraph: 300...1200
        case .historyDetail, .graphDetail: 220...520
        case .commitFiles: 200...520
        case .cleanupList: 360...900
        default: 220...640
        }
    }

    /// 空间不够时一栏最多被压到这么窄（拖动的下限仍是 `range`）。
    nonisolated static let compressedMinimum: CGFloat = 180

    func clamped(_ width: Double) -> Double {
        min(max(width, range.lowerBound), range.upperBound)
    }
}

extension View {
    /// 把这一栏的宽度交给 `pane` 管，并在 `edge` 一侧放可拖的分隔线。
    func resizablePane(_ pane: PaneWidth, edge: HorizontalEdge = .trailing) -> some View {
        modifier(ResizablePaneModifier(pane: pane, edge: edge))
    }
}

private struct ResizablePaneModifier: ViewModifier {
    let pane: PaneWidth
    let edge: HorizontalEdge
    @AppStorage private var stored: Double
    @State private var live: Double?
    @State private var base: Double?

    init(pane: PaneWidth, edge: HorizontalEdge) {
        self.pane = pane
        self.edge = edge
        _stored = AppStorage(wrappedValue: pane.defaultWidth, pane.defaultsKey)
    }

    func body(content: Content) -> some View {
        let divider = ResizablePaneDivider(
            pane: pane,
            persisted: $stored,
            live: $live,
            base: $base,
            sign: edge == .trailing ? 1 : -1
        )
        // 存的宽度是上限不是死宽度：窗口窄（或右侧开着助手面板）时这一栏先让出地方，最窄到
        // `PaneWidth.compressedMinimum`。`layoutPriority(1)`：HStack 先给兄弟栏留够它们的最小宽，再把余下的给这一栏。
        HStack(spacing: 0) {
            if edge == .leading { divider }
            content.frame(minWidth: PaneWidth.compressedMinimum, maxWidth: live ?? pane.clamped(stored))
            if edge == .trailing { divider }
        }
        .layoutPriority(1)
    }
}

/// 栏间 1pt 竖线 + 骑在线上的 7pt 拖拽命中区。悬停 / 拖动时淡入一条 3pt 的浅强调色（`UDPaneDividerHighlight`；1pt 太细、看不出
/// 能拖）；粗线只画在 overlay 里，布局仍按 1pt 算，两侧的栏不会跟着挤动。
///
/// 照搬 uTable `WidthDragGrip`（`6834bec` `f9dd039`）。**待上收 uAppKit**：做成可拖的 `UDPaneDivider`，
/// 三个 App 共用（见 `docs/ux-lessons.md` §4）。
struct ResizablePaneDivider: View {
    let pane: PaneWidth
    @Binding var persisted: Double
    @Binding var live: Double?
    @Binding var base: Double?
    let sign: Double

    @State private var hovering = false

    var body: some View {
        Rectangle().fill(UD.border).frame(width: 1)
            .overlay {
                UDPaneDividerHighlight(.vertical, active: hovering || live != nil)
            }
            .overlay {
                Color.clear
                    .frame(width: 7)
                    .frame(maxHeight: .infinity)
                    .contentShape(Rectangle())
                    .pointerStyle(.columnResize)
                    .onHover { hovering = $0 }
                    .gesture(
                        // `.global` 是关键：手柄就在它调整的 HStack 里，用本地坐标时 translation 每帧都对着
                        // 一个跟着光标滑动的框量，宽度在 base 和 base+delta 之间来回跳，三栏一起闪。
                        DragGesture(minimumDistance: 1, coordinateSpace: .global)
                            .onChanged { drag in
                                if base == nil { base = pane.clamped(persisted) }
                                live = pane.clamped((base ?? persisted) + sign * Double(drag.translation.width))
                            }
                            .onEnded { _ in
                                if let final = live { persisted = final }
                                live = nil
                                base = nil
                            }
                    )
            }
            .accessibilityElement()
            .accessibilityLabel(String(localized: "调整栏宽"))
            .accessibilityValue("\(Int(live ?? pane.clamped(persisted)))")
            .accessibilityIdentifier("pane-divider:\(pane.rawValue)")
            .accessibilityAdjustableAction { direction in
                // 键盘 / 辅助功能：每次 ±20pt，直接持久化。
                let step = direction == .increment ? 20.0 : -20.0
                persisted = pane.clamped(pane.clamped(persisted) + step)
            }
    }
}
