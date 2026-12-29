import AppKit
import GitKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 提交详情的头部（历史页、图谱页、分支页共用）：标题 + 说明 + 元信息，高度有上限，下面的文件列表独立滚动、永不重叠。
///
/// 照 Desktop 的 `commit-summary`：
/// - 标题最多 3 行、说明最多 4 行，超出时给「展开」；展开后标题与说明在 `expandedMaxHeight` 内滚动，不无限撑高；
///   只有标题、没有说明时不留空白。
/// - 元信息两行：作者与共同作者头像叠放 + 署名、CI 徽标；短 sha（点按复制完整 sha）、父提交、时间、+增 −删。
struct CommitSummaryHeader: View {
    let repository: RepositoryModel
    let commit: GitCommit
    /// 增删行数（还在读或读不到时为 nil）。
    var stats: GitDiffStat?
    /// 展开后标题 + 说明区的最大高度。
    var expandedMaxHeight: CGFloat = 260

    @Environment(HostingServices.self) private var hosting: HostingServices?

    var body: some View {
        VStack(alignment: .leading, spacing: UD.Space.sm + 2) {
            AppKitBlock(make: { CommitMessageView(expandedMaxHeight: expandedMaxHeight) }, update: { $0.show(commit) })
            VStack(alignment: .leading, spacing: UD.Space.xs + 2) {
                AppKitBlock(make: { CommitIdentityView(repository: repository, hosting: hosting) }, update: { $0.show(commit) })
                AppKitBlock(make: { CommitMetaView(repository: repository) }, update: { $0.show(commit, stats: stats) })
            }
        }
        .padding(.horizontal, UD.Space.lg)
        .padding(.vertical, UD.Space.md)
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// 标题 + 说明，可展开。
final class CommitMessageView: BlockView {
    private static let titleStyle = UDTextStyle(size: 13.5, line: 19, weight: .semibold)
    private static let bodyStyle = UDTextStyle(size: 11.5, line: 17, isMonospaced: true)
    private static let titleLineLimit = 3
    private static let bodyLineLimit = 4
    private static let previewCharacterLimit = 4_000

    private let maxHeight: CGFloat
    private let title = UDLabel(style: titleStyle, lines: titleLineLimit)
    private let body = UDLabel(style: bodyStyle, color: UDNSColor.text2, lines: bodyLineLimit)
    private let full = ReadOnlyTextScrollView()
    private let toggle = UDButtonView("", style: .link)
    private let toggleRow: NSView
    private lazy var fullHeight = full.heightAnchor.constraint(equalToConstant: 0)
    private var commit: GitCommit?
    private var isExpanded = false

    init(expandedMaxHeight: CGFloat) {
        maxHeight = expandedMaxHeight - 20
        toggleRow = UDDialogStack.row([UDDialogStack.spacer(), toggle], spacing: 0)
        super.init(frame: .zero)
        title.isSelectable = true
        body.isSelectable = true
        full.textView.setAccessibilityLabel(String(localized: "提交说明"))
        full.isHidden = true
        fullHeight.isActive = true
        toggle.onPress = { [weak self] in self?.setExpanded(self?.isExpanded == false) }
        let stack = UDDialogStack.group([title, body, full, toggleRow], spacing: UD.Space.sm)
        stack.setCustomSpacing(0, after: body)
        stack.setCustomSpacing(0, after: full)
        pin(stack)
        setExpanded(false)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ commit: GitCommit) {
        guard commit != self.commit else { return }
        let isAnother = commit.sha != self.commit?.sha
        self.commit = commit
        title.text = commit.subject
        body.text = Self.preview(commit.body)
        full.textView.textStorage?.setAttributedString(NSAttributedString())
        if isAnother || isExpanded { setExpanded(isExpanded && !isAnother) }
        heightChanged()
    }

    private func setExpanded(_ expanded: Bool) {
        isExpanded = expanded
        title.isHidden = expanded
        body.isHidden = expanded || commit?.body.isEmpty != false
        full.isHidden = !expanded
        if expanded, let commit { full.textView.textStorage?.setAttributedString(Self.expandedText(commit)) }
        toggle.title = expanded ? String(localized: "收起") : String(localized: "展开")
        toggle.systemImage = expanded ? "chevron.up" : "chevron.down"
        toggle.toolTip = expanded ? String(localized: "收起提交说明") : String(localized: "展开完整的提交说明")
        heightChanged()
        needsLayout = true
    }

    override func adapt(to width: CGFloat) {
        guard let commit else { return }
        if isExpanded {
            toggleRow.isHidden = false
            let height = full.textView.textStorage.map { min(ReadOnlyTextView.height(of: $0, width: width, cap: maxHeight) + 6, maxHeight) } ?? 0
            if fullHeight.constant != height { fullHeight.constant = height }
            return
        }
        func overflows(_ text: String, _ style: UDTextStyle, _ limit: Int) -> Bool {
            let height = NSAttributedString(string: text, attributes: style.attributes(color: UDNSColor.text))
                .boundingRect(with: NSSize(width: width - 4, height: .greatestFiniteMagnitude), options: .usesLineFragmentOrigin).height
            return height > CGFloat(limit) * style.line + 1
        }
        let isTruncated = overflows(commit.subject, Self.titleStyle, Self.titleLineLimit) || overflows(body.text, Self.bodyStyle, Self.bodyLineLimit)
        if toggleRow.isHidden == isTruncated { toggleRow.isHidden = !isTruncated }
        title.toolTip = isTruncated ? commit.subject : nil
    }

    /// 展开后的全文（标题 + 说明连成一篇，能一起选中）。
    private static func expandedText(_ commit: GitCommit) -> NSAttributedString {
        let title = NSMutableParagraphStyle()
        title.paragraphSpacing = commit.body.isEmpty ? 0 : UD.Space.sm
        let body = NSMutableParagraphStyle()
        body.lineSpacing = 2
        let text = NSMutableAttributedString(string: commit.subject, attributes: [
            .font: DrawFont.system(13.5, .semibold), .foregroundColor: NSColor(UD.text), .paragraphStyle: title,
        ])
        if !commit.body.isEmpty {
            text.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: title]))
            text.append(NSAttributedString(string: commit.body, attributes: [
                .font: DrawFont.mono(11.5), .foregroundColor: NSColor(UD.text2), .paragraphStyle: body,
            ]))
        }
        return text
    }

    /// 收起时用的说明：只取比上限多一行的开头。够判断「有没有被截断」，几千行的说明也不用全文排版。
    private static func preview(_ body: String) -> String {
        var end = body.startIndex
        for _ in 0...bodyLineLimit {
            guard let newline = body[end...].firstIndex(of: "\n") else { return String(body.prefix(previewCharacterLimit)) }
            end = body.index(after: newline)
        }
        return String(body[..<end].prefix(previewCharacterLimit))
    }
}

/// 短 sha（点按复制完整 sha）、父提交、时间、+增 −删。窄了先截父提交。
final class CommitMetaView: BlockView {
    private let repository: RepositoryModel
    private let sha = UDButtonView("", style: .link, systemImage: "doc.on.doc")
    private let parentsTitle = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private let parents = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1, yieldsWidth: true)
    private let date = UDLabel(style: .label, color: UDNSColor.text3, lines: 1)
    private let stats = DiffStatView()
    private var hasParents = false

    init(repository: RepositoryModel) {
        self.repository = repository
        super.init(frame: .zero)
        parents.isSelectable = true
        parents.setContentHuggingPriority(.defaultHigh, for: .horizontal)
        for label in [parentsTitle, date] { label.setContentCompressionResistancePriority(.init(489), for: .horizontal) }
        let row = UDDialogStack.row([sha, parentsTitle, parents, date, UDDialogStack.spacer(), stats], spacing: UD.Space.md)
        row.setCustomSpacing(UD.Space.xs, after: parentsTitle)
        pin(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 很窄时整个收起父提交，不留半个字符。
    override func adapt(to width: CGFloat) {
        let isHidden = !hasParents || width < 280
        for label in [parentsTitle, parents] where label.isHidden != isHidden { label.isHidden = isHidden }
    }

    func show(_ commit: GitCommit, stats: GitDiffStat?) {
        sha.title = commit.shortSHA
        sha.toolTip = String(localized: "复制完整 SHA：\(commit.sha)")
        sha.setAccessibilityLabel(String(localized: "复制 SHA \(commit.shortSHA)"))
        sha.onPress = { [repository] in repository.copyToPasteboard(commit.sha, notice: String(localized: "已复制 \(commit.shortSHA)")) }
        parentsTitle.text = commit.isMerge ? String(localized: "父提交（合并）") : String(localized: "父提交")
        parents.text = commit.parents.map { String($0.prefix(7)) }.joined(separator: " ")
        hasParents = !commit.parents.isEmpty
        parentsTitle.isHidden = !hasParents
        parents.isHidden = !hasParents
        date.text = UFormat.relative(commit.author.date)
        var details = String(localized: "作者时间：\(UFormat.dateTime(commit.author.date))")
        if commit.committer.date != commit.author.date { details += "\n" + String(localized: "提交时间：\(UFormat.dateTime(commit.committer.date))") }
        date.toolTip = details
        self.stats.isHidden = stats == nil
        if let stats { self.stats.show(added: stats.added, removed: stats.removed) }
    }
}
