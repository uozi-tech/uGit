import AppKit
import SwiftUI
import UDesignKit

/// 外部 agent 推来的提交审阅（`ugitctl review`）：完整 diff 预览 + 可编辑的提交说明。
/// 点「提交」才真的提交（先 add 请求里的路径）；点「拒绝」什么也不动，agent 那头收到拒绝。
struct ReviewSheet: View {
    let reviews: ReviewCenter
    let request: ReviewCenter.Request
    /// 这个仓库提交编辑区里的草稿：用户自己写过说明时可以一键改用它（提交后草稿照常清掉）。
    var draft: CommitDraft?

    var body: some View {
        // 点外面、按 esc 都不关：必须明确提交或拒绝。
        AppKitModal(id: request.id, width: 640, onDismiss: {}) {
            ReviewFormView(reviews: reviews, request: request, draft: draft)
        }
    }
}

final class ReviewFormView: NSView {
    private let reviews: ReviewCenter
    private let request: ReviewCenter.Request
    private let draft: CommitDraft?

    let summaryField: UDTextFieldView
    let descriptionArea: UDTextAreaView
    let commitButton = UDButtonView(String(localized: "提交"), systemImage: "checkmark")
    let rejectButton = UDButtonView(String(localized: "拒绝"), style: .secondary)
    private let draftHint = UDLabel(style: .note, color: UDNSColor.text3, lines: 1, yieldsWidth: true)
    private let draftRow: NSView
    private let failure = UDLabel(style: .note, color: UDNSColor.danger)
    private var observation: UDObservation?

    init(reviews: ReviewCenter, request: ReviewCenter.Request, draft: CommitDraft?) {
        self.reviews = reviews
        self.request = request
        self.draft = draft
        summaryField = UDTextFieldView(label: String(localized: "提交标题"), placeholder: String(localized: "提交标题（必填）"), text: request.summary)
        descriptionArea = UDTextAreaView(placeholder: String(localized: "详细说明（可选）"), text: request.description, minHeight: 48, maxHeight: 120)
        let useDraft = UDButtonView(String(localized: "改用编辑区的说明"), style: .ghost, height: 24)
        draftRow = UDDialogStack.row([draftHint, useDraft], spacing: UD.Space.sm)
        super.init(frame: .zero)

        summaryField.onChange = { [weak self] _ in self?.render() }
        descriptionArea.onChange = { [weak self] _ in self?.render() }
        useDraft.onPress = { [weak self] in
            guard let self, let draft else { return }
            summaryField.text = draft.summary
            descriptionArea.text = draft.body
            render()
        }
        rejectButton.onPress = { reviews.reject(request.id) }
        commitButton.onPress = { [weak self] in
            guard let self else { return }
            let summary = summaryField.text, description = descriptionArea.text
            Task { await reviews.approve(request.id, summary: summary, description: description) }
        }
        commitButton.keyEquivalent = "\r"
        failure.isSelectable = true

        let omitted = UDLabel(String(localized: "预览只显示前面一部分，另有 \(request.omittedDiffLines) 行没有显示；提交时照样全部包含。"),
                              style: .note, color: UDNSColor.text3)
        omitted.isHidden = request.omittedDiffLines == 0
        let stack = UDDialogStack(
            rows: [
                UDDialogStack.group([
                    UDLabel(String(localized: "AI 工具请求提交到「\(request.repositoryTitle)」"), style: UDDialogStack.titleStyle),
                    UDLabel(subtitle, style: .note, color: UDNSColor.text2),
                ], spacing: 4),
                draftRow, summaryField, descriptionArea, UnwrappedTextView(request.diffPreview, height: 300), omitted, failure,
            ],
            footer: UDDialogStack.footer(buttons: [rejectButton, commitButton])
        )
        stack.spacing = UD.Space.md
        pin(stack)
        UDKeyLoop.connect([summaryField, descriptionArea, rejectButton, commitButton])
        observation = UDObservation { [weak self] in self?.render() }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func render() {
        let committing = reviews.committing.contains(request.id)
        rejectButton.isEnabled = !committing
        commitButton.isLoading = committing
        commitButton.isEnabled = !committing && !summaryField.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        failure.text = reviews.failures[request.id] ?? ""
        failure.isHidden = reviews.failures[request.id] == nil
        if let draft, draft.persistableSnapshot != nil, draft.summary != summaryField.text || draft.body != descriptionArea.text {
            draftHint.text = String(localized: "提交编辑区里有你写的说明：「\(draft.summary)」")
            draftRow.isHidden = false
        } else {
            draftRow.isHidden = true
        }
    }

    private var subtitle: String {
        if request.paths.isEmpty {
            return String(localized: "将提交当前已暂存的改动。确认无误后点「提交」，也可以先改说明。")
        }
        return String(localized: "将先暂存 \(request.paths.count) 个路径，再连同已暂存的改动一起提交。确认无误后点「提交」，也可以先改说明。")
    }
}

/// 不折行的只读等宽文字，横竖都能滚（diff 预览）。弹窗放不下时先压矮它，不低于 80。
final class UnwrappedTextView: NSView {
    init(_ text: String, height: CGFloat) {
        super.init(frame: .zero)
        let scroll = NSScrollView()
        scroll.borderType = .noBorder
        scroll.drawsBackground = true
        scroll.backgroundColor = NSColor(UD.termBg)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.scrollerStyle = .overlay

        let view = NSTextView(usingTextLayoutManager: true)
        let unlimited = CGFloat.greatestFiniteMagnitude
        view.isEditable = false
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: UD.Space.sm, height: UD.Space.sm)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = true
        view.maxSize = NSSize(width: unlimited, height: unlimited)
        view.textContainer?.widthTracksTextView = false
        view.textContainer?.size = NSSize(width: unlimited, height: unlimited)
        view.textContainer?.lineFragmentPadding = 0
        view.textStorage?.setAttributedString(NSAttributedString(string: text, attributes: [
            .font: DrawFont.mono(11), .foregroundColor: UDNSColor.text,
        ]))
        scroll.documentView = view
        pin(scroll)

        wantsLayer = true
        layer?.cornerRadius = UD.Layout.wellRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        let ideal = heightAnchor.constraint(equalToConstant: height)
        ideal.priority = .init(480)
        NSLayoutConstraint.activate([ideal, heightAnchor.constraint(greaterThanOrEqualToConstant: min(height, 80))])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
