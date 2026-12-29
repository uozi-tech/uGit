import AppKit
import GitKit
import UDesignKit

/// 清理窗口右栏：选中一项的证据详情。没选中时只有一行轻提示（主信息在左栏，右栏不和它抢）。
///
/// 标题（名字 + 结论 + 一句话说清理会做什么）| 依据 | 信息（标签列对齐）| 不在主分支的提交 | 工作树里的文件。
/// 各块同一套块标题、同样的块间距；列表类内容（提交、文件）用细边框框住。
final class CleanupDetail: NSView {
    /// 显示的内容由它决定，变了才重拼；换了一项就从顶上看起。
    private struct Content: Equatable {
        var row: CleanupModel.Row
        var isLinked: Bool
        var size: Int64?
        var isMeasuring: Bool
    }

    /// 信息块的标签列宽。
    private static let labelWidth: CGFloat = 64
    private static let fileLimit = 20

    private var built: Content?
    private var observation: UDObservation?

    init(model: CleanupModel) {
        super.init(frame: .zero)
        showPlaceholder()
        observation = UDObservation { [weak self] in
            let content = model.focused.map { row in
                Content(row: row, isLinked: model.linkedWorktree(of: row) != nil, size: model.sizes[row.id], isMeasuring: model.measuring.contains(row.id))
            }
            self?.show(content)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func show(_ content: Content?) {
        guard content != built else { return }
        built = content
        subviews.forEach { $0.removeFromSuperview() }
        guard let content else { return showPlaceholder() }
        pin(ScrollPageView(Self.page(content), inset: UD.Space.xl))
    }

    private func showPlaceholder() {
        let label = UDLabel(String(localized: "选中左边一项，查看判定的依据"), style: .note, color: UDNSColor.text4)
        label.alignment = .center
        label.cell?.setAccessibilityIdentifier("cleanup-detail-placeholder")
        label.translatesAutoresizingMaskIntoConstraints = false
        addSubview(label)
        NSLayoutConstraint.activate([
            label.centerXAnchor.constraint(equalTo: centerXAnchor), label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: UD.Space.xl),
        ])
    }

    // MARK: - 各块

    private static func page(_ content: Content) -> NSView {
        let row = content.row, item = row.item
        var blocks = [header(content), block(String(localized: "依据"), UDDialogStack.group(item.reasons.map(reason), spacing: UD.Space.xs)),
                      block(String(localized: "信息"), UDDialogStack.group(facts(row, size: content.size, isMeasuring: content.isMeasuring).map(fact), spacing: UD.Space.xs))]
        if let commits = item.uniqueCommits, !commits.isEmpty {
            let count = item.uniqueCommitCount ?? commits.count
            var lines: [NSView] = commits.map { commit in
                let subject = UDLabel(commit.subject ?? "", style: .note, lines: 1, yieldsWidth: true)
                subject.setContentHuggingPriority(.init(1), for: .horizontal)
                subject.toolTip = commit.subject
                return UDDialogStack.row([UDLabel(String(commit.sha.prefix(7)), style: .metric, color: UDNSColor.text3, lines: 1), subject], spacing: UD.Space.sm)
            }
            if count > commits.count { lines.append(UDLabel(String(localized: "还有 \(count - commits.count) 个"), style: .label, color: UDNSColor.text3)) }
            blocks.append(block(String(localized: "不在主分支的提交（\(count)）"), BorderBoxView(UDDialogStack.group(lines, spacing: UD.Space.xxs))))
        }
        if let changes = item.changes {
            let lists = [
                files(String(localized: "未提交的改动"), changes.tracked, total: changes.trackedCount),
                files(String(localized: "未跟踪的文件"), changes.untracked, total: changes.untrackedCount),
                files(String(localized: "忽略的文件（不保留）"), changes.ignored, total: changes.ignoredCount),
            ].compactMap { $0 }
            if !lists.isEmpty { blocks.append(block(String(localized: "工作树里的文件"), UDDialogStack.group(lists, spacing: UD.Space.md))) }
        }
        return UDDialogStack.group(blocks, spacing: UD.Space.xxl)
    }

    private static func header(_ content: Content) -> NSView {
        let row = content.row
        let name = UDLabel(row.displayName, style: UDTextStyle(size: 14, line: 20, weight: .medium, isMonospaced: true), lines: 2, truncation: .byTruncatingMiddle)
        name.isSelectable = true
        name.toolTip = row.displayName
        name.markAsHeading()
        let tint: NSColor? = switch row.verdict {
        case .safe: UDNSColor.success
        case .review: UDNSColor.warning
        case .keep: nil
        }
        let chip = UDBadgeView(chip: CleanupPresentation.verdict(row.item.verdict), tint: tint)
        let title = UDDialogStack.row([name, chip, UDDialogStack.spacer()], spacing: UD.Space.sm)
        return UDDialogStack.group([title, UDLabel(summary(row, isLinked: content.isLinked), style: .note, color: UDNSColor.text2)], spacing: UD.Space.sm)
    }

    private static func reason(_ reason: String) -> NSView {
        let code = UDLabel(reason, style: .metric, color: UDNSColor.text4, lines: 1, yieldsWidth: true)
        code.isSelectable = true
        return UDDialogStack.row([UDSymbolView("circle.fill", size: 4, color: UDNSColor.text4), UDLabel(CleanupPresentation.reason(reason), style: .note), code, UDDialogStack.spacer()],
                                 spacing: UD.Space.sm)
    }

    private static func fact(_ fact: (String, String)) -> NSView {
        let label = UDLabel(fact.0, style: UDTextStyle(size: 11.5, line: 16), color: UDNSColor.text3, lines: 1)
        label.widthAnchor.constraint(equalToConstant: labelWidth).isActive = true
        let value = UDLabel(fact.1, style: UDTextStyle(size: 11.5, line: 16, isMonospaced: true), lines: 2, truncation: .byTruncatingMiddle)
        value.isSelectable = true
        value.toolTip = fact.1
        value.setContentHuggingPriority(.init(1), for: .horizontal)
        let row = UDDialogStack.row([label, value], spacing: UD.Space.md)
        row.alignment = .top
        return row
    }

    /// 一块：块标题（11 中粗、三级文字）+ 内容。
    private static func block(_ title: String, _ content: NSView) -> NSView {
        let heading = UDLabel(title, style: UDTextStyle(size: 11, line: 15, weight: .semibold), color: UDNSColor.text3, lines: 1)
        heading.markAsHeading()
        return UDDialogStack.group([heading, content], spacing: UD.Space.sm)
    }

    private static func files(_ title: String, _ paths: [String], total: Int) -> NSView? {
        guard total > 0 else { return nil }
        var lines: [NSView] = paths.prefix(fileLimit).map { path in
            let label = UDLabel(path, style: .metric, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
            label.toolTip = path
            return label
        }
        let rest = total - lines.count
        if rest > 0 { lines.append(UDLabel(String(localized: "…还有 \(rest) 个"), style: .label, color: UDNSColor.text3)) }
        return UDDialogStack.group([UDLabel("\(title)（\(total)）", style: UDTextStyle(size: 11.5, line: 16), color: UDNSColor.text2),
                                    BorderBoxView(UDDialogStack.group(lines, spacing: 2))], spacing: UD.Space.xs)
    }

    // MARK: - 文字

    /// 一句话：清理会做什么。
    private static func summary(_ row: CleanupModel.Row, isLinked: Bool) -> String {
        let item = row.item
        switch row.verdict {
        case .keep where item.kind == "directory":
            return String(localized: "保留：这是别的仓库，或者正在使用。")
        case .keep:
            return String(localized: "保留：不会被清理。")
        case .safe where item.kind == "directory":
            return String(localized: "可以清理：不属于任何工作树的空目录。移到废纸篓。")
        case .review where item.kind == "directory":
            return String(localized: "需要确认：不属于任何工作树，里面的东西 git 找不回。清理时整个移到废纸篓，可以从废纸篓放回。")
        case .safe where item.kind == "remote_branch":
            return String(localized: "可以清理：提交都已在主分支。从远端删除（会影响其他协作者），10 秒内可撤销。")
        case .review where item.kind == "remote_branch":
            return String(localized: "需要确认：远端分支只清理「可清理」项，这一项不会被删除。")
        case .safe where item.kind == "worktree":
            return String(localized: "可以清理：工作树里的内容都已在主分支，或可以重新生成。删除目录与 git 记录。")
        case .safe:
            return String(localized: "可以清理：提交都已在主分支。删除后 10 秒内可撤销，之后可从清理记录恢复。")
        case .review where item.kind == "worktree":
            return String(localized: "需要确认：工作树里有主分支没有的改动。清理前会把改动和未跟踪的文件归档。")
        case .review:
            if item.reasons.contains(GitCleanupReason.orphanHistory.rawValue) {
                return String(localized: "需要确认：和主分支没有共同历史。清理前会打包成 bundle 归档。")
            }
            if isLinked {
                return String(localized: "需要确认：跟着它检出所在的工作树走，工作树要一起清理。")
            }
            return String(localized: "需要确认：可能已经没用，但删除会丢失主分支里没有的提交。")
        }
    }

    private static func facts(_ row: CleanupModel.Row, size: Int64?, isMeasuring: Bool) -> [(String, String)] {
        let item = row.item
        var facts: [(String, String)] = [(String(localized: "仓库"), row.target.title)]
        if let path = item.path { facts.append((String(localized: "目录"), RepositoryListItem.abbreviatingHome(path))) }
        if let base = row.base { facts.append((String(localized: "基准"), base)) }
        if let sha = item.sha { facts.append((item.kind == "worktree" ? "HEAD" : String(localized: "提交"), String(sha.prefix(12)))) }
        if let branch = item.branch { facts.append((String(localized: "分支"), branch)) }
        if let worktree = item.worktree { facts.append((String(localized: "工作树"), RepositoryListItem.abbreviatingHome(worktree))) }
        if let count = item.entryCount { facts.append((String(localized: "内容"), String(localized: "\(count) 项"))) }
        if let size {
            facts.append((String(localized: "占用"), UFormat.bytes(size)))
        } else if isMeasuring {
            facts.append((String(localized: "占用"), String(localized: "正在计算…")))
        }
        if let upstream = item.upstream { facts.append((String(localized: "上游"), upstream)) }
        if let raw = item.lastCommitAt, let date = try? Date(raw, strategy: .iso8601) {
            facts.append((String(localized: "最后提交"), UFormat.relative(date)))
        }
        return facts
    }
}
