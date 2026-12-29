import AppKit
import GitKit
import HostingKit
import SwiftUI
import UDesignKit

/// 提交详情元信息的第一行：署名在左，CI 徽标在右；放不下时截署名，徽标保持完整。
final class CommitIdentityView: BlockView {
    private let authors: CommitAuthorsView
    private let badge: CommitChecksBadge

    init(repository: RepositoryModel, hosting: HostingServices?) {
        authors = CommitAuthorsView(repository: repository, hosting: hosting)
        badge = CommitChecksBadge(repository: repository, hosting: hosting)
        super.init(frame: .zero)
        let row = UDDialogStack.row([authors, badge], spacing: UD.Space.sm)
        row.distribution = .fill
        pin(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ commit: GitCommit) {
        authors.commit = commit
        badge.commit = commit
    }
}

/// 作者与共同作者（`Co-authored-by`）的头像叠放 + 「A 和 B」署名。
/// 悬停 / 无障碍列全每个人的名字与邮箱；提交者与作者不同时一并列出。
final class CommitAuthorsView: NSView {
    var commit: GitCommit? { didSet { if commit != oldValue { start() } } }

    private let repository: RepositoryModel
    private let hosting: HostingServices?
    private var identities: [AvatarIdentity] = []
    private var images: [NSImage?] = []
    private var observation: UDObservation?

    private static let maxStacked = 5
    private static let avatarSize: CGFloat = 20
    private static let overlap: CGFloat = 7
    private static let nameFont = DrawFont.system(12, .medium)
    private static let countFont = DrawFont.system(10, .medium)

    init(repository: RepositoryModel, hosting: HostingServices?) {
        self.repository = repository
        self.hosting = hosting
        super.init(frame: .zero)
        setContentHuggingPriority(.init(1), for: .horizontal)
        setContentCompressionResistancePriority(.init(1), for: .horizontal)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }
    override var intrinsicContentSize: NSSize { NSSize(width: NSView.noIntrinsicMetric, height: Self.avatarSize) }

    private func start() {
        guard let commit else { return }
        let text = Self.details(commit)
        toolTip = text
        setAccessibilityLabel(text)
        // 头像图片存在不参与观察的字典里，到达时只递增 version：读一下，图到了头像才会重画。
        observation = UDObservation(reading: { [hosting, repository] in
            let model = hosting?.model(for: repository)
            _ = hosting?.avatars.version
            return CommitAuthors.identities(for: commit, endpoint: CommitAuthors.endpoint(model))
        }, apply: { [weak self] in self?.show($0) })
    }

    private func show(_ identities: [AvatarIdentity]) {
        if identities != self.identities { hosting?.avatars.request(identities) }
        self.identities = identities
        images = identities.prefix(Self.maxStacked).map { hosting?.avatars.image(for: $0) }
        needsDisplay = true
    }

    /// 每人一行「名字 <邮箱>」，提交者不同时再加一行。
    private static func details(_ commit: GitCommit) -> String {
        var text = CommitAuthors.fullList(commit)
        let committer = commit.committer
        if committer.name != commit.author.name || committer.email != commit.author.email {
            text += "\n" + String(localized: "提交者：\(committer.name) <\(committer.email)>")
        }
        return text
    }

    override func setFrameSize(_ newSize: NSSize) {
        if newSize != frame.size { needsDisplay = true }
        super.setFrameSize(newSize)
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    /// 作者在最前，共同作者依次往右叠（每个被前一个压住一截，描一圈底色隔开）；最多画 5 个，多出的写 +N。
    override func draw(_ dirtyRect: NSRect) {
        guard let commit else { return }
        let size = Self.avatarSize, step = size - Self.overlap, count = images.count
        for index in images.indices.reversed() {
            let frame = NSRect(x: CGFloat(index) * step, y: bounds.midY - size / 2, width: size, height: size)
            NativeRowPainter.drawAvatar(images[index], fallback: identities[index].name.trimmingCharacters(in: .whitespaces).prefix(1).uppercased(), in: frame)
            if index > 0 {
                UDNSColor.card.setStroke()
                let ring = NSBezierPath(ovalIn: frame)
                ring.lineWidth = 1.5
                ring.stroke()
            }
        }
        var items: [NativeRow.Item] = [.gap(count == 0 ? 0 : CGFloat(count - 1) * step + size)]
        if identities.count > count { items.append(.text(.init(string: "+\(identities.count - count)", font: Self.countFont, color: NativeRowInk.text3, priority: 2))) }
        items.append(.text(.init(string: CommitAuthors.attribution(commit), font: Self.nameFont, color: NativeRowInk.text)))
        NativeRowPainter.draw(items, spacing: UD.Space.xs + 2, in: bounds)
    }
}

/// 提交的 CI 汇总徽标（点开是与列表悬停相同的明细浮层）。仓库没开 CI 状态、这个提交没有任何检查、
/// 结果还没回来时都不显示（「无 CI」不占位，也不先转圈再消失）；查询失败显示「CI 未知」，点开有原因。
/// 还没推送的提交（不在任何远端跟踪分支上）远端不可能有 CI：不查也不显示，推送 / fetch 之后再判断一次。
final class CommitChecksBadge: NSView {
    var commit: GitCommit? { didSet { if commit?.sha != oldValue?.sha { start() } } }

    private let repository: RepositoryModel
    private let hosting: HostingServices?
    private let label = UDLabel(style: .label, color: UDNSColor.text2, lines: 1)
    private let icon = NSStackView()
    private var observations: [UDObservation] = []
    /// 这个提交是否已推送（判断完之前为 nil，不显示）。
    private let published = DialogState<Bool?>(nil)
    private var check: Task<Void, Never>?
    private lazy var panel = UDDropdownPanel(width: CommitChecksPanel.width, alignment: .trailing, becomesKey: false) { [weak self] _ in self?.makePanel() ?? NSView() }

    init(repository: RepositoryModel, hosting: HostingServices?) {
        self.repository = repository
        self.hosting = hosting
        super.init(frame: .zero)
        isHidden = true
        // 徽标按内容定宽：旁边的署名再长也不把「通过」挤成省略号（让署名去截断）。
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        setContentHuggingPriority(.required, for: .horizontal)
        let chip = ChipView(UDDialogStack.row([icon, label], spacing: UD.Space.xxs), height: 20, padding: 7) { UDNSColor.uw05 }
        let button = PressableView(chip)
        button.setAccessibilityLabel(String(localized: "CI 状态"))
        button.toolTip = String(localized: "CI 状态")
        button.onPress = { [weak self] in
            guard let self else { return }
            panel.toggle(from: self)
        }
        pin(button)
        self.button = button
    }

    private weak var button: PressableView?

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    isolated deinit { check?.cancel() }

    private func start() {
        panel.close()
        published.value = nil
        isHidden = true
        guard let sha = commit?.sha else { return observations = [] }
        observations = [
            UDObservation(reading: { [hosting, repository] in (hosting?.model(for: repository), repository.remoteTipsSignature) }, apply: { [weak self] in self?.checkPublished(sha, $0.0) }),
            // CI 结果同样只递增 version，读一下才会随结果重画。
            UDObservation(reading: { [hosting, repository, published] () -> CommitStatusStore.Entry? in
                guard let statuses = hosting?.model(for: repository).statuses else { return nil }
                _ = statuses.version
                let entry = statuses.entry(for: sha)
                return statuses.isEnabled && Self.showsBadge(entry, published: published.value) ? entry : nil
            }, apply: { [weak self] in self?.show($0) }),
        ]
    }

    private func checkPublished(_ sha: String, _ model: RepositoryHostingModel?) {
        check?.cancel()
        guard let model else { return }
        check = Task { [weak self, repository] in
            let value = await repository.isPublished(sha)
            guard !Task.isCancelled, let self else { return }
            published.value = value
            if value { model.statuses.prioritize(sha) }
        }
    }

    /// 已推送，且有结论（通过 / 失败 / 进行中）或查询失败才显示。`published` 为 nil：还在判断，先不显示。
    static func showsBadge(_ entry: CommitStatusStore.Entry?, published: Bool?) -> Bool {
        guard published == true, let entry else { return false }
        return entry.failed || entry.summary != nil
    }

    private func show(_ entry: CommitStatusStore.Entry?) {
        isHidden = entry == nil
        guard let entry else { return panel.close() }
        icon.arrangedSubviews.forEach { $0.removeFromSuperview() }
        if let summary = entry.summary {
            icon.addArrangedSubview(CommitCheckStateIcon.view(summary.state, size: 11))
            label.text = summary.state.label
        } else {
            // 查询失败（提交没推送、没权限、网络）和「真的没有 CI」分开说，点开浮层有原因。
            icon.addArrangedSubview(UDSymbolView("exclamationmark.circle", size: 10, color: UDNSColor.text2))
            label.text = String(localized: "CI 未知")
        }
        button?.setAccessibilityValue(label.text)
    }

    private func makePanel() -> NSView {
        guard let sha = commit?.sha, let statuses = hosting?.model(for: repository).statuses else { return NSView() }
        let view = ObservedPanel(.floating, hasRefresh: true)
        view.onRefresh = { statuses.refresh(sha) }
        view.loadDetails = { statuses.loadDetails(sha) }
        view.onOpen = { [repository] in repository.openWebPage($0) }
        view.observe {
            _ = statuses.version
            return (statuses.summary(for: sha), statuses.entry(for: sha), statuses.isLoading(sha))
        }
        return view
    }
}

/// 开着的浮层跟着查询结果变。
private final class ObservedPanel: NSView {
    private let content: CommitChecksPanelView
    private var observation: UDObservation?

    var onRefresh: (() -> Void)? { get { content.onRefresh } set { content.onRefresh = newValue } }
    var loadDetails: (() -> Void)? { get { content.loadDetails } set { content.loadDetails = newValue } }
    var onOpen: (URL) -> Void { get { content.onOpen } set { content.onOpen = newValue } }

    init(_ presentation: CommitChecksPanelView.Presentation, hasRefresh: Bool) {
        content = CommitChecksPanelView(presentation, hasRefresh: hasRefresh)
        super.init(frame: .zero)
        pin(content)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func observe(_ state: @escaping @MainActor @Sendable () -> (CommitStatusSummary?, CommitStatusStore.Entry?, Bool)) {
        observation = UDObservation(reading: state, apply: { [weak content] in content?.show(summary: $0.0, entry: $0.1, isRefreshing: $0.2) })
    }
}
