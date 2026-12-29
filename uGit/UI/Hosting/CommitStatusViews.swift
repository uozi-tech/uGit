import AppKit
import HostingKit
import SwiftUI
import UDesignKit

extension CommitCheckState {
    var symbolName: String {
        switch self {
        case .success: "checkmark.circle.fill"
        case .pending: "clock.fill"
        case .failure: "xmark.circle.fill"
        }
    }

    var label: String {
        switch self {
        case .success: String(localized: "通过")
        case .pending: String(localized: "进行中")
        case .failure: String(localized: "失败")
        }
    }

    @MainActor var color: Color {
        switch self {
        case .success: UD.success
        case .pending: UD.warning
        case .failure: UD.danger
        }
    }
}

/// CI 明细：汇总行 + 每项检查（状态、名称、说明、来源）。有网页地址的检查整行可点，在浏览器里打开。
/// History 行 hover 浮层与 PR 详情共用的 SwiftUI 外壳，内容见 `CommitChecksPanelView`。
struct CommitChecksPanel: View {
    typealias Presentation = CommitChecksPanelView.Presentation

    let summary: CommitStatusSummary?
    /// 还没查到（或没有可用账号）时为 nil。
    let entry: CommitStatusStore.Entry?
    var presentation: Presentation = .floating
    var onRefresh: (() -> Void)?
    /// 正在查（点了刷新、或排队 / 请求中）：刷新图标转圈。
    var isRefreshing = false
    /// 面板出现、且还没有每项检查的明细时调（列表批量查询只拿到总结论）。
    var loadDetails: (() -> Void)?
    /// 打开某项检查的网页（调用处传 `repository.openWebPage`，测试里换成记录用的闭包）。
    let onOpen: (URL) -> Void

    static let width: CGFloat = 340

    var body: some View {
        AppKitBlock(make: { CommitChecksPanelView(presentation, hasRefresh: onRefresh != nil) }, update: { view in
            view.onRefresh = onRefresh
            view.loadDetails = loadDetails
            view.onOpen = onOpen
            view.show(summary: summary, entry: entry, isRefreshing: isRefreshing)
        })
        .frame(width: presentation == .floating ? Self.width : nil)
    }
}

/// CI 明细的内容。高度贴内容，检查很多时列表限高、自己滚。
final class CommitChecksPanelView: BlockView {
    enum Presentation {
        /// 浮层：实底加描边（浮在别的内容上面），说明可以另起一行。
        case floating
        /// 嵌在页面里：一圈细边（不铺灰底、不再套卡）；每项检查一行。
        case inline
    }

    var onRefresh: (() -> Void)?
    var loadDetails: (() -> Void)?
    var onOpen: (URL) -> Void = { _ in }

    private let presentation: Presentation
    private let stateIcon = NSStackView()
    private let title = UDLabel(style: UDTextStyle(size: 12.5, line: 17, weight: .medium), lines: 1, yieldsWidth: true)
    /// 嵌在页面里、没有检查可列时只占一行：标题后面直接写现状。
    private let inlineNote = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let time = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private let refresh = UDRefreshButtonView(side: 22, accessibilityName: String(localized: "重新查询"))
    private let rule = BorderLineView()
    private let note = UDLabel(style: .label, color: UDNSColor.text3)
    private let noteRow = NSView()
    private let list = NativeListView<Row>()
    private lazy var listHeight = list.heightAnchor.constraint(equalToConstant: 0)
    private var rows: [Row] = []
    /// 已经为哪个状态要过明细（同一个状态只要一次）。
    private var requestedDetails = false

    /// 同名的检查可能有好几条，按次序认。
    private struct Row: Identifiable, Equatable {
        let check: CommitCheck
        let id: Int
    }

    private static let maxListHeight: CGFloat = 300

    init(_ presentation: Presentation, hasRefresh: Bool) {
        self.presentation = presentation
        super.init(frame: .zero)
        let isInline = presentation == .inline
        refresh.isHidden = !hasRefresh
        refresh.toolTip = String(localized: "重新查询")
        refresh.onPress = { [weak self] in self?.onRefresh?() }
        time.setContentCompressionResistancePriority(.required, for: .horizontal)
        title.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        let header = UDDialogStack.row([stateIcon, title, inlineNote, UDDialogStack.spacer(), time, refresh], spacing: UD.Space.xs)
        let headerBox = NSView()
        header.translatesAutoresizingMaskIntoConstraints = false
        headerBox.addSubview(header)
        noteRow.pin(note, inset: UD.Space.md)
        let column = NSStackView(views: [headerBox, rule, noteRow, list])
        column.orientation = .vertical
        column.alignment = .leading
        column.spacing = 0
        column.setCustomSpacing(isInline ? 0 : UD.Space.xs, after: rule)
        pin(column)
        rule.isHidden = isInline
        NSLayoutConstraint.activate([
            headerBox.heightAnchor.constraint(equalToConstant: 36), header.centerYAnchor.constraint(equalTo: headerBox.centerYAnchor),
            header.leadingAnchor.constraint(equalTo: headerBox.leadingAnchor, constant: UD.Space.md),
            header.trailingAnchor.constraint(equalTo: headerBox.trailingAnchor, constant: isInline ? -UD.Space.sm : -UD.Space.md),
            rule.heightAnchor.constraint(equalToConstant: 1), listHeight,
        ] + column.views.map { $0.widthAnchor.constraint(equalTo: column.widthAnchor) })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(summary: CommitStatusSummary?, entry: CommitStatusStore.Entry?, isRefreshing: Bool) {
        let isInline = presentation == .inline
        stateIcon.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let summary { stateIcon.addArrangedSubview(CommitCheckStateIcon.view(summary.state, size: 13)) }
        stateIcon.isHidden = summary == nil
        title.text = summary.map(Self.headline) ?? String(localized: "CI 状态")
        let empty = entry == nil ? String(localized: "正在查询…") : entry?.failed == true
            ? String(localized: "查询失败（提交可能还没推送到远端）") : String(localized: "该提交没有 CI 检查")
        inlineNote.text = empty
        inlineNote.isHidden = summary != nil || !isInline
        time.isHidden = entry == nil || (summary == nil && isInline)
        time.text = entry.map { UFormat.relative($0.fetchedAt) } ?? ""
        refresh.isRefreshing = isRefreshing

        let lists = summary?.checksIncluded == true
        note.text = summary == nil ? empty : String(localized: "正在读取检查明细…")
        noteRow.isHidden = lists || (summary == nil && isInline)
        list.isHidden = !lists
        rows = lists ? (summary?.checks ?? []).enumerated().map { Row(check: $1, id: $0) } : []
        if lists { showList() }
        heightChanged()

        // 还没有每项检查的明细（只有总结论，或还没查到）。
        let needsDetails = summary?.checksIncluded != true && entry?.failed != true
        if needsDetails, !requestedDetails, let loadDetails { DispatchQueue.main.async { loadDetails() } }
        requestedDetails = needsDetails
    }

    private var metrics: NativeListMetrics {
        NativeListMetrics(rowHeight: CommitCheckRow.singleLineHeight, rowSpacing: presentation == .inline ? 1 : 2, inset: UD.Space.xs, bottomPadding: UD.Space.xs, showsScroller: true)
    }

    /// 检查列表（原生表格 + 自绘行，大仓库一个提交能有几百项）：矮于上限贴内容高，超过就在里面滚。
    ///
    /// 有网页地址的行可点（悬停高亮、指针变手形、行尾一个不带框的箭头），点了在浏览器里打开；没有地址的只是一行文字，不响应点击。
    private func showList() {
        let singleLine = presentation == .inline, metrics = metrics
        list.show(NativeList(
            sections: [NativeListSection(rows: rows)],
            metrics: metrics,
            elementHeight: singleLine ? nil : { row, width in CommitCheckRow.height(row.check, width: width - metrics.inset * 2) },
            row: { row, hovered in CommitCheckRow.row(row.check, singleLine: singleLine, hovered: hovered) },
            onClick: { [weak self] row, _ in
                if let url = row.check.targetURL { self?.onOpen(url) }
            },
            accessibilityLabel: String(localized: "CI 检查")
        ))
        adapt(to: bounds.width)
    }

    override func adapt(to width: CGFloat) {
        guard !rows.isEmpty, width > 0 else { return }
        let metrics = metrics
        let total = rows.reduce(metrics.bottomPadding) {
            $0 + (presentation == .inline ? metrics.rowHeight : CommitCheckRow.height($1.check, width: width - metrics.inset * 2)) + metrics.rowSpacing
        }
        let height = min(total, Self.maxListHeight)
        if listHeight.constant != height { listHeight.constant = height }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let radius = presentation == .floating ? 9 : UD.Radius.md
        if presentation == .floating {
            UDNSColor.overlay.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5).stroke()
    }

    /// 「2 项失败 · 1 项进行中 · 5 项通过」。
    static func headline(_ summary: CommitStatusSummary) -> String {
        // 只有总结论（明细还在路上）：先写结论。
        guard summary.checksIncluded else { return summary.state.label }
        let counts = summary.counts
        return [CommitCheckState.failure, .pending, .success].compactMap { state in
            guard let count = counts[state], count > 0 else { return nil }
            return String(localized: "\(count) 项\(state.label)")
        }.joined(separator: " · ")
    }
}

/// CI 状态小图标。
enum CommitCheckStateIcon {
    static func view(_ state: CommitCheckState, size: CGFloat) -> NSView {
        let icon = UDSymbolView(state.symbolName, size: size, weight: .semibold, color: NSColor(state.color))
        icon.setAccessibilityElement(true)
        icon.setAccessibilityRole(.image)
        icon.setAccessibilityLabel(state.label)
        return icon
    }
}

/// 一项检查：状态、名称、说明。一行排完（名称在前、说明在后），或者说明另起一行（窄浮层）。
enum CommitCheckRow {
    private static let titleFont = DrawFont.system(12)
    private static let inlineDetailFont = DrawFont.system(11.5)
    private static let detailFont = DrawFont.system(11)
    private static let iconWidth: CGFloat = 13
    private static let arrowWidth: CGFloat = 14
    private static let verticalPadding: CGFloat = 5

    static let singleLineHeight = NativeRowPainter.lineHeight(titleFont) + UD.Space.xs * 2

    static func height(_ check: CommitCheck, width: CGFloat) -> CGFloat {
        var height = verticalPadding * 2 + NativeRowPainter.lineHeight(titleFont)
        let text = detailText(check)
        guard !text.string.isEmpty else { return height }
        let arrow = check.targetURL == nil ? 0 : arrowWidth + UD.Space.sm
        height += 1 + NativeRowPainter.height(text, width: width - UD.Space.xs * 2 - iconWidth - UD.Space.sm - arrow)
        return height
    }

    private static func detailText(_ check: CommitCheck) -> NativeRowText {
        .init(string: detail(check), font: detailFont, color: NativeRowInk.text3, maxLines: 2)
    }

    static func row(_ check: CommitCheck, singleLine: Bool, hovered: Bool) -> NativeRow {
        let linked = check.targetURL != nil
        let icon = NativeRow.Item.symbol(.init(name: check.state.symbolName, size: 11, weight: .semibold, color: NSColor(check.state.color), width: iconWidth))
        let title = NativeRowText(string: title(check), font: titleFont, color: NativeRowInk.text, truncation: .byTruncatingMiddle, priority: 1)
        var items = [icon]
        if singleLine {
            items += [.text(title), .text(.init(string: detail(check), font: inlineDetailFont, color: NativeRowInk.text3)), .spacer(min: 0)]
        } else {
            let detail = detailText(check)
            items.append(.lines([[.text(title)]] + (detail.string.isEmpty ? [] : [[.text(detail)]])))
        }
        if linked {
            items.append(.symbol(.init(name: "arrow.up.right", size: 9.5, weight: .semibold, color: hovered ? NativeRowInk.text2 : NativeRowInk.text4, width: arrowWidth)))
        }
        return NativeRow(
            items: items, spacing: UD.Space.sm, topInset: singleLine ? nil : verticalPadding, leading: singleLine ? UD.Space.sm : UD.Space.xs,
            trailing: singleLine ? UD.Space.sm : UD.Space.xs, highlightsOnHover: linked, usesLinkCursor: linked,
            toolTip: linked ? String(localized: "在浏览器中打开") : "",
            accessibility: .init(label: accessibilityText(check), hint: linked ? String(localized: "在浏览器中打开") : nil, isButton: linked))
    }

    static func title(_ check: CommitCheck) -> String {
        check.name.isEmpty ? check.rawState : check.name
    }

    /// 「GitHub Actions · Successful in 2m」：来源 + 说明（没有说明时用平台的原始状态）。
    static func detail(_ check: CommitCheck) -> String {
        [check.appName, check.description.isEmpty ? check.rawState : check.description]
            .compactMap { $0 }
            .filter { !$0.isEmpty }
            .joined(separator: " · ")
    }

    static func accessibilityText(_ check: CommitCheck) -> String {
        [title(check), check.state.label, detail(check)].filter { !$0.isEmpty }.joined(separator: "，")
    }
}
