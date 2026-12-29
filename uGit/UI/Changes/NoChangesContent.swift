import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 「没有本地改动」页的版式：限宽的一块内容在栏里竖向居中偏上，不铺底色——
/// 建议是一组细线分隔的行（行首小图标 + 标题 + 说明 + 键帽 + 按钮），远端相关的那条只靠强调色图标与主按钮
/// 突出；栏够高时下面接当前分支的「最近提交」，点一条去历史页看它。窗口小到放不下时整块可以滚动。
struct NoChangesContent: View {
    let summary: String
    let suggestions: [NoChangesSuggestion]
    let recent: NoChangesRecentCommits
    /// 当前分支名（「最近提交」标题旁）；分离头指针时为 nil。
    let branch: String?
    /// 仓库有写操作在跑：会动仓库的建议置灰。
    let isBusy: Bool
    let run: (NoChangesSuggestion) -> Void
    let openIntegrationSettings: () -> Void
    let openCommit: (GitCommit) -> Void
    let openHistory: () -> Void

    var body: some View {
        AppKitPane(make: { NoChangesPageView() }, update: { $0.show(self) })
    }

    /// 决定画成什么样的那几项（动作不算）。
    fileprivate var look: NoChangesPageView.Look {
        .init(summary: summary, suggestions: suggestions, recent: recent, branch: branch, isBusy: isBusy)
    }
}

final class NoChangesPageView: NSView {
    fileprivate struct Look: Equatable {
        var summary: String
        var suggestions: [NoChangesSuggestion]
        var recent: NoChangesRecentCommits
        var branch: String?
        var isBusy: Bool
    }

    /// 当前这一版内容是按什么拼的：变了才重拼，拖窗口时不逐像素重建。
    private struct Built: Equatable {
        var look: Look
        var compact: Bool
        var commitLimit: Int
    }

    private let scroll = OverlayScrollView()
    private let page = FlippedView()
    private let column = NSView()
    private var content: NoChangesContent?
    private var built: Built?

    init() {
        super.init(frame: .zero)
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.pinContentInsets(NSEdgeInsetsZero)
        scroll.documentView = page
        pin(scroll)
        setAccessibilityIdentifier("no-local-changes")

        let above = NSLayoutGuide(), below = NSLayoutGuide()
        page.addLayoutGuide(above)
        page.addLayoutGuide(below)
        for view in [page, column] { view.translatesAutoresizingMaskIntoConstraints = false }
        page.addSubview(column)
        let clip = scroll.contentView
        // 内容不足一屏时撑到一屏高再居中偏上；超过时贴着内容高，从顶部滚起。
        let fits = page.heightAnchor.constraint(equalTo: clip.heightAnchor)
        fits.priority = .init(100)
        let wide = column.widthAnchor.constraint(equalTo: page.widthAnchor)
        wide.priority = .init(480)
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: clip.leadingAnchor), page.topAnchor.constraint(equalTo: clip.topAnchor),
            page.widthAnchor.constraint(equalTo: clip.widthAnchor), page.heightAnchor.constraint(greaterThanOrEqualTo: clip.heightAnchor), fits,
            above.topAnchor.constraint(equalTo: page.topAnchor), above.bottomAnchor.constraint(equalTo: column.topAnchor),
            below.topAnchor.constraint(equalTo: column.bottomAnchor), below.bottomAnchor.constraint(equalTo: page.bottomAnchor),
            above.heightAnchor.constraint(equalTo: below.heightAnchor, multiplier: NoChangesLayout.topBias / (1 - NoChangesLayout.topBias)),
            column.centerXAnchor.constraint(equalTo: page.centerXAnchor), wide,
            column.widthAnchor.constraint(lessThanOrEqualTo: page.widthAnchor),
            column.widthAnchor.constraint(lessThanOrEqualToConstant: NoChangesLayout.maxContentWidth + NoChangesLayout.horizontalPadding * 2),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ content: NoChangesContent) {
        self.content = content
        rebuildIfNeeded()
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        rebuildIfNeeded()
    }

    private func rebuildIfNeeded() {
        guard let content, bounds.width > 0, bounds.height > 0 else { return }
        let limit = content.recent == .hidden ? 0
            : NoChangesLayout.recentCommitLimit(height: bounds.height, suggestionCount: content.suggestions.count)
        let next = Built(look: content.look, compact: bounds.width < NoChangesLayout.compactWidth, commitLimit: limit)
        guard next != built else { return }
        built = next
        column.subviews.forEach { $0.removeFromSuperview() }
        var sections = [header(next.look.summary), suggestionList(next)]
        if limit > 0 { sections.append(recentCommits(next)) }
        column.pin(UDDialogStack.group(sections, spacing: NoChangesLayout.sectionSpacing),
                   vertical: NoChangesLayout.verticalPadding, horizontal: NoChangesLayout.horizontalPadding)
    }

    // MARK: - 标题

    private func header(_ summary: String) -> NSView {
        let title = UDLabel(String(localized: "没有本地改动"), style: UDTextStyle(size: 19, line: 26, weight: .semibold))
        title.markAsHeading()
        let detail = UDLabel(summary, style: .body, color: UDNSColor.text2)
        // 文字控件的无障碍元素是它的 cell。
        detail.cell?.setAccessibilityIdentifier("no-changes-summary")
        let texts = UDDialogStack.group([title, detail], spacing: UD.Space.xxs)
        texts.setHuggingPriority(.init(1), for: .horizontal)
        return UDDialogStack.row([NoChangesGlyphView(), texts], spacing: UD.Space.xl)
    }

    private func sectionLabel(_ title: String) -> UDLabel {
        let label = UDLabel(title, style: UDTextStyle(size: 11.5, line: 16, weight: .medium), color: UDNSColor.text3, lines: 1)
        label.markAsHeading()
        return label
    }

    /// 小节标题行：固定高度，内容靠上，下面的空就是和列表的间距。
    private func sectionHeader(_ row: NSView) -> NSView {
        let box = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(row)
        NSLayoutConstraint.activate([
            box.heightAnchor.constraint(equalToConstant: NoChangesLayout.sectionLabelHeight), row.topAnchor.constraint(equalTo: box.topAnchor),
            row.leadingAnchor.constraint(equalTo: box.leadingAnchor), row.trailingAnchor.constraint(equalTo: box.trailingAnchor),
        ])
        return box
    }

    // MARK: - 建议

    private func suggestionList(_ built: Built) -> NSView {
        var rows: [NSView] = [sectionHeader(sectionLabel(String(localized: "接下来")))]
        for (index, suggestion) in built.look.suggestions.enumerated() {
            if index > 0 {
                let line = NSView()
                let hairline = HairlineView()
                hairline.translatesAutoresizingMaskIntoConstraints = false
                line.addSubview(hairline)
                NSLayoutConstraint.activate([
                    hairline.leadingAnchor.constraint(equalTo: line.leadingAnchor, constant: NoChangesLayout.textInset),
                    hairline.trailingAnchor.constraint(equalTo: line.trailingAnchor),
                    hairline.topAnchor.constraint(equalTo: line.topAnchor), hairline.bottomAnchor.constraint(equalTo: line.bottomAnchor),
                ])
                rows.append(line)
            }
            rows.append(suggestionRow(suggestion, disabled: suggestion.needsIdleRepository && built.look.isBusy, compact: built.compact))
        }
        return UDDialogStack.group(rows, spacing: 0)
    }

    /// 一条建议：行首圆角小方块里的图标、标题、说明（没有说明的写菜单路径）、快捷键键帽、按钮。窄栏时按钮换到文字下面。
    private func suggestionRow(_ suggestion: NoChangesSuggestion, disabled: Bool, compact: Bool) -> NSView {
        let title = UDLabel(suggestion.title, style: UDTextStyle(size: 13, line: 18, weight: .medium))
        let detail = UDLabel(suggestion.detail ?? suggestion.menuPath, style: .note, color: suggestion.detail == nil ? UDNSColor.text3 : UDNSColor.text2)
        let button = UDButtonView(suggestion.actionTitle, style: suggestion.isPrimary ? .primary : .secondary, height: 28) { [weak self] in
            self?.content?.run(suggestion)
        }
        button.isEnabled = !disabled
        button.toolTip = disabled ? String(localized: "仓库正在更新，稍后再试") : suggestion.actionTitle
        button.setAccessibilityIdentifier("no-changes-action:\(suggestion.id)")
        button.setContentCompressionResistancePriority(.init(492), for: .horizontal)
        let shortcut = suggestion.menuHint.shortcut.map { keys in
            let badge = UDBadgeView(key: keys)
            badge.toolTip = suggestion.menuPath
            badge.setAccessibilityLabel(String(localized: "快捷键 \(keys)"))
            return badge
        }

        var lines: [NSView] = [title, detail]
        if suggestion == .openInEditor(editor: nil) {
            let link = UDButtonView(String(localized: "打开设置 › 集成"), style: .link) { [weak self] in self?.content?.openIntegrationSettings() }
            lines.append(UDDialogStack.row([link, UDDialogStack.spacer()], spacing: 0))
        }
        if compact { lines.append(UDDialogStack.row([button] + (shortcut.map { [$0] } ?? []) + [UDDialogStack.spacer()], spacing: UD.Space.sm)) }
        let texts = UDDialogStack.group(lines, spacing: 2)
        if lines.count > 2 { texts.setCustomSpacing(UD.Space.xs + 2, after: detail) }
        texts.setHuggingPriority(.init(1), for: .horizontal)

        let tile = NoChangesTileView(symbol: suggestion.systemImage, isPrimary: suggestion.isPrimary)
        let row = UDDialogStack.row([tile, texts] + (compact ? [] : (shortcut.map { [$0] } ?? []) + [button]), spacing: NoChangesLayout.tileSpacing)
        // 窄栏时按钮在文字下面，行变高：图标顶对齐标题，不悬在中间。
        if compact { row.alignment = .top }
        let card = NSView()
        card.pin(row, vertical: 9, horizontal: 0)
        card.setAccessibilityElement(true)
        card.setAccessibilityRole(.group)
        card.setAccessibilityIdentifier("no-changes-card:\(suggestion.id)")
        return card
    }

    // MARK: - 最近提交

    private func recentCommits(_ built: Built) -> NSView {
        let branch = UDLabel(built.look.branch ?? "", style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        branch.isHidden = built.look.branch == nil
        let all = UDButtonView(String(localized: "查看全部"), style: .link) { [weak self] in self?.content?.openHistory() }
        all.toolTip = String(localized: "在「历史」页查看当前分支的全部提交")
        all.setAccessibilityIdentifier("no-changes-open-history")
        var rows = [sectionHeader(UDDialogStack.row([sectionLabel(String(localized: "最近提交")), branch, UDDialogStack.spacer(), all], spacing: UD.Space.sm))]
        if case .loaded(let commits) = built.look.recent {
            for (index, commit) in commits.prefix(built.commitLimit).enumerated() {
                rows.append(NoChangesCommitRowView(commit: commit, isHead: index == 0, compact: built.compact) { [weak self] in self?.content?.openCommit(commit) })
            }
        } else {
            // 历史还没读到：先按要放的条数占位，读到后内容块不上下跳。
            let blank = NSView()
            blank.heightAnchor.constraint(equalToConstant: CGFloat(built.commitLimit) * NoChangesLayout.commitRowHeight).isActive = true
            rows.append(blank)
        }
        let list = UDDialogStack.group(rows, spacing: 0)
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.group)
        list.setAccessibilityIdentifier("no-changes-recent-commits")
        return list
    }
}

/// 标题左边的小图：线稿箱子 + 右下角一枚绿色对勾（「都提交完了」）。
private final class NoChangesGlyphView: NSView {
    init() {
        super.init(frame: .zero)
        let box = UDSymbolView("shippingbox", size: 34, weight: .light, color: UDNSColor.text3)
        let check = UDSymbolView("checkmark.circle.fill", size: 14, weight: .semibold, color: UDNSColor.success)
        for view in [box, check] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: 48), heightAnchor.constraint(equalToConstant: 44),
            box.centerXAnchor.constraint(equalTo: centerXAnchor), box.centerYAnchor.constraint(equalTo: centerYAnchor),
            check.trailingAnchor.constraint(equalTo: trailingAnchor, constant: 1), check.bottomAnchor.constraint(equalTo: bottomAnchor, constant: 1),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 建议行首的圆角小方块：远端相关的那条用强调色。
private final class NoChangesTileView: NSView {
    private let isPrimary: Bool
    private let symbol: UDSymbolView
    private var accent: UDObservation?

    init(symbol name: String, isPrimary: Bool) {
        self.isPrimary = isPrimary
        symbol = UDSymbolView(name, size: 13, weight: .medium, color: UDNSColor.text2)
        super.init(frame: .zero)
        symbol.translatesAutoresizingMaskIntoConstraints = false
        addSubview(symbol)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: NoChangesLayout.tileSize), heightAnchor.constraint(equalToConstant: NoChangesLayout.tileSize),
            symbol.centerXAnchor.constraint(equalTo: centerXAnchor), symbol.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        guard isPrimary else { return }
        accent = UDObservation { [weak self] in
            self?.symbol.color = UDNSColor.accentInk
            self?.needsDisplay = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        (isPrimary ? UDNSColor.accentTint : UDNSColor.uw04).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: UD.Radius.md, yRadius: UD.Radius.md).fill()
    }
}

/// 「最近提交」的一行：左边一小段提交线（HEAD 是实心点），标题，作者 · 时间，短 SHA。整行可点，去历史页看它。
private final class NoChangesCommitRowView: NSView {
    init(commit: GitCommit, isHead: Bool, compact: Bool, open: @escaping () -> Void) {
        super.init(frame: .zero)
        let time = UFormat.relative(commit.author.date)
        // 窄栏只留时间。
        let meta = compact ? time : "\(commit.author.name) · \(time)"
        let subject = UDLabel(commit.subject, style: UDTextStyle(size: 12.5, line: 17), lines: 1, yieldsWidth: true)
        subject.setContentHuggingPriority(.init(1), for: .horizontal)
        let detail = UDLabel(meta, style: UDTextStyle(size: 11.5, line: 16), color: UDNSColor.text3, lines: 1)
        let sha = UDLabel(commit.shortSHA, style: .metric, color: UDNSColor.text3, lines: 1)
        for label in [detail, sha] { label.setContentCompressionResistancePriority(.init(489), for: .horizontal) }
        let press = PressableView(UDDialogStack.row([CommitRailView(isHead: isHead, isRoot: commit.isRoot), subject, detail, sha], spacing: NoChangesLayout.tileSpacing),
                                  hoverOutset: UD.Space.sm)
        press.onPress = open
        press.toolTip = String(localized: "在「历史」页查看 \(commit.shortSHA)")
        press.setAccessibilityLabel(String(localized: "\(commit.subject)，\(meta)，\(commit.shortSHA)"))
        press.setAccessibilityIdentifier("no-changes-commit:\(commit.sha)")
        pin(press)
        heightAnchor.constraint(equalToConstant: NoChangesLayout.commitRowHeight).isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 提交线：点上下各一段细线（第一条上面没有；根提交下面没有——下面还有更早的提交时线一直连下去）。
private final class CommitRailView: NSView {
    private let isHead: Bool, isRoot: Bool
    private var accent: UDObservation?

    init(isHead: Bool, isRoot: Bool) {
        self.isHead = isHead
        self.isRoot = isRoot
        super.init(frame: .zero)
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: NoChangesLayout.tileSize), heightAnchor.constraint(equalToConstant: NoChangesLayout.commitRowHeight),
        ])
        guard isHead else { return }
        accent = UDObservation { [weak self] in
            _ = UDNSColor.accentInk
            self?.needsDisplay = true
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let dot = NSRect(x: bounds.midX - 3.5, y: bounds.midY - 3.5, width: 7, height: 7)
        UDNSColor.borderHi.setFill()
        if !isHead { NSRect(x: bounds.midX - 0.5, y: dot.maxY + 2, width: 1, height: bounds.maxY - dot.maxY - 2).fill() }
        if !isRoot { NSRect(x: bounds.midX - 0.5, y: 0, width: 1, height: dot.minY - 2).fill() }
        if isHead {
            UDNSColor.accentInk.setFill()
            NSBezierPath(ovalIn: dot).fill()
        } else {
            UDNSColor.text3.setStroke()
            let ring = NSBezierPath(ovalIn: dot.insetBy(dx: 0.6, dy: 0.6))
            ring.lineWidth = 1.2
            ring.stroke()
        }
    }
}
