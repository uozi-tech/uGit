import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// Issue 页右栏：标题与状态、作者与时间、标签 / 负责人 / 里程碑、操作（浏览器打开 / 编辑 / 关闭 / 重新打开）、正文、
/// 讨论与回复。
/// 骨架、正文、讨论、回复框与 PR 详情共用（`UI/Hosting/HostingThreadViews.swift`）。
struct IssueDetailColumn: View {
    let repository: RepositoryModel
    let issues: IssuesModel

    var body: some View {
        if let issue = issues.selectedIssue {
            let detail = issues.detail
            HostingDetailScroll {
                AppKitBlock(make: { IssueHeadView(repository: repository, issues: issues, issue: issue) }, update: { $0.show(issue) })
                    .id(ObjectIdentifier(issues))
                HostingBodySection(subject: issue, thread: detail.thread, onOpenLink: { repository.openWebPage($0) })
                // 评论一条一个子项平铺进 LazyVStack；段落间距在 `HostingConversation` 里面给。
                HostingConversation(thread: detail.thread, onRefresh: { detail.thread.reloadComments() },
                                    onOpenLink: { repository.openWebPage($0) })
            }
        } else {
            HostingDetailPlaceholder(symbol: HostingIssue.State.open.symbol, text: String(localized: "选择左侧的 Issue 查看详情"))
        }
    }
}

/// 详情栏顶上一块：标题与状态、标签 / 负责人 / 里程碑、操作行（浏览器打开、编辑、关闭 / 重新打开），失败原因在下面一行。
/// GitHub 关闭时可选原因（「已完成」/「不计划」），Gitea 没有原因，就是一个按钮。
final class IssueHeadView: BlockView {
    private let issue: DialogState<HostingIssue>
    private var observation: UDObservation?

    init(repository: RepositoryModel, issues: IssuesModel, issue initial: HostingIssue) {
        let issue = DialogState(initial), detail = issues.detail
        self.issue = issue
        let title = HostingTitleView()
        let metadata = IssueMetadataView(issues: issues, source: .init(
            labels: { issue.value.labels }, assignees: { issue.value.assignees }, milestone: { issue.value.milestone },
            toggleLabel: { label in Task { await detail.toggleLabel(label, on: issue.value) } },
            toggleAssignee: { user in Task { await detail.toggleAssignee(user, on: issue.value) } },
            setMilestone: { milestone in Task { await detail.setMilestone(milestone, on: issue.value) } },
            canEdit: { issues.canTriage }, saving: { detail.savingMetadata }, error: { detail.metadataError(for: $0) },
            dismissError: { detail.dismissMetadataError() }, identifier: "issue"))

        func close(_ reason: HostingIssue.CloseReason?) { Task { await detail.setOpen(issue.value, isOpen: false, reason: reason) } }
        let browse = UDButtonView(String(localized: "在浏览器中打开"), style: .secondary, systemImage: "safari", height: 28) {
            if let url = issue.value.htmlURL { repository.openWebPage(url) }
        }
        let edit = UDButtonView(String(localized: "编辑"), style: .secondary, systemImage: "pencil", height: 28) { detail.thread.beginEdit(issue.value) }
        edit.toolTip = String(localized: "编辑标题和描述")
        func offersReasons() -> Bool { issues.host?.context.map { $0.platform != .gitea } ?? false }
        let closeButton = UDButtonView(String(localized: "关闭 Issue"), style: .ghost, systemImage: HostingIssue.State.closed.symbol, height: 28) {
            close(offersReasons() ? .completed : nil)
        }
        // 「关闭 Issue」右边的小箭头：按原因关闭。
        let menu = UDDropdownMenu(width: 220, head: String(localized: "关闭原因"), alignment: .trailing) {
            [UDMenuItem(label: String(localized: "已完成"), systemImage: HostingIssue.State.closed.symbol) { close(.completed) },
             UDMenuItem(label: String(localized: "不计划处理"), systemImage: "slash.circle") { close(.notPlanned) }]
        }
        let reasons = UDIconButtonView(systemImage: "chevron.down", accessibilityName: String(localized: "按原因关闭"))
        reasons.toolTip = String(localized: "按原因关闭")
        reasons.setAccessibilityIdentifier("issue-close-reason")
        reasons.onPress = { [weak reasons] in reasons.map(menu.toggle(from:)) }
        let reopen = UDButtonView(String(localized: "重新打开"), style: .secondary, systemImage: "arrow.uturn.backward", height: 28) {
            Task { await detail.setOpen(issue.value, isOpen: true) }
        }
        let error = ErrorLineView { detail.dismissActionError() }
        super.init(frame: .zero)

        let actions = UDDialogStack.row([browse, edit, UDDialogStack.spacer(), closeButton, reasons, reopen], spacing: UD.Space.sm)
        actions.setCustomSpacing(UD.Space.xxs, after: closeButton)
        pin(UDDialogStack.group([title, metadata, actions, error], spacing: UD.Space.lg))
        metadata.onChange = { [weak self] in self?.heightChanged() }
        var shown: HostingIssue?
        observation = UDObservation { [weak self] in
            let current = issue.value, action = detail.action
            if current != shown {
                shown = current
                title.show(title: current.title, number: current.number, meta: Self.meta(current))
            }
            browse.isHidden = current.htmlURL == nil
            let canEdit = detail.thread.canEdit(current)
            edit.isHidden = !canEdit
            closeButton.isHidden = !canEdit || current.state != .open
            closeButton.title = action == .closing ? String(localized: "正在关闭…") : String(localized: "关闭 Issue")
            closeButton.isLoading = action == .closing
            reasons.isHidden = closeButton.isHidden || !offersReasons()
            reopen.isHidden = !canEdit || current.state == .open
            reopen.title = action == .reopening ? String(localized: "正在重新打开…") : String(localized: "重新打开")
            reopen.isLoading = action == .reopening
            for button in [closeButton, reasons, reopen] as [NSButton] { button.isEnabled = action == nil }
            error.text = detail.actionError
            self?.heightChanged()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ issue: HostingIssue) { if self.issue.value != issue { self.issue.value = issue } }

    /// 「状态 谁 · 打开于 · 关闭于 / 更新于」。
    private static func meta(_ issue: HostingIssue) -> [NSView] {
        var views = [DetailCell.row([ChipView.state(symbol: issue.stateSymbol, title: issue.stateTitle, tint: NSColor(issue.stateTint))]), DetailCell.user(issue.author)]
        if let created = issue.createdAt { views.append(DetailCell.text(String(localized: "· 打开于 \(UFormat.relative(created))"))) }
        if issue.state == .closed, let closed = issue.closedAt {
            views.append(DetailCell.text(String(localized: "· 关闭于 \(UFormat.relative(closed))")))
        } else if let updated = issue.updatedAt, updated != issue.createdAt {
            views.append(DetailCell.text(String(localized: "· 更新于 \(UFormat.relative(updated))")))
        }
        return views
    }
}
