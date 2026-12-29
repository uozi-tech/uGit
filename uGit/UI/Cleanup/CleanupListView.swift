import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 清理窗口左栏：三档筛选（带数量）+ 重扫状态条 + 按仓库分组的列表。
///
/// 成本（`CleanupListCostTests`，「全部仓库」下可能上千行）：原生表格 + 自绘行（`NativeList`）。列表 body 只读分区与筛选，
/// 勾选 / 焦点 / 大小在 `row` 里读，变了只重算可见行、只重画变了的那行。分组头与提示块量少，各是一个现建的 AppKit 视图。
///
/// 键盘：↑↓ 移动焦点行（只有键盘移动才滚动跟随，不带动画）、空格勾选 / 取消。
final class CleanupListColumn: NSView {
    private var observation: UDObservation?

    init(model: CleanupModel) {
        super.init(frame: .zero)
        let filter = UDSegmentedView(selection: model.filter, options: CleanupFilterBar.options(model), fillsWidth: true) { model.filter = $0 }
        filter.setAccessibilityIdentifier("cleanup-filter")
        let banner = CleanupScanStatusView(style: .inline)
        let column = ListColumnView(header: [], blocks: [filter, banner])
        pin(column)
        var labels = filter.options.map(\.label)
        observation = UDObservation {
            let options = CleanupFilterBar.options(model)
            if options.map(\.label) != labels {
                labels = options.map(\.label)
                filter.options = options
            }
            filter.selection = model.filter
            let status = Self.scanStatus(model)
            banner.isHidden = status == nil
            if let status { banner.show(status) }
            if model.visibleSections.isEmpty {
                let current = model.filter
                column.show(["empty", Self.emptyTitle(current)]) {
                    PlaceholderView(symbol: "checkmark.circle", title: Self.emptyTitle(current), titleStyle: .emphasis, titleColor: UDNSColor.text2,
                                    button: current == .all ? nil : UDButtonView(String(localized: "查看全部"), style: .ghost, height: 28) { model.filter = .all })
                }
            } else {
                column.showList(CleanupRows(model: model))
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 列表顶上的扫描状态条：整轮扫描时写进度、正在扫的仓库、取消；取消后写「扫描已取消」与「重新扫描」。
    /// 单独重扫某个仓库（改了基准、清理之后）不出这条，看那个分组头上的进行中标记。
    private static func scanStatus(_ model: CleanupModel) -> CleanupScanStatusView.Content? {
        if let progress = model.scanProgress {
            return .init(title: CleanupScanText.progressTitle(completed: progress.completed, total: progress.total, initial: progress.isInitial),
                         detail: [CleanupScanText.runningSummary(progress.running), progress.isInitial ? nil : String(localized: "淡色的是上次的结果")]
                             .compactMap { $0 }.joined(separator: " · "),
                         progress: progress.fraction, action: (String(localized: "取消"), { model.cancelScan() }))
        }
        guard model.lastScanCancelled, !model.isScanning else { return nil }
        return .init(title: String(localized: "扫描已取消"),
                     detail: model.sections.contains(where: \.isStale) ? String(localized: "淡色的是上次的结果；没扫到的仓库不在列表里") : String(localized: "没扫到的仓库不在列表里"),
                     isSpinning: false, action: (String(localized: "重新扫描"), { model.scan() }))
    }

    /// 上一轮的结果（这一轮还没扫到这个仓库）变淡；分组头不淡，上面写着「上次的结果」/ 正在扫。
    static let staleOpacity = 0.5

    /// 键盘移动后的焦点行：到头不绕回；当前焦点不在列表里（被筛掉了）时从头 / 尾开始。
    nonisolated static func neighbor(of current: String?, in ids: [String], delta: Int) -> String? {
        guard !ids.isEmpty else { return nil }
        guard let current, let index = ids.firstIndex(of: current) else {
            return delta > 0 ? ids.first : ids.last
        }
        return ids[min(max(index + delta, 0), ids.count - 1)]
    }

    static func emptyTitle(_ filter: CleanupModel.Filter) -> String {
        switch filter {
        case .all: String(localized: "没有分支或工作树")
        case .safe: String(localized: "没有可以直接清理的项")
        case .review: String(localized: "没有需要确认的项")
        case .keep: String(localized: "没有保留项")
        }
    }
}

/// 列表本体（`NativeList`）。
private struct CleanupRows: View {
    let model: CleanupModel
    @State private var scrollTarget: NativeListScrollTarget<String>?

    var body: some View {
        let sections = model.visibleSections
        let stale = Set(sections.filter(\.isStale).map(\.target.path))
        return NativeList(
            sections: sections.flatMap(listSections),
            metrics: Self.metrics,
            row: { row, _ in CleanupRow.row(row, model: model, isStale: stale.contains(row.target.path)) },
            onClick: { row, _ in model.focusedID = row.id },
            onCheckbox: { model.toggle($0) },
            accessibilityActions: { row in
                guard model.isSelectable(row) else { return [] }
                return [NativeListAction(title: model.selection.contains(row.id) ? String(localized: "取消勾选") : String(localized: "勾选")) {
                    model.toggle(row)
                }]
            },
            onKey: handle,
            focusesOnAppear: true,
            scrollTarget: scrollTarget,
            accessibilityLabel: String(localized: "可以清理的分支与工作树"),
            accessibilityIdentifier: "cleanup-list"
        )
    }

    private static let metrics = NativeListMetrics(rowHeight: 46, rowSpacing: 0, inset: UD.Space.sm, bottomPadding: 0, pinsHeaders: true)

    /// 一个仓库：吸顶的分组头、提示块（有才有，高度按文字量）、行、分组之间的留白（分组头吸顶，间距不能放在头上）。
    private func listSections(_ section: CleanupModel.Section) -> [NativeListSection<CleanupModel.Row>] {
        // 分组头、提示块不看行的内容，只看几项：比对时不用逐行比两遍。
        var summary = section
        summary.rows = []
        var parts = [NativeListSection<CleanupModel.Row>(header: .init(
            height: CleanupSectionHeader.height, view: { CleanupSectionHeader(model: model, section: section) },
            token: SectionToken(summary: summary, count: section.rows.count), pinnedFill: UDNSColor.panel), rows: section.rows)]
        if !section.notices.isEmpty {
            parts[0].rows = []
            parts.append(NativeListSection(header: .init(
                view: { CleanupSectionNotices(model: model, section: section) },
                token: SectionToken(summary: summary, count: section.rows.count)), rows: section.rows))
        }
        parts.append(NativeListSection(header: .init(height: UD.Space.md), rows: []))
        return parts
    }

    private struct SectionToken: Hashable {
        let summary: CleanupModel.Section
        let count: Int

        func hash(into hasher: inout Hasher) {
            hasher.combine(summary.id)
            hasher.combine(count)
        }
    }

    private func handle(_ key: NativeListKey) -> Bool {
        switch key {
        case .down(extend: false): moveFocus(by: 1)
        case .up(extend: false): moveFocus(by: -1)
        case .space:
            guard let row = model.focused else { return false }
            model.toggle(row)
        default: return false
        }
        return true
    }

    /// 上一轮的结果（这一轮还没扫到这个仓库）变淡；分组头不淡，上面写着「上次的结果」/ 正在扫。
    static let staleOpacity = 0.5

    /// ↑↓：在当前筛选下的可见行里移动焦点（右侧详情跟着换）。没有焦点时 ↓ 从第一行开始、↑ 从最后一行开始。
    private func moveFocus(by delta: Int) {
        let ids = model.visibleSections.flatMap(\.rows).map(\.id)
        guard let next = CleanupListColumn.neighbor(of: model.focusedID, in: ids, delta: delta) else { return }
        model.focusedID = next
        scrollTarget = .init(id: next, serial: (scrollTarget?.serial ?? 0) + 1)
    }
}

// MARK: - 筛选

/// 三档筛选的文字。首次扫描还没扫完时不带数量（半截的数不当结果）；重扫中、取消后带的是眼下列表里的数。
enum CleanupFilterBar {
    static func options(_ model: CleanupModel) -> [(value: CleanupModel.Filter, label: String)] {
        CleanupModel.Filter.allCases.map { ($0, label($0, count: model.scanPhase == .initial ? nil : model.count($0))) }
    }

    /// 「可清理 3」；`count` 为 nil（还没扫完）时只有名字。
    static func label(_ filter: CleanupModel.Filter, count: Int?) -> String {
        let title = switch filter {
        case .all: String(localized: "全部")
        case .safe: String(localized: "可清理")
        case .review: String(localized: "需确认")
        case .keep: String(localized: "保留")
        }
        guard let count else { return title }
        return "\(title) \(count)"
    }
}

// MARK: - 分组

/// 分组头（吸顶）：仓库名、对比基准（能选时是下拉）、扫描状态（正在扫 / 上次的结果）、这一组几项。
/// 路径在悬停提示里（行里已经是相对路径）。
private final class CleanupSectionHeader: NSView {
    static let height: CGFloat = 30 + UD.Space.xxs * 2

    init(model: CleanupModel, section: CleanupModel.Section) {
        super.init(frame: .zero)
        let title = UDLabel(section.target.title, style: UDTextStyle(size: 12.5, line: 17, weight: .semibold), lines: 1, yieldsWidth: true)
        title.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        title.toolTip = RepositoryListItem.abbreviatingHome(section.target.path)
        title.markAsHeading()
        func note(_ text: String, color: NSColor = UDNSColor.text3) -> UDLabel {
            let label = UDLabel(text, style: .label, color: color, lines: 1)
            label.setContentCompressionResistancePriority(.required, for: .horizontal)
            return label
        }
        var views: [NSView] = [UDSymbolView("folder", size: 11, color: UDNSColor.text3), title]
        if let base = section.base, !section.needsBase {
            if section.baseCandidates.isEmpty {
                let label = UDLabel(String(localized: "相对 \(base)"), style: .label, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
                label.setContentHuggingPriority(.defaultHigh, for: .horizontal)
                views.append(label)
            } else {
                views.append(CleanupBaseTrigger(model: model, section: section))
            }
        }
        views.append(UDDialogStack.spacer())
        if section.isScanning {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .mini
            spinner.startAnimation(nil)
            let row = UDDialogStack.row([spinner, note(String(localized: "正在扫描"))], spacing: UD.Space.xxs)
            row.setAccessibilityElement(true)
            row.setAccessibilityLabel(String(localized: "正在扫描"))
            row.setAccessibilityIdentifier("cleanup-section-scanning")
            views.append(row)
        } else if section.isStale {
            views.append(note(String(localized: "上次的结果"), color: UDNSColor.text4))
        }
        if !section.rows.isEmpty { views.append(note(String(localized: "\(section.rows.count) 项"))) }

        let row = UDDialogStack.row(views, spacing: UD.Space.sm), rule = BorderLineView()
        for view in [row, rule] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            row.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.md), row.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.md),
            row.centerYAnchor.constraint(equalTo: centerYAnchor), rule.leadingAnchor.constraint(equalTo: leadingAnchor), rule.trailingAnchor.constraint(equalTo: trailingAnchor),
            rule.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -UD.Space.xxs), rule.heightAnchor.constraint(equalToConstant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 分组头里的「相对 main 自动」：点开选对比基准，标出现在是自动还是你选的，可以恢复自动。
private final class CleanupBaseTrigger: NSView {
    init(model: CleanupModel, section: CleanupModel.Section) {
        super.init(frame: .zero)
        let isChosen = section.chosenBase != nil, base = section.base ?? ""
        let title = UDLabel(String(localized: "相对 \(base)"), style: UDTextStyle(size: 11, line: 15, weight: .medium), color: isChosen ? UDNSColor.accentInk : UDNSColor.text3, lines: 1, yieldsWidth: true)
        title.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let source = UDLabel(isChosen ? String(localized: "手选") : String(localized: "自动"), style: .label, color: isChosen ? UDNSColor.accentInk : UDNSColor.text4, lines: 1)
        let button = PressableView(UDDialogStack.row([title, source, UDSymbolView("chevron.down", size: 8, weight: .semibold, color: UDNSColor.text4)], spacing: 4), hoverOutset: 6)
        let isEnabled = !model.isApplying && !section.isScanning
        let menu = CleanupBaseMenu.dropdown(model: model, section: section, includesAutomatic: true, alignment: .leading)
        button.onPress = { [weak button] in
            if isEnabled { button.map(menu.toggle(from:)) }
        }
        button.alphaValue = isEnabled ? 1 : 0.5
        button.setAccessibilityEnabled(isEnabled)
        button.setAccessibilityLabel(String(localized: "对比基准"))
        button.setAccessibilityValue(base)
        button.setAccessibilityIdentifier("cleanup-base")
        button.toolTip = String(localized: "对比基准 \(base)：\(CleanupBaseMenu.sourceText(section.baseSource))")
        button.translatesAutoresizingMaskIntoConstraints = false
        addSubview(button)
        NSLayoutConstraint.activate([
            heightAnchor.constraint(equalToConstant: 22), button.centerYAnchor.constraint(equalTo: centerYAnchor),
            button.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 6), button.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -6),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 对比基准下拉的菜单（画廊也直接画它）：「自动 / 恢复自动」+ 候选分支，当前的打勾。选了只重扫这一个仓库（`setBase`）。
enum CleanupBaseMenu {
    static let width: CGFloat = 260
    static var head: String { String(localized: "对比基准") }

    static func dropdown(model: CleanupModel, section: CleanupModel.Section, includesAutomatic: Bool, alignment: UDPanelAlignment) -> UDDropdownMenu {
        UDDropdownMenu(width: width, head: head, alignment: alignment) { items(model: model, section: section, includesAutomatic: includesAutomatic) }
    }

    /// - Parameter includesAutomatic: 列「自动」那一项（还没定基准时自动定不出来，不列）。
    static func items(model: CleanupModel, section: CleanupModel.Section, includesAutomatic: Bool = true) -> [UDMenuItem] {
        let target = section.target
        var items: [UDMenuItem] = []
        if includesAutomatic {
            // 回到自动：自动定得出来时写出是哪个。
            let automatic = section.chosenBase == nil
            items.append(UDMenuItem(label: automatic ? String(localized: "自动（\(section.base ?? "")）") : String(localized: "恢复自动"),
                                    systemImage: "wand.and.stars", active: automatic) { model.setBase(nil, for: target) })
            items.append(.divider())
        }
        // 像主干的一组在前，和其余分支之间一条分隔线：候选很多时一眼看到主干那组。
        for (index, candidate) in section.baseCandidates.enumerated() {
            if index == section.baseTrunkCount, index > 0 { items.append(.divider()) }
            items.append(UDMenuItem(label: candidate, active: section.chosenBase == candidate) { model.setBase(candidate, for: target) })
        }
        return items
    }

    /// 基准是怎么定的。
    static func sourceText(_ source: CleanupScanService.BaseSource?) -> String {
        switch source {
        case .chosen?: String(localized: "你选的")
        case .explicit?: String(localized: "指定的")
        case .remoteHead?: String(localized: "自动：远端的默认分支")
        case .hosting?: String(localized: "自动：托管平台上的默认分支")
        case .conventional?: String(localized: "自动：main / master")
        case .onlyCandidate?: String(localized: "自动：只有这一个分支可选")
        case nil: String(localized: "自动")
        }
    }
}

/// 一个仓库的提示：还没定基准（要用户选）、还没有提交（不是错误）、文件夹不在了（不是错误，可从仓库列表移除）、
/// 扫描失败（git 出错）、获取远端失败、读 PR 失败。显示哪几块由 `Section.notices` 定。
private final class CleanupSectionNotices: BlockView {
    init(model: CleanupModel, section: CleanupModel.Section) {
        super.init(frame: .zero)
        alphaValue = section.isStale ? CleanupListColumn.staleOpacity : 1
        let blocks = section.notices.map { Self.notice($0, model: model, section: section) }
        pin(UDDialogStack.group(blocks, spacing: UD.Space.xs), vertical: UD.Space.xxs, horizontal: 0)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private static func notice(_ notice: CleanupModel.Notice, model: CleanupModel, section: CleanupModel.Section) -> NSView {
        switch notice {
        case .needsBase:
            var action: NSView?
            if !section.baseCandidates.isEmpty {
                let button = UDButtonView(String(localized: "选择基准…"), style: .secondary, height: 26)
                let menu = CleanupBaseMenu.dropdown(model: model, section: section, includesAutomatic: false, alignment: .trailing)
                button.onPress = { [weak button] in button.map(menu.toggle(from:)) }
                button.isEnabled = !model.isApplying && !section.isScanning
                button.toolTip = String(localized: "选一个分支作为对比基准")
                button.setAccessibilityIdentifier("cleanup-choose-base")
                action = button
            }
            return CleanupRepositoryNotice(tone: .attention, title: String(localized: "还没定基准"),
                                           message: needsBaseMessage(missing: section.missingBaseChoice, hasCandidates: !section.baseCandidates.isEmpty), action: action)
        case .noCommits:
            return CleanupRepositoryNotice(tone: .neutral, title: String(localized: "这个仓库还没有提交"), message: String(localized: "没有分支或工作树可以清理。"))
        case .directoryMissing:
            let button = UDButtonView(String(localized: "从仓库列表移除"), style: .secondary, height: 26) { model.removeMissingRepository(section) }
            button.isEnabled = !model.isApplying
            button.toolTip = String(localized: "只从 uGit 的仓库列表里移除，不动磁盘")
            button.setAccessibilityIdentifier("cleanup-remove-missing")
            return CleanupRepositoryNotice(tone: .missing, title: String(localized: "找不到这个文件夹"), message: missingMessage(section.target.path), action: button)
        case .failure:
            return CleanupRepositoryNotice(tone: .error, title: String(localized: "没有扫描这个仓库"), message: section.failure ?? "")
        case .fetchError:
            return CleanupRepositoryNotice(tone: .warning, title: String(localized: "获取远端失败，按本地已有的远端分支判断"), message: section.fetchError ?? "")
        case .pullRequestError:
            let button = section.pullRequestFix.map { fix in
                let button = UDButtonView(fix.title, style: .secondary, systemImage: "arrow.up.right.square", height: 26) { NSWorkspace.shared.open(fix.url) }
                button.toolTip = fix.url.absoluteString
                button.setAccessibilityIdentifier("hosting-error-fix")
                return button
            }
            return CleanupRepositoryNotice(tone: .warning, title: String(localized: "读取 PR 失败，只按 git 判断"), message: section.pullRequestError ?? "", action: button)
        }
    }

    /// 「找不到这个文件夹」的说明：路径（缩写 home，可选中复制）+ 可能的原因。
    static func missingMessage(_ path: String) -> String {
        String(localized: "\(RepositoryListItem.abbreviatingHome(path)) 可能已被删除或移走。")
    }

    /// 「还没定基准」的说明：之前选的没了，或者认不出主分支。
    static func needsBaseMessage(missing: String?, hasCandidates: Bool) -> String {
        if let missing {
            return String(localized: "之前选的基准「\(missing)」已经不存在了。选一个分支作为对比基准，才能判断哪些已经合并。")
        }
        return hasCandidates
            ? String(localized: "认不出哪个是主分支（没有远端默认分支，也没有 main 或 master）。选一个分支作为对比基准，才能判断哪些已经合并。")
            : String(localized: "认不出哪个是主分支，也没有可以选的分支。")
    }
}

/// 仓库级提示块：图标 + 一句结论 + 原因（保留原始文字，可选中复制）+ 右边留给下一步动作的位置；窄了动作另起一行。
final class CleanupRepositoryNotice: BlockView {
    /// `error`：git 出错；`warning`：部分证据缺失；`attention`：要用户做个选择（不是出错）；`neutral`：说明一下（不是出错）；
    /// `missing`：文件夹不在了（同 `neutral` 的底色，换个图标）。
    enum Tone { case error, warning, attention, neutral, missing }

    private let tone: Tone
    private let row: NSStackView
    private let action: NSView?

    init(tone: Tone, title: String, message: String, action: NSView? = nil) {
        self.tone = tone
        self.action = action
        let (symbol, tint, identifier): (String, NSColor, String) = switch tone {
        case .error: ("exclamationmark.octagon.fill", UDNSColor.danger, "cleanup-repository-error")
        case .warning: ("exclamationmark.triangle.fill", UDNSColor.caution, "cleanup-repository-warning")
        case .attention: ("arrow.triangle.branch", UDNSColor.info, "cleanup-repository-needs-base")
        case .neutral: ("tray", UDNSColor.text3, "cleanup-repository-note")
        case .missing: ("folder.badge.questionmark", UDNSColor.text3, "cleanup-repository-missing")
        }
        let detail = UDLabel(message, style: UDTextStyle(size: 11.5, line: 16), color: UDNSColor.text2, yieldsWidth: true)
        detail.isSelectable = true
        detail.allowsEditingTextAttributes = true
        let texts = UDDialogStack.group([UDLabel(title, style: UDTextStyle(size: 12, line: 16, weight: .medium), yieldsWidth: true), detail], spacing: 2)
        texts.setContentHuggingPriority(.init(1), for: .horizontal)
        let icon = UDSymbolView(symbol, size: 12, color: tint)
        icon.widthAnchor.constraint(equalToConstant: 16).isActive = true
        let head = UDDialogStack.row([icon, texts], spacing: UD.Space.sm)
        head.alignment = .top
        row = UDDialogStack.row([head] + (action.map { [$0] } ?? []), spacing: UD.Space.sm)
        super.init(frame: .zero)
        pin(row, vertical: UD.Space.sm, horizontal: UD.Space.md)
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityIdentifier(identifier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func adapt(to width: CGFloat) {
        guard let action else { return }
        let stacks = width - action.fittingSize.width < 220
        guard stacks != (row.orientation == .vertical) else { return }
        row.orientation = stacks ? .vertical : .horizontal
        row.alignment = stacks ? .leading : .centerY
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 只是说明一下的不铺底，一圈细边。
    override func draw(_ dirtyRect: NSRect) {
        let shape = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UD.Radius.md, yRadius: UD.Radius.md)
        switch tone {
        case .error: UDNSColor.danger.withAlphaComponent(0.08).setFill()
        case .warning: UDNSColor.caution.withAlphaComponent(0.09).setFill()
        case .attention: UDNSColor.info.withAlphaComponent(0.08).setFill()
        case .neutral, .missing:
            UDNSColor.border.setStroke()
            return shape.stroke()
        }
        shape.fill()
    }
}

// MARK: - 行

/// 一行：勾选框、类型图标、名字（等宽）与依据；右边一列是结论与占用空间。整行点按选中（看详情），勾选框勾选。
private enum CleanupRow {
    private static let nameFont = DrawFont.mono(12)
    private static let reasonFont = DrawFont.system(11)
    private static let sizeFont = DrawFont.digits(10.5)
    private static let chipFont = DrawFont.system(11)
    private static let markSize: CGFloat = 16
    private static let deletedOpacity = 0.45
    // 存成常量：每次现做的颜色彼此不相等，没变的行也会重画。
    private static let deletedTitle = NativeRowInk.faded(NativeRowInk.text, deletedOpacity)
    private static let deletedReason = NativeRowInk.faded(NativeRowInk.text3, deletedOpacity)

    static func row(_ row: CleanupModel.Row, model: CleanupModel, isStale: Bool) -> NativeRow {
        let id = row.id
        let item = row.item
        let selected = model.selection.contains(id)
        let focused = model.focusedID == id
        // 工作树 / 孤儿目录占用的磁盘空间（量好了才有）。
        let size = model.sizes[id].map { UFormat.bytes($0) }
        // 这次执行里这一行的结果：就地标出，行不挪位置（几百行的列表里删一项挪一次会一直跳）；执行完重扫时删掉的行才消失。
        let outcome = model.applyOutcomes[id]
        let deleted = outcome == .deleted
        let ink = focused ? NativeRowInk.accent : NativeRowInk.text
        let reasons = item.reasons.map(CleanupPresentation.reason).joined(separator: " · ")

        let mark: NativeRow.Item = if let outcome {
            .symbol(.init(name: outcome == .deleted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill", size: 12,
                          color: outcome == .deleted ? NativeRowInk.success : NativeRowInk.warning, width: markSize))
        } else if row.verdict == .keep {
            // 保留项勾不上：不画勾选框（留一个空位保持列对齐），不留一个像坏掉的控件。
            .gap(markSize)
        } else {
            .checkbox(selected ? .on : .off, style: .box, isEnabled: model.isSelectable(row))
        }
        let verdict = chip(row, outcome: outcome)
        var trailing: [[NativeRow.Item]] = [[.spacer(min: 0), .chip(verdict)]]
        if let size { trailing.append([.spacer(min: 0), .text(.init(string: size, font: sizeFont, color: NativeRowInk.text3, priority: 1))]) }
        return NativeRow(
            items: [
                mark,
                .symbol(.init(name: CleanupPresentation.symbol(kind: item.kind), size: 11.5, color: focused ? NativeRowInk.accent : NativeRowInk.text3, width: markSize)),
                .lines([
                    [.text(.init(string: row.displayName, font: nameFont, color: !deleted ? ink : focused ? NativeRowInk.faded(ink, deletedOpacity) : deletedTitle, truncation: .byTruncatingMiddle))],
                    [.text(.init(string: reasons, font: reasonFont,
                                 color: deleted ? deletedReason : NativeRowInk.text3))],
                ]),
                .lines(trailing),
            ],
            spacing: UD.Space.sm, linePitch: 2, isSelected: focused, opacity: isStale ? CleanupListColumn.staleOpacity : 1,
            accessibility: .init(
                label: [row.displayName, reasons, verdict.string, size].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "，"),
                value: spokenState(selected: selected, outcome: outcome), identifier: "cleanup-row:\(item.id)", isSelected: focused))
    }

    private static func spokenState(selected: Bool, outcome: CleanupModel.RowOutcome?) -> String {
        switch outcome {
        case .deleted?: String(localized: "已删除")
        case .failed(let message)?: String(localized: "没有删除：\(message)")
        case nil: selected ? String(localized: "已勾选") : String(localized: "未勾选")
        }
    }

    private static func chip(_ row: CleanupModel.Row, outcome: CleanupModel.RowOutcome?) -> NativeRowChip {
        switch outcome {
        case .deleted?: chip(String(localized: "已删除"), tint: UD.success)
        // 原因悬停时看。
        case .failed(let message)?: chip(String(localized: "未删除"), tint: UD.warning, toolTip: String(localized: "没有删除：\(message)"))
        case nil:
            chip(CleanupPresentation.verdict(row.item.verdict), tint: tint(row.verdict))
        }
    }

    private static func tint(_ verdict: GitCleanupVerdict) -> Color? {
        switch verdict {
        case .safe: UD.success
        case .review: UD.warning
        case .keep: nil
        }
    }

    /// 样子同 `UDGroupChip`。
    private static func chip(_ title: String, tint: Color?, toolTip: String? = nil) -> NativeRowChip {
        NativeRowChip(string: title, font: chipFont, color: NSColor(tint ?? UD.text3), fill: NSColor(tint?.opacity(0.14) ?? UD.uw03),
                      height: NativeRowPainter.lineHeight(chipFont) + 4, radius: UD.Radius.xs, padding: 8, toolTip: toolTip)
    }
}
