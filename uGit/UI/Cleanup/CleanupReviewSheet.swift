import AppKit
import SwiftUI
import UDesignKit

/// 命令行 `cleanup-apply` 推来的清理审阅（docs/branch-cleanup.md §5）：列出复核过的待清理项（默认全选），
/// 用户勾选后点「清理」才执行；点「取消」什么也不删，agent 那头收到 `cleanup_rejected`。
///
/// 点「清理」之后面板不关：原地换成执行进度（行上逐项标出结果，可取消），做完换成结果汇总（删了几项、没删成的
/// 原因、归档位置、怎么恢复），点「完成」才关。执行中 ESC 不关面板。
struct CleanupReviewSheet: View {
    let center: CleanupCenter
    let request: CleanupCenter.Request

    static let width: CGFloat = 640

    var body: some View {
        AppKitModal(id: request.id, width: Self.width, onDismiss: dismiss) { CleanupReviewView(center: center, request: request) }
    }

    /// ESC / 点背板：审阅中等于「取消」，执行中不关，做完等于「完成」。
    private func dismiss() {
        switch (center.request(id: request.id) ?? request).phase {
        case .reviewing: center.reject(request.id)
        case .applying: break
        case .finished: center.dismiss(request.id)
        }
    }
}
/// 审阅时勾选了哪些项。
@Observable
final class CleanupReviewSelection {
    private(set) var ids: Set<String>

    init(_ ids: [String]) { self.ids = Set(ids) }

    func toggle(_ id: String) {
        if ids.remove(id) == nil { ids.insert(id) }
    }
}

final class CleanupReviewView: NSView {
    private let center: CleanupCenter
    /// 面板关掉的那一刻会话已经不在了，留着最后一次的内容，不闪回「审阅中」。
    private var request: CleanupCenter.Request
    /// 勾选状态单独放在对象里：勾一项只重画那一行和底栏的计数。
    private let selection: CleanupReviewSelection

    private let resultSymbol = NSStackView()
    private let title = UDLabel(style: UDDialogStack.titleStyle)
    private let subtitle = UDLabel(style: .note, color: UDNSColor.text2)
    private let list: HostedListView
    private let notes = NSView()
    private let status = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let detail = UDLabel(style: .label, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    private let bar = UDLinearBarView(height: 4)
    private let cancelButton = UDButtonView(String(localized: "取消"), style: .secondary)
    let confirmButton = UDButtonView(String(localized: "清理"), style: .danger, systemImage: "trash")
    private let doneButton = UDButtonView(String(localized: "完成"))
    private var measured: [String: String]?
    private var shownSummary: CleanupCenter.Summary?
    private var observation: UDObservation?

    init(center: CleanupCenter, request: CleanupCenter.Request) {
        self.center = center
        self.request = request
        selection = CleanupReviewSelection(request.items.map(\.id))
        list = HostedListView(height: 80, CleanupReviewList(center: center, initial: request, selection: selection))
        super.init(frame: .zero)
        let id = request.id
        cancelButton.onPress = { [weak self] in
            if self?.request.phase == .reviewing { center.reject(id) } else { center.cancelApplying(id) }
        }
        confirmButton.onPress = { [selection] in center.approve(id, selected: selection.ids) }
        doneButton.onPress = { center.dismiss(id) }
        // 审阅中回车就是「清理」，执行完是「完成」；同一时刻只有一个看得见。
        confirmButton.keyEquivalent = "\r"
        doneButton.keyEquivalent = "\r"
        doneButton.setAccessibilityIdentifier("cleanup-review-done")
        title.setAccessibilityIdentifier("cleanup-review-result")
        status.setAccessibilityIdentifier("cleanup-apply-progress")
        // 进度条占满余下的宽度，文字先截断。
        bar.widthAnchor.constraint(greaterThanOrEqualToConstant: 60).isActive = true
        bar.setAccessibilityElement(false)

        let header = UDDialogStack.row([resultSymbol, UDDialogStack.group([title, subtitle], spacing: 4)], spacing: UD.Space.sm)
        header.alignment = .top
        resultSymbol.setHuggingPriority(.required, for: .horizontal)
        let progress = UDDialogStack.group([status, detail], spacing: 2)
        let footer = UDDialogStack.row([progress, bar, cancelButton, confirmButton, doneButton], spacing: UD.Space.sm)
        let content = UDDialogStack(rows: [header, WellView(list), notes], footer: footer)
        content.spacing = UD.Space.md
        pin(content)
        UDKeyLoop.connect([cancelButton, confirmButton, doneButton])
        observation = UDObservation { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func render() {
        request = center.request(id: request.id) ?? request
        let applying = request.phase == .applying
        var summary: CleanupCenter.Summary?
        if case .finished(let value) = request.phase { summary = value }
        bar.isHidden = !applying
        detail.isHidden = !applying
        confirmButton.isHidden = request.phase != .reviewing
        cancelButton.isHidden = summary != nil
        doneButton.isHidden = summary == nil
        resultSymbol.isHidden = summary == nil
        updateListHeight()

        switch request.phase {
        case .reviewing:
            title.text = String(localized: "AI 工具请求清理 \(request.items.count) 项")
            subtitle.text = String(localized: "勾选要删除的项后点「清理」。删除的分支可以在清理记录里恢复；工作树里没提交的改动和未跟踪的文件会先归档，忽略的文件（如 node_modules）不保留。")
            status.text = String(localized: "已选 \(selection.ids.count) / \(request.items.count) 项")
            confirmButton.isEnabled = !selection.ids.isEmpty
        case .applying:
            let progress = center.applyProgress[request.id] ?? CleanupModel.ApplyProgress(total: request.approved.count)
            title.text = String(localized: "正在清理 \(progress.total) 项…")
            subtitle.text = String(localized: "先重新核对扫描结果，再逐项删除；行上会标出每一项的结果。点「取消」会在做完正在进行的这一步后停下，已经删掉的不会恢复。")
            status.text = CleanupApplyText.title(progress)
            let failed = progress.failed > 0 ? String(localized: "\(progress.failed) 项未删除") + " · " : ""
            detail.text = failed + CleanupApplyText.detail(progress)
            detail.color = progress.failed > 0 ? UDNSColor.warning : UDNSColor.text3
            bar.progress = progress.fraction
            cancelButton.title = progress.isCancelling ? String(localized: "正在停止…") : String(localized: "取消")
            cancelButton.isLoading = progress.isCancelling
            cancelButton.isEnabled = !progress.isCancelling
            // ⌘.：macOS 里「停止」的惯用快捷键。
            cancelButton.keyEquivalent = "."
            cancelButton.keyEquivalentModifierMask = .command
            cancelButton.toolTip = String(localized: "做完正在进行的这一步就停下，之后的不再开始；已经删掉的不会恢复（⌘.）")
        case .finished(let summary):
            title.text = CleanupReviewText.headline(summary)
            subtitle.text = CleanupReviewText.counts(summary) ?? ""
            subtitle.color = summary.problemCount > 0 ? UDNSColor.warning : UDNSColor.text2
            status.text = ""
        }
        subtitle.isHidden = subtitle.text.isEmpty
        if summary != shownSummary { show(summary) }
        notes.isHidden = notes.subviews.isEmpty
    }

    /// 没删成的行多一行原因，整个列表跟着变高；其余结果不影响高度。
    private func updateListHeight() {
        let failures = CleanupReviewList.failures(of: request, in: center)
        guard failures != measured else { return }
        measured = failures
        list.contentHeight = CleanupReviewList.height(of: request, failures: failures, width: CleanupReviewSheet.width - UDDialogStack.insets.left - UDDialogStack.insets.right)
    }

    private func show(_ summary: CleanupCenter.Summary?) {
        shownSummary = summary
        for view in resultSymbol.arrangedSubviews + notes.subviews { view.removeFromSuperview() }
        guard let summary else { return }
        let problem = summary.problemCount > 0 || summary.cancelled
        resultSymbol.addArrangedSubview(UDSymbolView(problem ? "exclamationmark.triangle.fill" : "checkmark.circle.fill", size: 16,
                                                     color: problem ? UDNSColor.warning : UDNSColor.success))
        if let view = Self.notes(for: summary) { notes.pin(view) }
    }

    /// 归档位置（可在 Finder 中显示）与怎么恢复。
    private static func notes(for summary: CleanupCenter.Summary) -> NSView? {
        func line(_ text: String, style: UDTextStyle, lines: Int = 0) -> UDLabel {
            let label = UDLabel(text, style: style, color: UDNSColor.text3, lines: lines, truncation: .byTruncatingMiddle, yieldsWidth: true)
            label.isSelectable = true
            return label
        }
        var rows: [NSView] = []
        if !summary.archives.isEmpty {
            let reveal = UDButtonView(String(localized: "在 Finder 中显示"), style: .link) {
                NSWorkspace.shared.activateFileViewerSelecting(summary.archives.map { URL(fileURLWithPath: $0) })
            }
            rows.append(UDDialogStack.row([UDLabel(String(localized: "归档位置"), style: .note, color: UDNSColor.text2), UDDialogStack.spacer(), reveal]))
            rows += summary.archives.prefix(5).map { line(RepositoryListItem.abbreviatingHome($0), style: .metric, lines: 1) }
            if summary.archives.count > 5 { rows.append(line(String(localized: "另有 \(summary.archives.count - 5) 个"), style: .label)) }
        }
        rows += CleanupReviewText.restoreHints(summary).map { line($0, style: .note) }
        return rows.isEmpty ? nil : UDDialogStack.group(rows, spacing: UD.Space.xs)
    }
}

/// 按仓库分组的待清理项（原生表格 + 自绘行，一次可能推来几百个分支）：矮于上限贴内容高，超过就在里面滚。
///
/// 每项：勾选框（执行后换成结果标记）、名字与结论、依据；没删成的多一行原因，执行后右边写结果。点行等于点勾选框。
private struct CleanupReviewList: View {
    let center: CleanupCenter
    let initial: CleanupCenter.Request
    let selection: CleanupReviewSelection

    @State private var groups = BodyMemo<[CleanupCenter.Item], [Group]>()

    private var request: CleanupCenter.Request { center.request(id: initial.id) ?? initial }

    private struct Group {
        var title: String
        var items: [CleanupCenter.Item]
    }

    private struct Row: Identifiable, Equatable {
        let entry: CleanupCenter.Item
        /// 没删成的原因（行会高一截，所以算在行的数据里；其余结果在画的时候读）。
        let failure: String?
        var id: String { entry.id }
    }

    private static let maxHeight: CGFloat = 360
    private static let metrics = NativeListMetrics(rowSpacing: 0, inset: UD.Space.sm, showsScroller: true)
    private static let titleHeight: CGFloat = 16

    var body: some View {
        let groups = groups(request.items) { Self.groups(request.items) }
        let failures = Self.failures(of: request, in: center)
        let rows = groups.map { $0.items.map { Row(entry: $0, failure: failures[$0.id]) } }
        NativeList(
            sections: groups.indices.map { index in
                NativeListSection(header: .init(height: Self.headerHeight(index), view: { ListCaptionHeader(groups[index].title, style: UDTextStyle(size: 12, line: 15, weight: .medium), color: UDNSColor.text2, inset: 0, bottomInset: 0) }, token: groups[index].title), rows: rows[index])
            },
            metrics: Self.metrics,
            elementHeight: { CleanupReviewRow.height($0.entry, failure: $0.failure, width: $1) },
            row: { row, _ in
                CleanupReviewRow.row(row.entry, failure: row.failure, outcome: outcome(row.entry),
                                     isSelected: isReviewing ? selection.ids.contains(row.id) : request.approved.contains(row.id), isReviewing: isReviewing)
            },
            onClick: { row, _ in
                if isReviewing { selection.toggle(row.id) }
            },
            onCheckbox: { selection.toggle($0.id) },
            menu: { row in
                guard let failure = row.failure else { return nil }
                let menu = NSMenu()
                menu.addItem(MenuAction.item(String(localized: "复制"), systemImage: "doc.on.doc") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(failure, forType: .string)
                })
                return menu
            },
            accessibilityLabel: String(localized: "待清理的项")
        )
    }

    private var isReviewing: Bool { request.phase == .reviewing }

    private static func headerHeight(_ index: Int) -> CGFloat { titleHeight + (index == 0 ? UD.Space.sm : UD.Space.md) }

    private static func groups(_ items: [CleanupCenter.Item]) -> [Group] {
        var result: [Group] = []
        var index: [String: Int] = [:]
        for item in items {
            if let position = index[item.repositoryPath] {
                result[position].items.append(item)
            } else {
                index[item.repositoryPath] = result.count
                result.append(Group(title: item.repositoryTitle, items: [item]))
            }
        }
        return result
    }

    /// 执行中 / 执行后各行的结果（审阅中为空）。
    private static func outcomes(of request: CleanupCenter.Request, in center: CleanupCenter) -> [String: CleanupCenter.ItemOutcome] {
        switch request.phase {
        case .reviewing: [:]
        case .applying: center.applyOutcomes[request.id] ?? [:]
        case .finished(let summary): summary.outcomes
        }
    }

    private func outcome(_ entry: CleanupCenter.Item) -> CleanupCenter.ItemOutcome? { Self.outcomes(of: request, in: center)[entry.id] }

    /// 没删成的项（`Item.id` → 原因）。
    static func failures(of request: CleanupCenter.Request, in center: CleanupCenter) -> [String: String] {
        outcomes(of: request, in: center).compactMapValues { if case .notDeleted(let message) = $0 { message } else { nil } }
    }

    /// 贴内容的高度，最高 `maxHeight`。
    static func height(of request: CleanupCenter.Request, failures: [String: String], width: CGFloat) -> CGFloat {
        var total = metrics.bottomPadding
        for (index, group) in groups(request.items).enumerated() {
            total += headerHeight(index)
            for item in group.items {
                total += CleanupReviewRow.height(item, failure: failures[item.id], width: width)
                if total >= maxHeight { return maxHeight }
            }
        }
        return total
    }
}

private enum CleanupReviewRow {
    private static let nameFont = DrawFont.mono(12)
    private static let chipFont = DrawFont.system(11)
    private static let detailFont = DrawFont.system(11.5)
    private static let outcomeFont = DrawFont.system(11)
    private static let markSize: CGFloat = 16
    private static let nameHeight = NativeRowPainter.lineHeight(chipFont) + 4
    private static let topPadding = UD.Space.xs
    private static let linePitch: CGFloat = 2

    static func height(_ entry: CleanupCenter.Item, failure: String?, width: CGFloat) -> CGFloat {
        let text = width - (UD.Space.sm * 2) - markSize - UD.Space.sm - (failure == nil ? 0 : outcomeWidth(.notDeleted("")) + UD.Space.sm)
        var height = topPadding + nameHeight + linePitch + NativeRowPainter.height(detailText(entry.item), width: text)
        if let failure { height += linePitch + NativeRowPainter.height(failureText(failure), width: text) }
        return height
    }

    static func row(_ entry: CleanupCenter.Item, failure: String?, outcome: CleanupCenter.ItemOutcome?, isSelected: Bool, isReviewing: Bool) -> NativeRow {
        let item = entry.item
        let name = RepositoryListItem.abbreviatingHome(item.name)
        let verdict = CleanupPresentation.verdict(item.verdict)
        let tint = item.verdict == "safe" ? UD.success : UD.warning
        let detail = detailText(item)
        var lines: [[NativeRow.Item]] = [
            [
                .symbol(.init(name: CleanupPresentation.symbol(kind: item.kind), size: 11, color: NativeRowInk.text3, width: 14)),
                .text(.init(string: name, font: nameFont, color: NativeRowInk.text, truncation: .byTruncatingMiddle)),
                .chip(.init(string: verdict, font: chipFont, color: NSColor(tint), fill: NSColor(tint.opacity(0.14)), height: nameHeight,
                            radius: UD.Radius.xs, padding: 8)),
            ],
            [.text(detail)],
        ]
        if let failure { lines.append([.text(failureText(failure))]) }
        var items: [NativeRow.Item] = [isReviewing ? .checkbox(isSelected ? .on : .off, style: .box) : mark(outcome, isSelected: isSelected), .lines(lines)]
        let label = outcome.map(CleanupReviewText.label)
        if let outcome, let label {
            items.append(.text(.init(string: label, font: outcomeFont, color: ink(outcome), width: outcomeWidth(outcome))))
        }
        let state = isReviewing ? (isSelected ? String(localized: "已勾选") : String(localized: "未勾选")) : label ?? String(localized: "等待中")
        return NativeRow(
            items: items, spacing: UD.Space.sm, lineSpacing: UD.Space.xs, linePitch: linePitch, topInset: topPadding, leading: 0, trailing: 0,
            highlightsOnHover: false,
            accessibility: .init(label: [item.name, verdict, detail.string, failure].compactMap { $0 }.joined(separator: "，"), value: state,
                                 isSelected: isReviewing && isSelected, isButton: isReviewing))
    }

    private static func outcomeWidth(_ outcome: CleanupCenter.ItemOutcome) -> CGFloat {
        NativeRowPainter.measure(CleanupReviewText.label(outcome), outcomeFont)
    }

    /// 执行中 / 执行后行首的状态标记（代替勾选框）：删了 ✓、没删成 ⚠、没勾选 / 没开始 −、还没轮到的勾选项 ○。
    private static func mark(_ outcome: CleanupCenter.ItemOutcome?, isSelected: Bool) -> NativeRow.Item {
        let (symbol, color): (String, NSColor) = switch outcome {
        case .deleted: ("checkmark.circle.fill", NativeRowInk.success)
        case .notDeleted: ("exclamationmark.triangle.fill", NativeRowInk.warning)
        case .skipped, .notStarted: ("minus.circle", NativeRowInk.text4)
        case nil: (isSelected ? "circle" : "minus.circle", NativeRowInk.text4)
        }
        return .symbol(.init(name: symbol, size: 13, color: color, width: markSize))
    }

    private static func ink(_ outcome: CleanupCenter.ItemOutcome) -> NSColor {
        switch outcome {
        case .deleted: NativeRowInk.success
        case .notDeleted: NativeRowInk.warning
        case .skipped, .notStarted: NativeRowInk.text3
        }
    }

    /// 依据与原因整段显示，不截（实际最多几行）。
    private static let unlimitedLines = 100

    private static func failureText(_ message: String) -> NativeRowText {
        .init(string: message, font: detailFont, color: NativeRowInk.warning, maxLines: unlimitedLines)
    }

    private static func detailText(_ item: ControlCleanupItem) -> NativeRowText {
        var parts = item.reasons.map(CleanupPresentation.reason)
        if let count = item.uniqueCommitCount, count > 0 {
            parts.append(String(localized: "\(count) 个提交不在主分支"))
        }
        if let changes = item.changes, changes.trackedCount + changes.untrackedCount > 0 {
            parts.append(String(localized: "\(changes.trackedCount) 个改动、\(changes.untrackedCount) 个未跟踪文件将先归档"))
        }
        if let branch = item.branch {
            parts.append(String(localized: "分支 \(branch)"))
        }
        return .init(string: parts.joined(separator: " · "), font: detailFont, color: NativeRowInk.text3, maxLines: unlimitedLines)
    }
}
