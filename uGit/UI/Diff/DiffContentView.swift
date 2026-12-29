import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// diff 区：一行工具条（左：文件标题与 +增 −删；右：查找、空白、统一 / 并排；图片的四种看法；SVG 文本 / 图片；
/// 最右是调用方给的动作，如更改页的暂存 / 丢弃）+ 卡内凹槽（`udWell`）里显示 `DiffSlot` 的状态——自绘文本 diff、
/// 图片 diff、子模块或各种占位（LFS 指针等）。
///
/// 偏好经环境 `\.diffPreferences` 读写（默认全应用那一份）；空白模式改了就让 slot 按新模式重跑 diff。
struct DiffContentView: View {
    let slot: DiffSlot
    /// 「文件过大，仍然显示」。
    let onForceLoad: () -> Void
    var emptyHint: String = String(localized: "选择左侧的文件查看改动")
    /// 按行操作：选择同步到这里、右键菜单的动作。只读场景不传。
    var selection: DiffSelection?
    var actions: DiffLineActions?
    /// 子模块 diff 的「打开 / 更新」。只读场景（储藏）不传。
    var submoduleActions: SubmoduleDiffActions?
    var header: DiffToolbarHeader?
    /// 工具条最右的动作（更改页：暂存 / 取消暂存 / 丢弃）。窄时收成图标，文字进悬停提示与无障碍标签。
    var toolbarActions: [DiffToolbarAction] = []

    @Environment(\.diffPreferences) private var preferences
    /// ⌘F 之外的入口（工具栏放大镜）：每按一次加一，正文据此弹出查找条。
    @State private var findRequest = 0

    var body: some View {
        VStack(spacing: UD.Space.xs) {
            if header != nil || !toolbarActions.isEmpty || DiffToolbarView.hasControls(slot) {
                AppKitPane(make: { DiffToolbarView(slot: slot, preferences: preferences) },
                           update: { $0.show(.init(header: header, actions: toolbarActions, onFind: { findRequest += 1 })) })
                    .frame(height: DiffToolbarMetrics.rowHeight)
                    .id(ObjectIdentifier(slot))
            }
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .udWell()
                .overlay(alignment: .topTrailing) {
                    if slot.isExpanding || (slot.isLoading && isLoaded) {
                        ProgressView().controlSize(.mini).padding(UD.Space.sm)
                    }
                }
        }
        .onAppear {
            slot.setWhitespace(preferences.whitespace)
            slot.setTabWidth(preferences.tabWidth)
        }
        .onChange(of: preferences.whitespace) { _, mode in slot.setWhitespace(mode) }
        .onChange(of: preferences.tabWidth) { _, width in slot.setTabWidth(width) }
    }

    private var isLoaded: Bool {
        if case .loaded = slot.state { return true }
        return false
    }

    // MARK: - 内容

    @ViewBuilder
    private var content: some View {
        switch slot.state {
        case .idle:
            placeholder(systemImage: "doc.text.magnifyingglass", text: emptyHint)
        case .loading:
            ProgressView().controlSize(.small)
        case .failed(let message):
            placeholder(systemImage: "exclamationmark.triangle", text: message, tint: UDNSColor.danger)
        case .loaded(let content):
            loaded(content)
        }
    }

    /// 每种内容一个分支（`switch` 穷尽：`DiffContent` 加了 case 这里编译不过，见 `DiffContent` 的说明）。
    @ViewBuilder
    private func loaded(_ content: DiffContent) -> some View {
        switch content {
        case .text(let layout):
            DiffTextView(layout: layout, selection: selection, actions: actions, mode: preferences.viewMode,
                         syntaxHighlighting: preferences.syntaxHighlighting, findRequest: findRequest,
                         onExpand: { slot.expand($0) })
        case .image(let pair):
            AppKitPane(make: { DiffImagePaneView() }, update: { $0.show(pair, mode: preferences.imageMode) })
        case .submodule(let change):
            pane("\(change)|\(submoduleActions == nil)") { DiffSubmodulePlaceholder.make(change, actions: submoduleActions) }
        case .binary:
            placeholder(systemImage: "doc.zipper", text: String(localized: "二进制文件，无法显示文本差异"))
        case .empty:
            placeholder(systemImage: "doc", text: slot.whitespace == .none
                        ? String(localized: "没有可显示的文本改动")
                        : String(localized: "忽略空白后没有改动"))
        case .modeChanged(let old, let new):
            placeholder(systemImage: "lock.doc", text: String(localized: "文件模式由 \(old) 改为 \(new)，内容未改变"))
        case .renamed(let from, let to):
            placeholder(systemImage: "arrow.right.doc.on.clipboard", text: String(localized: "\(from) → \(to)\n文件已重命名，内容未改变"))
        case .placeholder(let info):
            pane("\(info)") {
                PlaceholderView(symbol: info.systemImage, title: info.title, titleColor: UDNSColor.text2, detail: info.detail.isEmpty ? nil : info.detail,
                                extras: info.monospacedLines.isEmpty ? [] : [UDDialogStack.group(info.monospacedLines.map(Self.monospaced), spacing: 2)])
            }
        case .tooLarge(let bytes, let lines):
            pane("\(bytes)|\(lines)|\(slot.isLoading)") {
                PlaceholderView(symbol: "doc.text", title: String(localized: "文件过大（\(UFormat.bytes(bytes))，\(UFormat.count(lines)) 行），默认不显示"),
                                titleColor: UDNSColor.text2,
                                button: UDButtonView(String(localized: "仍然显示"), style: .secondary, height: 28, isLoading: slot.isLoading, onPress: onForceLoad))
            }
        }
    }

    private func placeholder(systemImage: String, text: String, tint: NSColor = UDNSColor.text3) -> some View {
        pane("\(systemImage)|\(text)") { PlaceholderView(symbol: systemImage, title: text, titleColor: tint) }
    }

    /// `key` 变了就重建。
    private func pane(_ key: String, _ make: @escaping () -> PlaceholderView) -> some View {
        AppKitPane(make: make).id(key)
    }

    private static func monospaced(_ line: String) -> UDLabel {
        let label = UDLabel(line, style: UDTextStyle(size: 11.5, line: 17, isMonospaced: true), color: UDNSColor.text2)
        label.isSelectable = true
        return label
    }
}
