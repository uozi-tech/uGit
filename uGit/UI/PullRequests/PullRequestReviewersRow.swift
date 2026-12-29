import AppKit
import HostingKit
import UDesignKit

/// PR 头部下面的「评审人」一行：每人一个头像 + 名字 + 结论图标（等待审查 / 批准 / 要求修改 / 评论过 / 已撤销；
/// 审查记录还没读到时先不给图标）；
/// 能改 PR 的人在 open 状态下点右边的按钮弹出选择面板，勾选即请求审查、取消即撤回请求。
/// 改不成（平台拒绝、没权限）时下面一行写原因。
final class PullRequestReviewersRow: NSView {
    private let row: HostingMetaRowView

    init(pullRequest: DialogState<HostingPullRequest>, detail: PullRequestDetailModel) {
        row = HostingMetaRowView(title: String(localized: "评审人"), editSymbol: "person.badge.plus", editHelp: String(localized: "请求审查"),
                                 identifier: "pull-request-reviewers", picker: { ReviewerPicker.picker(pullRequest, detail: detail) },
                                 onOpen: { detail.loadReviewerCandidates() }, onDismissError: { detail.dismissReviewerError() })
        super.init(frame: .zero)
        pin(row)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 在外面那块的观察里调。
    func refresh(_ pullRequest: HostingPullRequest, detail: PullRequestDetailModel) {
        let canEdit = pullRequest.state == .open && detail.thread.canEdit(pullRequest)
        let reviewers = detail.reviewers(for: pullRequest)
        row.show("\(canEdit)\(reviewers)", values: {
            reviewers.isEmpty ? [HostingMetaRowView.placeholder(canEdit ? String(localized: "还没有请人审查") : String(localized: "无"))] : reviewers.map(Self.chip)
        }, canEdit: canEdit, isBusy: detail.isSavingReviewers, error: detail.reviewerError.map { String(localized: "评审人没有改成：\($0)") })
    }

    /// 一位评审人：头像、login、结论图标。悬停说明结论。
    private static func chip(_ reviewer: PullRequestReviewer) -> NSView {
        let style = style(reviewer.status)
        let chip = DetailCell.user(reviewer.user, height: 22, trailing: style.map { [UDSymbolView($0.symbol, size: 10.5, weight: .semibold, color: $0.tint)] } ?? [])
        chip.toolTip = style?.title
        chip.setAccessibilityElement(true)
        chip.setAccessibilityRole(.staticText)
        chip.setAccessibilityChildren([])
        chip.setAccessibilityLabel(style.map { "\(reviewer.user.login)，\($0.title)" } ?? reviewer.user.login)
        return chip
    }

    private static func style(_ status: PullRequestReviewer.Status) -> (symbol: String, title: String, tint: NSColor)? {
        switch status {
        case .requested: ("circle.dotted", String(localized: "等待审查"), UDNSColor.warning)
        case .approved: ("checkmark.circle.fill", String(localized: "批准了改动"), UDNSColor.success)
        case .changesRequested: ("exclamationmark.circle.fill", String(localized: "要求修改"), UDNSColor.danger)
        case .commented: ("text.bubble", String(localized: "评论过"), UDNSColor.text3)
        case .dismissed: ("minus.circle", String(localized: "审查已撤销"), UDNSColor.text3)
        case .unknown: nil
        }
    }
}

/// 选择评审人的浮层：候选人列表（排除 PR 作者）；已请求的打勾。点一行就请求 / 撤回，面板不关，
/// 一次可以连着改几个人。审查过但没被重新请求的人点一下就是「重新请求审查」。
enum ReviewerPicker {
    static func picker(_ pullRequest: DialogState<HostingPullRequest>, detail: PullRequestDetailModel) -> HostingPicker {
        HostingPicker(
            searchPlaceholder: String(localized: "搜索用户"),
            options: {
                let current = pullRequest.value
                return rows(candidates: detail.reviewerCandidates, reviewers: detail.reviewers(for: current), author: current.author?.login, query: "").map { row in
                    .init(id: row.user.login, isSelected: row.isRequested, spoken: row.user.login, matches: { HostingPickerLabel.matches(row.user, $0) },
                          label: HostingPickerLabel.user(row.user)) {
                        Task { await detail.setReviewer(row.user.login, requested: !row.isRequested, on: current) }
                    }
                }
            },
            load: { detail.reviewerCandidatesLoad },
            loadingText: String(localized: "正在读取候选评审人…"),
            emptyText: String(localized: "没有可以请求审查的人"),
            failedText: { String(localized: "读取候选评审人失败：\($0)") },
            isBusy: { detail.isSavingReviewers },
            onRetry: { detail.loadReviewerCandidates(force: true) }
        )
    }

    /// 候选人 ∪ 已在一览里的人（审查过、被请求的人不一定在候选人接口里），去掉作者，按搜索过滤；
    /// 已请求的排前面，其余按 login。
    static func rows(candidates: [HostingUser], reviewers: [PullRequestReviewer], author: String?, query: String)
        -> [(user: HostingUser, isRequested: Bool)] {
        let requested = Set(reviewers.filter(\.isRequested).map(\.id))
        var seen = Set<String>()
        var users: [HostingUser] = []
        for user in reviewers.map(\.user) + candidates {
            let key = user.login.lowercased()
            guard !key.isEmpty, key != author?.lowercased(), seen.insert(key).inserted else { continue }
            users.append(user)
        }
        let needle = query.trimmingCharacters(in: .whitespaces).lowercased()
        return users
            .filter { needle.isEmpty || $0.login.localizedStandardContains(needle) || ($0.name?.localizedStandardContains(needle) ?? false) }
            .map { (user: $0, isRequested: requested.contains($0.login.lowercased())) }
            .sorted { left, right in
                left.isRequested != right.isRequested
                    ? left.isRequested
                    : left.user.login.localizedCaseInsensitiveCompare(right.user.login) == .orderedAscending
            }
    }
}

