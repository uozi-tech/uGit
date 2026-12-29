import AppKit
import HostingKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// PR 与 Issue 详情栏共用的版式与组件：内容限宽 / 段间距、占位、正文（任务勾选框可写回）、状态标签、
/// 可关掉的错误行、讨论（评论行在 `HostingCommentRow`）、编辑标题正文的弹窗。

/// 详情栏版式：各段之间统一 `sectionSpacing`，内容最宽 `contentMaxWidth`（一行太长不好读，各段右边缘对齐）。
enum HostingDetailLayout {
    static let sectionSpacing = UD.Space.xxl
    static let contentMaxWidth: CGFloat = 820
}

/// 详情栏的滚动骨架：内容按段平铺进 `LazyVStack`（正文各块单独懒加载，长正文只建看得见的块），限宽并在宽窗口里居中。
struct HostingDetailScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content

    var body: some View {
        LazyScrollView {
            LazyVStack(alignment: .leading, spacing: 0, content: content)
                .padding(.horizontal, UD.Space.xxl)
                .padding(.top, UD.Space.xl)
                .padding(.bottom, UD.Space.xxxl)
                .frame(maxWidth: HostingDetailLayout.contentMaxWidth, alignment: .leading)
                // 宽窗口里内容列居中（靠左时右侧空一大块）；正文仍限宽，行太长读着累。
                .frame(maxWidth: .infinity)
        }
    }
}

/// 没选中条目时的详情栏。
struct HostingDetailPlaceholder: View {
    let symbol: String
    let text: String

    var body: some View {
        AppKitPane { PlaceholderView(symbol: symbol, title: text) }
    }
}

// MARK: - 正文

/// 正文：Markdown 排版；能改的人点任务勾选框就写回平台（评论里的勾选框始终只读）。勾选没保存时下面一行说明原因。
///
/// 多个子项（正文各块 + 勾选失败提示）：放在 `LazyVStack` 里时每块单独懒加载；首块离上一段 `sectionSpacing`。
/// 单独成一个视图：只有它观察勾选状态，勾选时不重排整个详情栏。
struct HostingBodySection<Subject: HostingThreadSubject>: View {
    let subject: Subject
    let thread: HostingThread<Subject>
    let onOpenLink: (URL) -> Void

    var body: some View {
        let hasBody = subject.body.contains { !$0.isWhitespace }
        if hasBody {
            MarkdownBlocks(
                markdown: subject.body,
                firstBlockSpacing: HostingDetailLayout.sectionSpacing,
                onOpenLink: onOpenLink,
                // 写回期间先只读：下一次勾选要在平台上的新正文基础上改。
                onToggleTask: thread.canEdit(subject) && !thread.isSavingTask
                    ? { index in Task { await thread.toggleTask(index) } }
                    : nil
            )
        }
        if let error = thread.taskError {
            DismissibleErrorText(error) { thread.dismissTaskError() }
                .accessibilityIdentifier("pull-request-task-error")
                .padding(.top, hasBody ? UD.Space.sm : HostingDetailLayout.sectionSpacing)
        }
    }
}

// MARK: - 编辑

/// 编辑标题和描述（草稿在 `thread.editDraft`，只发改过的字段）。
struct HostingEditSheet<Subject: HostingThreadSubject>: View {
    let thread: HostingThread<Subject>
    let titlePlaceholder: String
    let bodyPlaceholder: String

    var body: some View {
        if let draft = thread.editDraft {
            let onSave = { _ = Task { await thread.saveEdit() } }
            AppKitModal(id: draft.number, width: TitleBodyDialog.width, onDismiss: { thread.cancelEdit() }) {
                TitleBodyDialog.content(
                    heading: String(localized: "编辑 #\(draft.number)"), titlePlaceholder: titlePlaceholder, bodyPlaceholder: bodyPlaceholder,
                    title: draft.title, body: draft.body,
                    // 弹窗关掉（草稿变 nil）的那一刻输入框还可能写一次：草稿没了就什么都不做。
                    onEdit: { title, body in
                        thread.editDraft?.title = title
                        thread.editDraft?.body = body
                    },
                    status: { .init(canSave: thread.editDraft?.canSave ?? false, isSaving: thread.isSavingEdit, error: thread.editError) },
                    onCancel: { thread.cancelEdit() }, onSave: onSave)
            }
        }
    }
}

// MARK: - 讨论

/// 讨论：评论（PR 还有审查）按时间排下来，末尾是回复框。加载、空、失败三态分开。PR 与 Issue 详情共用。
struct HostingConversation<Subject: HostingThreadSubject>: View {
    let thread: HostingThread<Subject>
    /// 刷新按钮（PR 连详情一起重读）。
    let onRefresh: () -> Void
    let onOpenLink: (URL) -> Void

    /// body 是几个并列的子项（标题、每条评论、回复框），直接平铺进外面 `HostingDetailScroll` 的 `LazyVStack`：
    /// 几百条评论时只建看得见的那几条（每条都要解析 Markdown），同 `HostingBodySection`。所以外面不要再给它
    /// 整体加 padding（会加到每个子项上），段落间距在这里面给。
    var body: some View {
        AppKitBlock { ConversationHeaderView(thread: thread, onRefresh: onRefresh) }
            .id("conversation \(ObjectIdentifier(thread))")
            .padding(.top, HostingDetailLayout.sectionSpacing)

        switch thread.commentsLoad {
        case .failed(let message) where thread.comments.isEmpty:
            note(String(localized: "读取讨论失败：\(message)"), tint: UDNSColor.danger)
                .padding(.top, UD.Space.lg)
        case .loaded where thread.comments.isEmpty:
            note(String(localized: "还没有评论"), tint: UDNSColor.text3)
                .padding(.top, UD.Space.lg)
        // `where` 只管它前面那一个模式，两个都要写。
        case .idle where thread.comments.isEmpty, .loading where thread.comments.isEmpty:
            note(String(localized: "正在读取讨论…"), tint: UDNSColor.text3)
                .padding(.top, UD.Space.lg)
        default:
            let firstID = thread.comments.first?.id
            ForEach(thread.comments) { comment in
                HostingCommentRow(comment: comment, onOpen: onOpenLink)
                    .padding(.top, comment.id == firstID ? UD.Space.lg : UD.Space.xxl)
            }
        }

        AppKitBlock { HostingCommentComposer(thread: thread, onOpenLink: onOpenLink) }
            .id("composer \(ObjectIdentifier(thread))")
            .padding(.top, UD.Space.lg)
    }

    private func note(_ text: String, tint: NSColor) -> some View {
        AppKitBlock(make: { NoteBlock() }, update: { $0.show(text, color: tint) })
    }
}

/// 一段可选中、可折行的说明。
final class NoteBlock: BlockView {
    private let label: UDLabel

    init(style: UDTextStyle = .note) {
        label = UDLabel(style: style)
        super.init(frame: .zero)
        label.isSelectable = true
        pin(label)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ text: String, color: NSColor) {
        label.text = text
        label.color = color
    }
}

/// 「讨论 N」、刷新，下面一条细线。
private final class ConversationHeaderView<Subject: HostingThreadSubject>: BlockView {
    private var observation: UDObservation?

    init(thread: HostingThread<Subject>, onRefresh: @escaping () -> Void) {
        super.init(frame: .zero)
        let count = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1)
        let refresh = UDRefreshButtonView(side: 22, accessibilityName: String(localized: "刷新讨论"), onPress: onRefresh)
        refresh.toolTip = String(localized: "刷新讨论")
        let row = UDDialogStack.row([UDLabel(String(localized: "讨论"), style: .emphasis, lines: 1), count, UDDialogStack.spacer(), refresh], spacing: UD.Space.xs)
        pin(UDDialogStack.group([row, HairlineView()], spacing: UD.Space.xs))
        observation = UDObservation {
            count.isHidden = thread.commentsLoad != .loaded || thread.comments.isEmpty
            count.text = "\(thread.comments.count)"
            refresh.isRefreshing = thread.commentsLoad == .loading
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
