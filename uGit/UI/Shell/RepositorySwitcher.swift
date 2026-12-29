import AppKit
import SwiftUI
import UDesignKit

/// ⌘K：窗口内居中的弹窗（AppKit），搜索框 + 分组结果列表。
///
/// 没打开仓库时只搜仓库（最近打开的在前，同以前的切换器）；打开了仓库时还搜当前仓库的分支、tag、提交、文件、
/// 储藏、工作树、已读到的 PR / Issue 和命令（页面跳转、获取 / 拉取 / 推送等），按分组列出（规则见
/// `CommandPaletteSearch`，选中后做什么见 `WindowModel.performPaletteAction`）。
///
/// 键盘：↑↓ 跨组移动、↩ 打开、esc 关闭。方向键 / 回车由一个本地按键监视器接管（搜索框是
/// AppKit 文本框，自己会吃掉 ↑↓），只在切换器打开期间、且事件来自本窗口时生效。
struct RepositorySwitcher: View {
    let window: WindowModel

    /// 测试宿主里可能没有注入。
    @Environment(HostingServices.self) private var hosting: HostingServices?
    @Environment(\.openSettings) private var openSettings

    static let width: CGFloat = 600
    static let rowHeight: CGFloat = 40
    static let headerHeight: CGFloat = 24
    static let maxVisibleRows = 9

    var body: some View {
        AppKitModal(id: 0, width: Self.width, onDismiss: close) {
            let palette = CommandPaletteModel(window: window, hosting: window.repository.flatMap { hosting?.model(for: $0) })
            return SwitcherView(palette: palette) { open($0, hosting: palette.hosting) }
        }
        // 仓库行尾的改动 / 领先落后指示器：打开时把过期的仓库排进后台队列（同标题栏下拉）。
        .onAppear { window.library.indicators.refreshStale() }
    }

    /// 仓库行沿用以前的标识（`switcher-row:<路径>`），其余 `palette-row:<分组>:<键>`。
    static func identifier(for entry: CommandPaletteEntry) -> String {
        if case .openRepository(let path) = entry.action { return "switcher-row:\(path)" }
        return "palette-row:\(entry.id)"
    }

    private func open(_ entry: CommandPaletteEntry, hosting: RepositoryHostingModel?) {
        close()
        if case .command(.settings) = entry.action {
            openSettings()
            return
        }
        window.performPaletteAction(entry.action, hosting: hosting)
    }

    private func close() {
        window.isSwitcherPresented = false
    }
}

final class SwitcherView: NSView {
    private let palette: CommandPaletteModel
    private let open: (CommandPaletteEntry) -> Void

    private let search: UDSearchFieldView
    private let list: HostedListView
    private let empty = UDLabel(style: .note, color: UDNSColor.text3)
    private let status = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private var indexID: ObjectIdentifier?
    private var observations: [UDObservation] = []

    init(palette: CommandPaletteModel, open: @escaping (CommandPaletteEntry) -> Void) {
        self.palette = palette
        self.open = open
        search = UDSearchFieldView(placeholder: palette.hasRepository
            ? String(localized: "搜索仓库、分支、tag、提交、文件或命令")
            : String(localized: "搜索仓库名或路径")) { palette.update(query: $0) }
        list = HostedListView(height: RepositorySwitcher.rowHeight, SwitcherResults(palette: palette, open: open))
        super.init(frame: .zero)

        let searchRow = UDDialogStack.row([search])
        searchRow.edgeInsets = NSEdgeInsets(top: UD.Space.md, left: UD.Space.md, bottom: UD.Space.md, right: UD.Space.md)
        empty.alignment = .center
        empty.heightAnchor.constraint(equalToConstant: 17).isActive = true
        let emptyRow = NSView()
        empty.translatesAutoresizingMaskIntoConstraints = false
        emptyRow.addSubview(empty)
        NSLayoutConstraint.activate([
            emptyRow.heightAnchor.constraint(equalToConstant: 80), empty.centerYAnchor.constraint(equalTo: emptyRow.centerYAnchor),
            empty.leadingAnchor.constraint(equalTo: emptyRow.leadingAnchor), empty.trailingAnchor.constraint(equalTo: emptyRow.trailingAnchor),
        ])
        pin(UDDialogStack.group([searchRow, HairlineView(), emptyRow, list, HairlineView(), makeFooter()], spacing: 0))

        let keys = SwitcherKeyMonitor.MonitorView()
        keys.handlers = ({ palette.move($0) }, { [weak self] in self?.confirm() })
        addSubview(keys)
        search.focus()

        observations = [
            UDObservation { [weak self] in
                let isEmpty = palette.results.flat.isEmpty
                self?.list.isHidden = isEmpty
                emptyRow.isHidden = !isEmpty
                self?.render()
            },
            // 后台索引读完（快照换了）：重搜当前查询。
            UDObservation { [weak self] in
                let id = palette.window.repository?.paletteIndex.snapshot.map(ObjectIdentifier.init)
                guard let self, id != indexID else { return }
                let isFirst = observations.isEmpty
                indexID = id
                if !isFirst { palette.indexDidChange() }
            },
        ]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func makeFooter() -> NSView {
        func hint(_ key: String, _ label: String) -> NSView {
            UDDialogStack.row([UDBadgeView(key: key), UDLabel(label, style: .label, color: UDNSColor.text3, lines: 1)], spacing: 4)
        }
        let footer = UDDialogStack.row([
            hint("↑↓", String(localized: "选择")), hint("↩", String(localized: "打开")), hint("esc", String(localized: "关闭")), UDDialogStack.spacer(), status,
        ], spacing: UD.Space.lg)
        footer.edgeInsets = NSEdgeInsets(top: 0, left: UD.Space.lg, bottom: 0, right: UD.Space.lg)
        footer.heightAnchor.constraint(equalToConstant: 32).isActive = true
        return footer
    }

    private func render() {
        list.contentHeight = SwitcherResults.height(of: palette.results, showsHeaders: palette.hasRepository)
        let total = palette.window.library.items.count
        empty.text = if !palette.hasRepository, total == 0 {
            String(localized: "还没有仓库，先添加或扫描工作区")
        } else if palette.isSearching {
            String(localized: "正在搜索…")
        } else {
            palette.hasRepository ? String(localized: "没有匹配的结果") : String(localized: "没有匹配的仓库")
        }
        status.style = palette.hasRepository ? .label : .metric
        status.text = if !palette.hasRepository {
            "\(palette.results.flat.count) / \(total)"
        } else {
            palette.isIndexLoading ? String(localized: "正在读取文件与提交…") : ""
        }
    }

    private func confirm() {
        if palette.isSearching {
            Task { [palette, open] in if let entry = await palette.confirm() { open(entry) } }
        } else if let entry = palette.highlightedEntry {
            open(entry)
        }
    }
}

/// 1pt 细线，默认横着；给了 `vertical` 就是这么高的竖线。
final class HairlineView: NSView {
    init(vertical length: CGFloat? = nil) {
        super.init(frame: .zero)
        wantsLayer = true
        if let length {
            NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 1), heightAnchor.constraint(equalToConstant: length)])
        } else {
            heightAnchor.constraint(equalToConstant: 1).isActive = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor(UD.border).setFill()
        bounds.fill()
    }
}

/// ⌘K 列表的高亮行：悬停只改高亮，键盘移动才要求滚动（U3，照 uTable `83f8512`）。
struct SwitcherHighlight: Equatable {
    struct ScrollRequest: Equatable {
        var index: Int
        /// 每次键盘移动递增（到顶 / 到底再按也是一次新请求）。
        var serial: Int
    }

    private(set) var index = 0
    /// 键盘移动后要滚到的行；悬停不动它。
    private(set) var scrollRequest: ScrollRequest?

    mutating func hover(_ index: Int) {
        self.index = index
    }

    mutating func move(_ delta: Int, count: Int) {
        guard count > 0 else { return }
        index = min(max(index + delta, 0), count - 1)
        scrollRequest = ScrollRequest(index: index, serial: (scrollRequest?.serial ?? 0) + 1)
    }

    mutating func reset() {
        index = 0
        scrollRequest = nil
    }

    /// 结果变了但不想跳回第一行（后台索引读完后重搜）：只把越界的高亮收回来。
    mutating func clamp(count: Int) {
        index = min(index, max(count - 1, 0))
    }
}

/// 切换器打开期间接管 ↑ ↓ ↩。只处理本窗口的事件，其余原样放行；esc 由弹窗统一处理（组字时交给输入法）。
/// 输入法正在组字（搜索框有 marked text）时 ↑↓↩ 是选候选 / 上屏，也原样放行。标题栏仓库下拉的面板也用它
/// （挂在面板内容上，`window` 就是面板）。
struct SwitcherKeyMonitor: NSViewRepresentable {
    let onMove: (Int) -> Void
    let onConfirm: () -> Void

    func makeNSView(context: Context) -> MonitorView {
        let view = MonitorView()
        view.handlers = (onMove, onConfirm)
        return view
    }

    func updateNSView(_ view: MonitorView, context: Context) {
        view.handlers = (onMove, onConfirm)
    }

    final class MonitorView: NSView {
        var handlers: (move: (Int) -> Void, confirm: () -> Void)?
        private var monitor: Any?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard let self, let handlers = self.handlers, event.window === self.window else { return event }
                if let editor = event.window?.firstResponder as? NSTextView, editor.hasMarkedText() { return event }
                switch event.keyCode {
                case 126: handlers.move(-1); return nil     // ↑
                case 125: handlers.move(1); return nil      // ↓
                case 36, 76: handlers.confirm(); return nil // ↩ / keypad enter
                default: return event
                }
            }
        }

        override func removeFromSuperview() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            super.removeFromSuperview()
        }
    }
}

/// 结果列表。单独成视图：高亮（↑↓、悬停）只有它读，移动高亮时外面的弹窗、搜索框、底栏不动。
private struct SwitcherResults: View {
    let palette: CommandPaletteModel
    let open: (CommandPaletteEntry) -> Void

    private static let listMetrics = NativeListMetrics(rowHeight: RepositorySwitcher.rowHeight, rowSpacing: 2, inset: UD.Space.xs, bottomPadding: UD.Space.xs)

    /// 贴内容，最多露出 `maxVisibleRows` 行。
    static func height(of results: CommandPaletteResults, showsHeaders: Bool) -> CGFloat {
        let maxHeight = CGFloat(RepositorySwitcher.maxVisibleRows) * (RepositorySwitcher.rowHeight + 2)
        return min(listMetrics.height(of: sections(results, showsHeaders: showsHeaders)) + UD.Space.xs, maxHeight + UD.Space.xs * 2)
    }

    /// 打开了仓库才分组显示标题；只有仓库时和以前一样是一张平的列表。
    private static func sections(_ results: CommandPaletteResults, showsHeaders: Bool) -> [NativeListSection<CommandPaletteEntry>] {
        results.sections.map { section in
            NativeListSection(header: showsHeaders ? .init(height: RepositorySwitcher.headerHeight, view: {
                ListCaptionHeader(section.group.title, style: UDTextStyle(size: 11, line: 14, weight: .semibold), inset: UD.Space.md, bottomInset: 0, isHeading: true)
            }, token: section.group.title) : nil, rows: section.entries)
        }
    }

    var body: some View {
        let results = palette.results
        NativeList(
            sections: Self.sections(results, showsHeaders: palette.hasRepository),
            metrics: Self.listMetrics,
            row: { entry, _ in row(entry, highlighted: palette.highlightedEntry?.id == entry.id) },
            onClick: { entry, _ in open(entry) },
            // 指到就高亮，不滚动（U3：滚轮滚动时指针下的行一变就滚，会和用户方向打架）。
            onHover: { entry in
                if let entry, let index = palette.results.flat.firstIndex(where: { $0.id == entry.id }) { palette.hover(index) }
            },
            // 只有键盘 ↑↓ 才滚动跟随。
            scrollTarget: palette.highlight.scrollRequest.flatMap { request in
                results.flat.indices.contains(request.index) ? .init(id: results.flat[request.index].id, serial: request.serial) : nil
            }
        )
        .padding(.top, UD.Space.xs)
    }

    private static let titleFont = DrawFont.system(13, .medium)
    private static let subtitleFont = DrawFont.system(11)
    private static let shortcutFont = DrawFont.mono(10)
    private static let indicatorFont = DrawFont.system(10.5, .medium)

    /// 一行：图标 + 标题 / 副标题 + 仓库的改动、领先落后指示器 + 快捷键或时间。
    private func row(_ entry: CommandPaletteEntry, highlighted: Bool) -> NativeRow {
        var lines: [[NativeRow.Item]] = [[.text(.init(string: entry.title, font: Self.titleFont, color: NativeRowInk.title(selected: highlighted)))]]
        if let subtitle = entry.subtitle, !subtitle.isEmpty {
            // 路径截头（保留末段），其余截尾。
            lines.append([.text(.init(string: subtitle, font: Self.subtitleFont, color: NativeRowInk.text3,
                                      truncation: entry.group == .repositories || entry.group == .files ? .byTruncatingHead : .byTruncatingTail))])
        }
        var items: [NativeRow.Item] = [
            .symbol(.init(name: entry.isCurrent ? "checkmark.circle.fill" : entry.symbol, size: 13,
                          color: entry.isCurrent ? NativeRowInk.accent : NativeRowInk.text3, width: 18)),
            .lines(lines),
            .spacer(min: 0),
        ]
        var summary: String?
        if let indicator = indicator(for: entry)?.indicator, let text = indicator.summary {
            summary = text
            if let ahead = AheadBehindLabel.text(ahead: indicator.ahead, behind: indicator.behind) {
                items.append(.text(.init(string: ahead, font: Self.indicatorFont, color: NativeRowInk.text3, priority: 1)))
            }
            if indicator.hasChanges { items.append(.symbol(.init(name: "circle.fill", size: 5.5, color: NativeRowInk.accent, width: 6))) }
        }
        var trailing: String?
        if let shortcut = entry.shortcut {
            let text = UFormat.shortcut(shortcut)
            trailing = text
            items.append(.text(.init(string: text, font: Self.shortcutFont, color: NativeRowInk.text3, priority: 1)))
        } else if let date = entry.date {
            let text = UFormat.relative(date)
            trailing = text
            items.append(.text(.init(string: text, font: Self.subtitleFont, color: NativeRowInk.text3, priority: 1)))
        }
        return NativeRow(
            items: items, spacing: UD.Space.sm, leading: UD.Space.md, trailing: UD.Space.md, isSelected: highlighted, highlightsOnHover: false,
            accessibility: .init(label: [entry.title, entry.subtitle, summary, trailing].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "，"),
                                 identifier: RepositorySwitcher.identifier(for: entry), isSelected: highlighted))
    }

    /// 仓库行的指示器（其余分组没有）。
    private func indicator(for entry: CommandPaletteEntry) -> RepositoryIndicatorEntry? {
        guard case .openRepository(let path) = entry.action else { return nil }
        return palette.window.library.indicators.entry(for: path)
    }
}
