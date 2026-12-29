import AppKit
import GitKit
import SwiftUI
import UDesignKit

/// 概览：标题行（最后一次提交的标题 + 分支 · SHA，右边是动作）| 三张状态卡（工作区 / 相对基准 / 上游）|
/// 未提交的改动、领先基准的提交各列前几条 | 页尾的路径。
///
/// 不为概览另跑 git：状态卡用状态汇总（`WorktreeSummaryStore`）；改动用「改动」标签那份（`WorktreeChangesModel`，
/// 总是读）；提交用「提交」标签那份（`WorktreeHistoryModel`，范围是「仅本分支」时概览也读它，见
/// `RepositoryModel.refreshWorktreeDetail`）。
///
/// 先把模型读成一份 `WorktreeOverviewContent`，和上次一样就不动，变了整页重拼。
final class WorktreeOverviewView: NSView {
    /// 改动、提交各列前几条。
    private static let previewLimit = 5
    /// 窄于它三张状态卡竖排。
    private static let cardsWidth: CGFloat = 474

    private let window_: WindowModel
    private let repository: RepositoryModel
    private let page: ScrollPageView
    private let column = NSView()
    private let target: DialogState<GitWorktree>
    private var built: (content: WorktreeOverviewContent, isNarrow: Bool)?
    private var observation: UDObservation?

    init(window: WindowModel, repository: RepositoryModel, worktree: GitWorktree) {
        window_ = window
        self.repository = repository
        target = DialogState(worktree)
        page = ScrollPageView(column, inset: UD.Space.xl)
        super.init(frame: .zero)
        pin(page)
        observation = UDObservation { [weak self] in self?.rebuildIfNeeded() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ worktree: GitWorktree) { if target.value != worktree { target.value = worktree } }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        if let built, built.isNarrow != isNarrow { rebuildIfNeeded() }
    }

    private var isNarrow: Bool { bounds.width > 0 && bounds.width - UD.Space.xl * 2 < Self.cardsWidth }

    private func rebuildIfNeeded() {
        let worktree = target.value
        let content = WorktreeOverviewContent(worktree, repository: repository, window: window_)
        if let built, built.content == content, built.isNarrow == isNarrow { return }
        built = (content, isNarrow)
        var sections = [header(worktree, content)]
        if let notices = notices(worktree) { sections.append(notices) }
        sections.append(cards(worktree, content))
        if !content.changes.isEmpty { sections.append(changesPreview(content.changes)) }
        if let base = content.base, let ahead = content.ahead { sections.append(commitsPreview(base: base, count: ahead, commits: content.commits)) }
        sections.append(pathFooter(worktree.path))
        column.subviews.forEach { $0.removeFromSuperview() }
        column.pin(UDDialogStack.group(sections, spacing: UD.Space.xxl))
    }

    // MARK: - 标题行

    /// 最后一次提交的标题（没有时是工作树名）+ 分支 · 短 SHA（点击复制完整 SHA）+ 状态标签，右边是动作。
    private func header(_ worktree: GitWorktree, _ content: WorktreeOverviewContent) -> NSView {
        let title = UDLabel(content.title, style: .section, lines: 1, yieldsWidth: true)
        title.toolTip = content.title
        title.markAsHeading()
        var identity: [NSView] = []
        if let branch = worktree.branchName {
            let name = UDLabel(branch, style: .metric, color: UDNSColor.text2, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
            name.toolTip = branch
            identity += [UDSymbolView("arrow.triangle.branch", size: 10.5, color: UDNSColor.text3), name]
        }
        if let head = worktree.head {
            let short = String(head.prefix(7))
            let sha = UDButtonView(short, style: .link, systemImage: "doc.on.doc") { [repository] in
                repository.copyToPasteboard(head, notice: String(localized: "已复制 \(short)"))
            }
            sha.toolTip = String(localized: "复制完整 SHA：\(head)")
            sha.setAccessibilityLabel(String(localized: "复制 SHA \(short)"))
            identity.append(sha)
        }
        identity += WorktreeBadge.badges(for: worktree, isCurrent: content.isCurrent).map(WorktreeBadge.view) + [UDDialogStack.spacer()]
        let texts = UDDialogStack.group([title, UDDialogStack.row(identity, spacing: UD.Space.xs)], spacing: 4)
        texts.setHuggingPriority(.init(1), for: .horizontal)
        return UDDialogStack.row([texts, actions(worktree, content)], spacing: UD.Space.lg)
    }

    /// 图标钮（Finder / 编辑器 / 终端 / uService）+「更多」下拉 + 唯一的主按钮「在本窗口打开」。
    /// 动作本身来自 `WorktreeActions`（列表行的右键菜单同一份）。
    private func actions(_ worktree: GitWorktree, _ content: WorktreeOverviewContent) -> NSView {
        let external = WorktreeActions.external(worktree, window: window_, repository: repository)
        var views: [NSView] = external.dropLast().map { action in
            let button = UDIconButtonView(systemImage: action.systemImage, side: 28, accessibilityName: action.title, onPress: action.run)
            button.toolTip = action.title
            button.isEnabled = action.enabled
            return button
        }
        let menu = UDDropdownMenu(width: 240, alignment: .trailing) { [window_, repository] in
            let more = WorktreeActions.external(worktree, window: window_, repository: repository).suffix(1)
                + WorktreeActions.manage(worktree, isCurrent: content.isCurrent, window: window_, repository: repository)
            return more.enumerated().flatMap { index, action in
                // 复制类与管理类之间一条分隔线。
                (index == 1 ? [UDMenuItem.divider()] : [])
                    + [UDMenuItem(label: action.title, systemImage: action.systemImage, danger: action.danger, action: action.enabled ? action.run : nil)]
            }
        }
        let more = UDIconButtonView(systemImage: "ellipsis", side: 28, accessibilityName: String(localized: "更多工作树操作"))
        more.toolTip = String(localized: "更多工作树操作")
        more.onPress = { [weak more] in more.map(menu.toggle(from:)) }
        let open = UDButtonView(content.isCurrent ? String(localized: "已在本窗口打开") : String(localized: "在本窗口打开"), systemImage: "arrow.up.forward.app", height: 28) { [window_] in
            openWorktree(worktree, window: window_)
        }
        open.isEnabled = !content.isCurrent && !worktree.isPrunable
        views += [more, open]
        let row = UDDialogStack.row(views, spacing: 2)
        row.setCustomSpacing(UD.Space.sm, after: more)
        for view in views { view.setContentCompressionResistancePriority(.init(493), for: .horizontal) }
        return row
    }

    // MARK: - 提示

    /// 已锁定（带原因）、目录已不存在（可清理）。
    private func notices(_ worktree: GitWorktree) -> NSView? {
        func notice(_ symbol: String, _ text: String) -> NSView {
            let label = UDLabel(text, style: .note, color: UDNSColor.text2)
            label.isSelectable = true
            label.setContentHuggingPriority(.init(1), for: .horizontal)
            let icon = UDSymbolView(symbol, size: 11, color: UDNSColor.caution)
            icon.heightAnchor.constraint(equalToConstant: 17).isActive = true
            let row = UDDialogStack.row([icon, label], spacing: UD.Space.xs)
            row.alignment = .top
            return row
        }
        var rows: [NSView] = []
        if let reason = worktree.lockReason {
            rows.append(notice("lock", reason.isEmpty ? String(localized: "已锁定（未填写原因）") : String(localized: "已锁定：\(reason)")))
        }
        if worktree.isPrunable {
            rows.append(notice("exclamationmark.triangle",
                               String(localized: "此工作树的目录已不存在。点击左上角的「清理」可删除它在 git 中的记录（git worktree prune），分支不受影响。")))
        }
        return rows.isEmpty ? nil : UDDialogStack.group(rows, spacing: UD.Space.xs)
    }

    // MARK: - 状态卡

    /// 三张卡横排等宽等高；放不下（窄栏）时竖排。
    private func cards(_ worktree: GitWorktree, _ content: WorktreeOverviewContent) -> NSView {
        let cards = [workspaceCard(worktree, content), baseCard(content), upstreamCard(worktree, content)]
        if isNarrow { return UDDialogStack.group(cards, spacing: UD.Space.sm) }
        let row = UDDialogStack.row(cards, spacing: UD.Space.md)
        row.distribution = .fillEqually
        row.alignment = .top
        for card in cards.dropFirst() { card.heightAnchor.constraint(equalTo: cards[0].heightAnchor).isActive = true }
        return row
    }

    private static func value(_ text: String, color: NSColor = UDNSColor.text) -> UDLabel {
        UDLabel(text, style: UDTextStyle(size: 13.5, line: 19, weight: .medium), color: color, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
    }

    private static func caption(_ text: String) -> UDLabel { UDLabel(text, style: .label, color: UDNSColor.text3) }
    private static var reading: UDLabel { value(String(localized: "读取中…"), color: UDNSColor.text3) }

    private static func link(_ title: String, toolTip: String? = nil, onPress: @escaping () -> Void) -> UDButtonView {
        let button = UDButtonView(title, style: .link, onPress: onPress)
        button.toolTip = toolTip
        return button
    }

    /// 「工作区」：未提交的文件数，有改动时给「查看改动」。
    private func workspaceCard(_ worktree: GitWorktree, _ content: WorktreeOverviewContent) -> NSView {
        let label = String(localized: "工作区")
        if worktree.isBare { return WorktreeStatusCard(label, value: Self.value(String(localized: "裸仓库没有工作区"), color: UDNSColor.text3)) }
        if !content.canRead { return WorktreeStatusCard(label, value: Self.value(String(localized: "目录已不存在"), color: UDNSColor.text3)) }
        guard let count = content.changeCount else { return WorktreeStatusCard(label, value: Self.reading) }
        guard count > 0 else { return WorktreeStatusCard(label, value: Self.value(String(localized: "没有未提交的改动"))) }
        return WorktreeStatusCard(label, value: Self.value(String(localized: "\(count) 个文件未提交"), color: UDNSColor.caution),
                                  footer: Self.link(String(localized: "查看改动")) { [repository] in repository.worktreesPage.detailTab = .changes })
    }

    /// 「相对基准」：领先 / 落后基准分支几个提交（点了去「提交」），或就在基准上、与基准相同。
    private func baseCard(_ content: WorktreeOverviewContent) -> NSView {
        guard let base = content.base else {
            return WorktreeStatusCard(String(localized: "基准分支"), value: Self.value(String(localized: "没有默认分支"), color: UDNSColor.text3),
                                      footer: Self.caption(String(localized: "可在右上角选一个基准分支")))
        }
        let label = String(localized: "相对 \(base)")
        if content.isOnBase { return WorktreeStatusCard(label, value: Self.value(String(localized: "就在 \(base) 上"))) }
        guard let counts = content.baseCounts else {
            return WorktreeStatusCard(label, value: content.isPending ? Self.reading : Self.value(String(localized: "读不到"), color: UDNSColor.text3))
        }
        guard counts.ahead > 0 || counts.behind > 0 else { return WorktreeStatusCard(label, value: Self.value(String(localized: "与 \(base) 相同"))) }
        let sentence = WorktreeBaseSentence.text(base: base, ahead: counts.ahead, behind: counts.behind)
        let numbers = PressableView(Self.value("↑\(counts.ahead)  ↓\(counts.behind)"), hoverOutset: 4)
        numbers.onPress = { [weak self] in self?.showCommits() }
        numbers.toolTip = String(localized: "在「提交」中查看")
        numbers.setAccessibilityLabel(sentence)
        return WorktreeStatusCard(label, value: UDDialogStack.row([numbers, UDDialogStack.spacer()], spacing: 0), footer: Self.caption(sentence))
    }

    /// 「上游」：上游分支名与同步状态；分支还没推送时，本窗口打开的那个给「发布分支」。
    private func upstreamCard(_ worktree: GitWorktree, _ content: WorktreeOverviewContent) -> NSView {
        let label = String(localized: "上游")
        if worktree.branchName == nil { return WorktreeStatusCard(label, value: Self.value(String(localized: "分离头指针，无上游"), color: UDNSColor.text3)) }
        if !content.canRead { return WorktreeStatusCard(label, value: Self.value(String(localized: "读不到"), color: UDNSColor.text3)) }
        guard let summary = content.summary else {
            return WorktreeStatusCard(label, value: content.isPending ? Self.reading : Self.value("—", color: UDNSColor.text3))
        }
        if let upstream = summary.upstream {
            let name = UDLabel(upstream, style: UDTextStyle(size: 12.5, line: 19, weight: .medium, isMonospaced: true), lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
            name.toolTip = upstream
            return WorktreeStatusCard(label, value: name, footer: Self.caption(Self.upstreamStatus(summary)))
        }
        let value = Self.value(String(localized: "未发布"))
        guard content.canPublish else { return WorktreeStatusCard(label, value: value, footer: Self.caption(String(localized: "分支还没有推送到远端"))) }
        let publish = Self.link(String(localized: "发布分支"), toolTip: String(localized: "推送到远端并设为上游")) { [repository] in repository.push(force: false) }
        publish.isEnabled = !content.isBusy
        return WorktreeStatusCard(label, value: value, footer: publish)
    }

    private static func upstreamStatus(_ summary: WorktreeSummary) -> String {
        if summary.upstreamGone { return String(localized: "上游已删除") }
        guard let counts = summary.upstreamAheadBehind else { return "" }
        switch (counts.ahead, counts.behind) {
        case (0, 0): return String(localized: "已同步")
        case (let ahead, 0): return String(localized: "领先 \(ahead) 个提交，还没推送")
        case (0, let behind): return String(localized: "落后 \(behind) 个提交")
        case (let ahead, let behind): return String(localized: "领先 \(ahead) 个、落后 \(behind) 个提交")
        }
    }

    // MARK: - 改动 / 提交的前几条

    private func section(_ title: String, rows: [NSView], more: UDButtonView?) -> NSView {
        let heading = UDLabel(title, style: UDTextStyle(size: 12, line: 17, weight: .semibold), color: UDNSColor.text2, lines: 1)
        heading.markAsHeading()
        let group = UDDialogStack.group([heading] + rows + (more.map { [UDDialogStack.row([$0, UDDialogStack.spacer()], spacing: 0)] } ?? []), spacing: 2)
        group.setCustomSpacing(6, after: heading)
        return group
    }

    /// 可点的一行（点了去对应标签）：悬停铺浅底。
    private static func row(_ views: [NSView], label: String, onPress: @escaping () -> Void) -> NSView {
        let content = UDDialogStack.row(views, spacing: UD.Space.sm)
        content.heightAnchor.constraint(equalToConstant: 26).isActive = true
        let press = PressableView(content, hoverOutset: 6)
        press.onPress = onPress
        press.toolTip = label
        press.setAccessibilityLabel(label)
        return press
    }

    /// 前几个文件（状态徽标 + 文件名 + 目录），点一个去「改动」并选中它。
    private func changesPreview(_ items: [ChangeItem]) -> NSView {
        let page = repository.worktreesPage
        let rows = items.prefix(Self.previewLimit).map { item in
            let badge = FileStatusBadgeView()
            badge.code = item.code
            let name = UDLabel((item.path as NSString).lastPathComponent, style: UDTextStyle(size: 11.5, line: 16, isMonospaced: true), lines: 1, yieldsWidth: true)
            name.setContentCompressionResistancePriority(.init(488), for: .horizontal)
            let directory = UDLabel((item.path as NSString).deletingLastPathComponent, style: .metric, color: UDNSColor.text4, lines: 1, truncation: .byTruncatingHead, yieldsWidth: true)
            // 不拉伸目录：从头截断的单行文字拉宽后会靠右。
            return Self.row([badge, name, directory, UDDialogStack.spacer()], label: item.path) {
                page.changes.select(item)
                page.detailTab = .changes
            }
        }
        let rest = items.count - Self.previewLimit
        return section(String(localized: "未提交的改动 · \(items.count)"), rows: rows,
                       more: rest > 0 ? Self.link(String(localized: "另外 \(rest) 个文件")) { page.detailTab = .changes } : nil)
    }

    /// 领先的总数，加上已读到的前几条（点一条去「提交」并选中它）；「提交」标签还没读时只给「在「提交」中查看」。
    private func commitsPreview(base: String, count: Int, commits: [GitCommit]) -> NSView {
        let shown = commits.prefix(Self.previewLimit)
        let rows = shown.map { commit in
            let subject = UDLabel(commit.subject, style: .note, lines: 1, yieldsWidth: true)
            subject.setContentHuggingPriority(.init(1), for: .horizontal)
            return Self.row([UDLabel(commit.shortSHA, style: .metric, color: UDNSColor.text3, lines: 1), subject,
                             UDLabel(UFormat.relative(commit.committer.date), style: .label, color: UDNSColor.text3, lines: 1)], label: commit.subject) { [weak self] in
                self?.showCommits(select: commit.sha)
            }
        }
        let rest = count - shown.count
        let title = shown.isEmpty ? String(localized: "在「提交」中查看") : String(localized: "另外 \(rest) 个提交")
        return section(String(localized: "领先 \(base) 的提交 · \(count)"), rows: Array(rows), more: rest > 0 ? Self.link(title) { [weak self] in self?.showCommits() } : nil)
    }

    /// 去「提交」标签（仅本分支），可顺带选中一个提交（同一请求重读会保留选中）。
    private func showCommits(select sha: String? = nil) {
        let page = repository.worktreesPage
        page.commitScope = .unique
        if let sha { page.history.select(sha: sha) }
        page.detailTab = .commits
    }

    // MARK: - 页尾

    /// 工作树目录（可选中）+ 复制按钮。
    private func pathFooter(_ path: String) -> NSView {
        let label = UDLabel(RepositoryListItem.abbreviatingHome(path), style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        label.isSelectable = true
        label.toolTip = path
        let copy = UDIconButtonView(systemImage: "doc.on.doc", side: 20, accessibilityName: String(localized: "复制路径")) { [repository] in
            repository.copyToPasteboard(path, notice: String(localized: "已复制路径"))
        }
        copy.toolTip = String(localized: "复制路径")
        return UDDialogStack.row([UDSymbolView("folder", size: 10.5, color: UDNSColor.text4), label, copy, UDDialogStack.spacer()], spacing: UD.Space.xs)
    }
}

/// 概览要显示的全部内容（从几个模型里读出来的值）。
struct WorktreeOverviewContent: Equatable {
    var worktree: GitWorktree
    var isCurrent: Bool
    var title: String
    /// 工作树目录还在、读得到。
    var canRead: Bool
    /// 未提交的文件数；还没读到为 `nil`。
    var changeCount: Int?
    /// 基准分支名；仓库没有默认分支、也没选基准时为 `nil`。
    var base: String?
    var isOnBase: Bool
    /// 按当前 HEAD、当前基准读到的领先落后。
    var baseCounts: GitBranchStatus.AheadBehind?
    /// 状态汇总（上游名、领先落后）；还没读到为 `nil`。
    var summary: WorktreeSummary?
    var isPending: Bool
    /// 本窗口打开的就是它、在分支上、有远端：可以就地发布（与标题栏「推送」同一个操作：没有上游时 `push -u`）。
    var canPublish: Bool
    var isBusy: Bool
    /// 「改动」那份读到了这个工作树时的文件（同一路径既有已暂存又有未暂存时只算一次）。
    var changes: [ChangeItem]
    /// 领先基准的提交数，与已读到的那几条（「提交」标签那份，请求对得上时）。
    var ahead: Int?
    var commits: [GitCommit]
    /// 根目录里的 uService 配置：读到了多出动作钮。
    private var serviceConfigs: [URL]

    @MainActor
    init(_ worktree: GitWorktree, repository: RepositoryModel, window: WindowModel) {
        let page = repository.worktreesPage
        self.worktree = worktree
        isCurrent = WorktreesModel.isSame(worktree, as: repository.root)
        summary = page.summaries.summary(for: worktree.path)
        // 提交标题、领先落后只认按当前 HEAD 读的汇总；刚提交、列表先变了时旧的不算。
        let fresh = summary?.head == worktree.head ? summary : nil
        let subject = fresh?.lastCommitSubject?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        title = subject.isEmpty ? worktree.displayName : subject
        canRead = WorktreeChangesModel.canRead(worktree)
        isPending = page.summaries.pending.contains(worktree.path)
        base = repository.worktreeBaseName
        isOnBase = repository.worktreeIsOnBase(worktree)
        baseCounts = fresh?.base == repository.worktreeBaseRef ? fresh?.baseAheadBehind : nil
        canPublish = isCurrent && worktree.branchName != nil && repository.currentBranchName == worktree.branchName && repository.defaultRemote != nil
        isBusy = repository.isBusy
        serviceConfigs = page.serviceConfigs[worktree.path] ?? []

        var items: [ChangeItem]?
        if page.changes.worktreePath == worktree.path, page.changes.phase == .loaded {
            var seen = Set<String>()
            items = page.changes.sections.flatMap(\.items).filter { seen.insert($0.path).inserted }
        }
        changes = items ?? []
        // 「改动」那份读到了就用它（最新），否则用状态汇总。
        changeCount = items?.count ?? repository.worktreeChangeCount(worktree)

        commits = []
        if repository.worktreeBaseRef != nil, !isOnBase {
            let history = page.history, request = repository.worktreeOverviewHistoryRequest(for: worktree)
            let loaded = request != nil && history.request == request && history.hasLoaded ? history.list.commits : nil
            let count = baseCounts?.ahead ?? (history.reachedEnd ? loaded?.count : nil)
            if let count, count > 0 {
                ahead = count
                commits = loaded ?? []
            }
        }
    }
}

/// 概览的状态卡：一圈细边、不铺底；小号灰色标签在上、状态在中、动作 / 说明在下。
private final class WorktreeStatusCard: NSView {
    init(_ label: String, value: NSView, footer: NSView? = nil) {
        super.init(frame: .zero)
        let title = UDLabel(label, style: .label, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        let top = UDDialogStack.group([title, value], spacing: 6)
        let bottom = UDDialogStack.row((footer.map { [$0] } ?? []) + (footer is UDLabel ? [] : [UDDialogStack.spacer()]), spacing: 0)
        for view in [top, bottom] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
            NSLayoutConstraint.activate([
                view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.lg), view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.lg),
            ])
        }
        // 卡片贴着内容高；同一排里别的卡更高时跟着拉高，说明仍在底部。
        let hug = heightAnchor.constraint(equalToConstant: 88)
        hug.priority = .init(200)
        NSLayoutConstraint.activate([
            top.topAnchor.constraint(equalTo: topAnchor, constant: UD.Space.lg), bottom.bottomAnchor.constraint(equalTo: bottomAnchor, constant: -UD.Space.lg),
            bottom.topAnchor.constraint(greaterThanOrEqualTo: top.bottomAnchor, constant: 6), heightAnchor.constraint(greaterThanOrEqualToConstant: 88), hug,
        ])
        setAccessibilityElement(true)
        setAccessibilityRole(.group)
        setAccessibilityLabel(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UD.Radius.md, yRadius: UD.Radius.md).stroke()
    }
}
