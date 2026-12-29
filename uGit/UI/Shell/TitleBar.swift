import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 主窗口的标题栏：仓库选择下拉（带 ⌘K 提示）+ 分支下拉；右侧同步与助手。外壳（红绿灯留位、拖动 / 双击缩放、
/// 失焦变灰）是共用的 `WindowTitleBar`，清理窗口也用它。
struct TitleBar: View {
    let window: WindowModel

    /// 红绿灯占位宽度（见 `WindowChromeMetrics`）。
    static let trafficLightsInset = WindowChromeMetrics.trafficLightsInset
    /// 标题栏高度（见 `WindowChromeMetrics`）。
    static let height = WindowChromeMetrics.titleBarHeight

    var body: some View {
        WindowTitleBar {
            RepositorySelector(window: window)
            if let repository = window.repository, let branch = repository.branchLabel {
                BranchSelector(window: window, repository: repository, branch: branch)
                    // M6：拖着提交时，分支名上出现「拣选到这里」的落点（盖在下拉触发器上，只在拖拽中出现）。
                    .overlay { TitleBranchDropZone(repository: repository) }
            }
            Spacer(minLength: UD.Space.lg)
            // 不另放「刷新」按钮：和「获取」并排像两个同样的东西。刷新走 ⌘R / 菜单，进度与结果在状态栏。
            if let repository = window.repository {
                SyncControl(repository: repository)
            }
            if let assistant = window.assistant {
                // 打开时用强调色（`.filled`：强调色图标 + 淡强调色底），一眼看出助手开着，并跟随强调色切换。
                // 单独站在标题栏右端，常规粗细的气泡显得单薄：加粗一档。
                UDIconButton(systemImage: assistant.isPresented ? AssistantSymbol.filled : AssistantSymbol.outline, size: 26,
                             style: assistant.isPresented ? .filled : .plain, weight: .medium) {
                    assistant.isPresented.toggle()
                }
                .help(assistant.isPresented ? String(localized: "隐藏助手（⇧⌘I）") : String(localized: "显示助手（⇧⌘I）"))
                .accessibilityLabel(Text("助手"))
            }
        }
    }
}

/// 画在画布上的自绘标题栏外壳（主窗口与清理窗口共用）：左侧给红绿灯留位（`TrafficLightCenterer` 把红绿灯居中到
/// 这个高度）、一行内容；不铺底色、不画分隔线（分区方案 v3.3）；空白处拖动窗口、双击按系统设置缩放；
/// 窗口退到后台时 `\.titleBarIsActive` 变 false（标题文字用 `TitleBarStyle` 取色）。
///
/// 放进来的纯展示内容（标题文字、状态文字）要 `.allowsHitTesting(false)`：可命中的文字会截走双击缩放（F3）。
/// 窗口那一层的设置（隐藏系统标题栏、拖动区）见 `View.customWindowChrome`。
struct WindowTitleBar<Content: View>: View {
    @ViewBuilder var content: Content
    /// 窗口是否在前台；本窗口的下拉面板成为 key 时仍算在前台。
    @State private var isActive = true

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        HStack(spacing: UD.Space.sm) {
            content
        }
        .padding(.leading, WindowChromeMetrics.trafficLightsInset)
        .padding(.trailing, UD.Layout.cardInset + UD.Space.xxs)
        .frame(height: WindowChromeMetrics.titleBarHeight)
        .background { WindowDragArea() }
        .background { WindowActivityReader(isActive: $isActive) }
        .environment(\.titleBarIsActive, isActive)
    }
}

/// 自绘标题栏的尺寸（主窗口与清理窗口一致）。
nonisolated enum WindowChromeMetrics {
    /// 红绿灯占位宽度（hiddenTitleBar 下系统按钮浮在内容上方）。
    static let trafficLightsInset: CGFloat = 78
    /// 34pt（同 uTable `UTableChrome.barHeight`）；红绿灯由 `TrafficLightCenterer` 居中到这个高度。
    static let titleBarHeight: CGFloat = 34
}

/// 标题栏空白处：拖动移动窗口、双击按系统设置缩放 / 最小化。
private struct WindowDragArea: View {
    var body: some View {
        Color.clear
            .contentShape(Rectangle())
            .gesture(WindowDragGesture())
            .onTapGesture(count: 2) {
                guard let window = NSApp.keyWindow else { return }
                let action = UserDefaults.standard.string(forKey: DefaultsKey.appleActionOnDoubleClick) ?? "Maximize"
                if action == "Minimize" { window.performMiniaturize(nil) } else { window.performZoom(nil) }
            }
    }
}

/// 自绘标题文字的颜色：窗口在前台时用主文字色，退到后台变灰（ux-lessons U20 / F4，照 uTerm
/// `a90728cf`；不用强调色）。是否在前台看 `\.titleBarIsActive`（`WindowActivityReader`）。
enum TitleBarStyle {
    static func primary(_ active: Bool) -> Color {
        active ? UD.text : UD.text3
    }

    static func secondary(_ active: Bool) -> Color {
        active ? UD.text2 : UD.text4
    }
}

extension EnvironmentValues {
    /// 标题栏所在窗口是否在前台（见 `WindowActivityReader`）。
    @Entry var titleBarIsActive = true
}

/// 读出窗口是否「在前台」：app 在前台，且本窗口是 key / main，或 key 窗口是本窗口的子窗口。
///
/// 不用 SwiftUI 的 `controlActiveState`：标题栏的下拉面板（`UDDropdown(becomesKey: true)`，搜索框要接键盘）
/// 是本窗口的子窗口，它成为 key 时 `controlActiveState` 报 inactive，一打开下拉标题文字就变灰。
struct WindowActivityReader: NSViewRepresentable {
    @Binding var isActive: Bool

    static func isActive(_ window: NSWindow, keyWindow: NSWindow?, appIsActive: Bool) -> Bool {
        guard appIsActive else { return false }
        if window.isMainWindow || keyWindow === window { return true }
        var parent = keyWindow?.parent
        while let candidate = parent {
            if candidate === window { return true }
            parent = candidate.parent
        }
        return false
    }

    func makeNSView(context: Context) -> ReaderView {
        let view = ReaderView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: ReaderView, context: Context) {
        let binding = $isActive
        view.onChange = { active in
            if binding.wrappedValue != active { binding.wrappedValue = active }
        }
    }

    final class ReaderView: NSView {
        var onChange: ((Bool) -> Void)?
        private var observers: [NSObjectProtocol] = []

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            observers.forEach(NotificationCenter.default.removeObserver)
            observers = []
            guard window != nil else { return }
            let names: [Notification.Name] = [
                NSWindow.didBecomeKeyNotification, NSWindow.didResignKeyNotification,
                NSWindow.didBecomeMainNotification, NSWindow.didResignMainNotification,
                NSApplication.didBecomeActiveNotification, NSApplication.didResignActiveNotification,
            ]
            observers = names.map { name in
                // object 为 nil：子窗口（下拉面板）成为 / 不再是 key 也要重算。
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.update() }
                }
            }
            update()
        }

        private func update() {
            guard let window else { return }
            onChange?(WindowActivityReader.isActive(window, keyWindow: NSApp.keyWindow, appIsActive: NSApp.isActive))
        }

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
    }
}

/// 仓库选择器：点开是分组仓库列表的下拉，右侧 ⌘K 键帽提示切换器。
private struct RepositorySelector: View {
    let window: WindowModel
    @Environment(\.titleBarIsActive) private var isActive
    /// 可选：部分界面测试不注入托管服务。
    @Environment(HostingServices.self) private var hosting: HostingServices?

    var body: some View {
        AppKitIntrinsic(make: { RepositorySelectorView(window: window, hosting: hosting) }, update: { $0.isActive = isActive })
    }
}

private final class RepositorySelectorView: NSView {
    var isActive = true { didSet { trigger.titleColor = NSColor(TitleBarStyle.primary(isActive)) } }

    private let trigger = UDDropdownTriggerView(systemImage: "folder", shortcut: "⌘K")
    private let panel: UDDropdownPanel
    private var observation: UDObservation?

    init(window: WindowModel, hosting: HostingServices?) {
        panel = UDDropdownPanel(width: 320) { panel in RepositoryPickerView(window: window, hosting: hosting, close: { [weak panel] in panel?.close() }) }
        super.init(frame: .zero)
        trigger.toolTip = String(localized: "切换仓库（⌘K 搜索仓库、分支、提交、文件与命令）")
        trigger.onPress = { [weak self] in self.map { $0.panel.toggle(from: $0.trigger) } }
        panel.onOpenChange = { [weak self] in self?.trigger.isOpen = $0 }
        pin(trigger)
        observation = UDObservation { [weak self] in
            guard let self else { return }
            trigger.title = window.currentItem?.title ?? window.repository?.name ?? String(localized: "选择仓库")
            trigger.setAccessibilityLabel("\(trigger.title) \(UFormat.shortcut("⌘K"))")
            invalidateIntrinsicContentSize()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 下拉面板：搜索框 + 分组仓库列表（行尾是改动 / 领先落后指示器）+ 底部「添加 / 扫描 / 克隆 / 新建 / 搜索仓库」。
private final class RepositoryPickerView: NSView {
    @Observable
    final class State {
        var query = "" { didSet { if query != oldValue { highlight.queryDidChange(query) } } }
        var highlight = RepositoryPickerHighlight()
    }

    private let model: WindowModel
    private let close: () -> Void
    private let state = State()
    private var observation: UDObservation?

    init(window: WindowModel, hosting: HostingServices?, close: @escaping () -> Void) {
        model = window
        self.close = close
        super.init(frame: .zero)
        let (state, isEmpty) = (state, window.library.items.isEmpty)
        let search = UDSearchFieldView(placeholder: String(localized: "搜索仓库名或路径"), showsHotkeyChip: false, showsFocusRing: false) { state.query = $0 }
        search.setAccessibilityIdentifier("repository-picker-search")
        search.isHidden = isEmpty
        let note = PanelNoteView()
        let list = HostedListView(height: 30, RepositoryPickerRows(window: window, state: state, close: close).environment(hosting))
        func action(_ title: String, _ symbol: String, _ shortcut: String, _ run: @escaping () -> Void) -> NSView {
            UDPanelActionView(title, systemImage: symbol, shortcut: shortcut) {
                close()
                run()
            }
        }
        let column = UDDialogStack.group([
            search, note, list, PanelSeparatorView(),
            action(String(localized: "添加仓库…"), "plus", "⌘O") { window.presentAddPanel() },
            action(String(localized: "扫描工作区…"), "magnifyingglass", "⌥⌘O") { window.presentScanPanel() },
            action(String(localized: "克隆仓库…"), "square.and.arrow.down", "⇧⌘O") { window.presentClone() },
            action(String(localized: "新建仓库…"), "folder.badge.plus", "⌥⌘N") { window.presentNewRepository() },
            action(String(localized: "搜索仓库"), "command", "⌘K") { window.isSwitcherPresented = true },
        ], spacing: 0)
        column.setCustomSpacing(4, after: search)
        pin(column, inset: 4)
        // ↑↓ 在仓库行间移动高亮，↩ 打开高亮的仓库（有查询时默认是第一个命中的）。搜索框是 AppKit 文本框，
        // 自己会吃掉 ↑↓，所以同 ⌘K 用本地按键监视器接管（只认面板这个窗口的事件）。
        let keys = SwitcherKeyMonitor.MonitorView()
        keys.handlers = ({ [weak self] in self?.move($0) }, { [weak self] in self?.confirm() })
        addSubview(keys)
        // 打开下拉时把过期（2 分钟以上没查过）的仓库排进后台队列，结果陆续出现在行尾。
        window.library.indicators.refreshStale()
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let groups = self.groups
            note.text = window.library.items.isEmpty ? String(localized: "还没有仓库") : String(localized: "没有匹配的仓库")
            note.isHidden = !groups.isEmpty
            list.isHidden = groups.isEmpty
            list.contentHeight = min(RepositoryPickerRows(window: window, state: state, close: close).list(groups).contentHeight, 420)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var groups: [RepositoryGrouping.Group] { RepositorySwitcherFilter.filter(model.library.groups, query: state.query) }

    private func move(_ delta: Int) { state.highlight.move(delta, in: RepositoryPickerRows.rows(groups).map(\.key)) }

    private func confirm() {
        let rows = RepositoryPickerRows.rows(groups)
        guard let key = state.highlight.current(in: rows.map(\.key)), let item = rows.first(where: { $0.key == key })?.item else { return }
        close()
        model.open(path: item.path)
    }
}

private struct RepositoryPickerRows: View {
    let window: WindowModel
    let state: RepositoryPickerView.State
    let close: () -> Void

    var body: some View { list(RepositorySwitcherFilter.filter(window.library.groups, query: state.query)) }

    /// 当前查询下的仓库行，按列表顺序（键见 `RepositoryPickerHighlight`）。
    static func rows(_ groups: [RepositoryGrouping.Group]) -> [(key: String, item: RepositoryListItem)] {
        groups.flatMap { group in group.items.map { (key: $0[groupID: group.id], item: $0.item) } }
    }

    func list(_ groups: [RepositoryGrouping.Group]) -> RepositoryLibraryList {
        RepositoryLibraryList(
            groups: groups,
            currentPath: window.repository?.root.path,
            onOpen: { item in close(); window.open(path: item.path) },
            onRename: { item in close(); window.aliasEditing = item },
            onReveal: { item in window.reveal(item) },
            onRemove: { item in close(); window.removalCandidate = item },
            external: .window(window, beforeOpen: close),
            indicators: window.library.indicators,
            highlightedKey: state.highlight.current(in: Self.rows(groups).map(\.key)),
            onHighlight: { state.highlight.hover($0) },
            // 只有键盘 ↑↓ 才滚动跟随，不包动画（U3）。
            scrollTarget: state.highlight.scrollRequest.map { .init(id: $0.key, serial: $0.serial) }
        )
    }
}

/// 下拉面板里居中的一句提示。
final class PanelNoteView: NSView {
    var text: String {
        get { label.text }
        set { label.text = newValue }
    }
    private let label = UDLabel(style: .note, color: UDNSColor.text3)

    init() {
        super.init(frame: .zero)
        label.alignment = .center
        pin(label, inset: UD.Space.lg)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 下拉面板里的分隔线，上下各留 4。
final class PanelSeparatorView: NSView {
    init() {
        super.init(frame: .zero)
        pin(HairlineView(), vertical: 4, horizontal: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 拖提交（历史 / 图谱）经过标题栏时，当前分支名上的落点：放下即拣选到当前分支（M6）。
/// 只在拖拽进行中出现，平时不占命中测试（点击照常落到下面的分支下拉）。
private struct TitleBranchDropZone: View {
    let repository: RepositoryModel
    @State private var targeted = false

    var body: some View {
        if CommitDragSession.shared.isDragging, let branch = repository.currentBranchName {
            RoundedRectangle(cornerRadius: UD.Radius.sm, style: .continuous)
                .fill(targeted ? UD.panelHover : Color.clear)
                .overlay {
                    RoundedRectangle(cornerRadius: UD.Radius.sm, style: .continuous)
                        .strokeBorder(UD.accentLine, style: StrokeStyle(lineWidth: 1.5, dash: targeted ? [] : [4, 3]))
                }
                .contentShape(Rectangle())
                .onDrop(of: [CommitDragSession.utType], isTargeted: $targeted) { _ in
                    repository.dropCommits(onto: branch)
                }
                .accessibilityLabel(Text("拣选到 \(branch)"))
        }
    }
}

/// 同步按钮（同 GitHub Desktop）：主按钮按状态显示「获取 / 拉取 ↓n（分叉时 ↓n ↑m）/ 推送 ↑n /
/// 强制推送 ↑n（改写过已推送的历史）/ 发布分支」，
/// 右侧下拉里有全部同步操作与强制推送。网络操作进行中时转圈。
struct SyncControl: View {
    let repository: RepositoryModel

    var body: some View {
        AppKitIntrinsic { SyncControlView(repository: repository) }
            .id(ObjectIdentifier(repository))
    }
}

final class SyncControlView: NSView {
    private let repository: RepositoryModel
    private var observation: UDObservation?

    init(repository: RepositoryModel) {
        self.repository = repository
        super.init(frame: .zero)
        let button = UDSplitButtonView("", systemImage: "arrow.triangle.2.circlepath", menuTitle: String(localized: "更多同步操作")) { [weak self] in self?.menuItems ?? [] }
        button.onPress = { if let action = repository.syncAction { repository.performSync(action) } }
        pin(button)
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let action = repository.syncAction
            button.title = label(for: action)
            button.systemImage = isSyncing ? "arrow.triangle.2.circlepath" : symbol(for: action)
            button.isSpinning = isSyncing
            button.isEnabled = action != nil && !repository.isBusy
            button.toolTip = help(for: action)
            // 告诉外面的 SwiftUI 重新量宽度。
            invalidateIntrinsicContentSize()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private var isSyncing: Bool {
        if repository.isBackgroundFetching { return true }
        switch repository.activity?.kind {
        case .fetch, .pull, .push: return true
        default: return false
        }
    }

    private var menuItems: [UDMenuItem] {
        let repository = repository
        let hasRemote = !repository.remotes.isEmpty
        let busy = repository.isBusy
        var items: [UDMenuItem] = []
        if hasRemote, !busy {
            items.append(UDMenuItem(label: String(localized: "获取"), systemImage: "arrow.down.circle", kbd: "⇧⌘T") { repository.fetch() })
            if repository.upstreamTarget != nil {
                items.append(UDMenuItem(label: String(localized: "拉取"), systemImage: "arrow.down.to.line", kbd: "⇧⌘P") { repository.pull() })
            }
            if repository.currentBranchName != nil {
                items.append(UDMenuItem(label: repository.upstreamTarget == nil ? String(localized: "发布分支") : String(localized: "推送"),
                                        systemImage: "arrow.up.to.line", kbd: "⌘P") { repository.push(force: false) })
                if !repository.pushFollowsTags {
                    items.append(UDMenuItem(label: String(localized: "推送并带上附注 tag"), systemImage: "tag") {
                        repository.push(force: false, followTags: true)
                    })
                }
            }
            if repository.upstreamTarget != nil {
                items.append(.divider())
                items.append(UDMenuItem(label: String(localized: "强制推送…"), systemImage: "exclamationmark.arrow.triangle.2.circlepath", danger: true) {
                    repository.confirmForcePush()
                })
            }
        } else {
            items.append(UDMenuItem(label: busy ? String(localized: "有操作正在进行") : String(localized: "未配置远端"), systemImage: "info.circle"))
        }
        return items
    }

    private func symbol(for action: SyncAction?) -> String {
        switch action {
        case .pull: "arrow.down.to.line"
        case .push, .publish: "arrow.up.to.line"
        case .forcePush: "exclamationmark.arrow.triangle.2.circlepath"
        case .fetch, nil: "arrow.triangle.2.circlepath"
        }
    }

    private func label(for action: SyncAction?) -> String {
        switch action {
        case .fetch: String(localized: "获取")
        case .pull(let behind, let ahead):
            ahead > 0 ? String(localized: "拉取 ↓\(behind) ↑\(ahead)") : String(localized: "拉取 ↓\(behind)")
        case .push(let ahead): String(localized: "推送 ↑\(ahead)")
        case .forcePush(let ahead): String(localized: "强制推送 ↑\(ahead)")
        case .publish: String(localized: "发布分支")
        case nil: repository.remotes.isEmpty ? String(localized: "无远端") : String(localized: "同步")
        }
    }

    private func help(for action: SyncAction?) -> String {
        var text: String
        switch action {
        case .fetch: text = String(localized: "从远端获取最新提交")
        case .pull(_, let ahead):
            text = ahead > 0
                ? String(localized: "本地与远端已分叉：先拉取远端的新提交并合并（或按 pull.rebase 变基），再推送本地提交")
                : String(localized: "拉取远端的新提交并合并")
        case .forcePush:
            text = String(localized: "已推送的提交在本地被改写（变基、修改提交等），需用 --force-with-lease 强制推送覆盖远端")
        case .push: text = String(localized: "把本地提交推送到远端")
        case .publish(let remote): text = String(localized: "把当前分支推送到 \(remote) 并设为上游")
        case nil: text = repository.remotes.isEmpty ? String(localized: "此仓库未配置远端") : String(localized: "分离头指针状态下不能同步")
        }
        if let date = repository.lastFetchedAt {
            text += "\n" + String(localized: "上次获取：\(UFormat.relative(date))")
        }
        return text
    }
}
