import AppKit
import GitKit
import HostingKit
import SwiftUI
import UDesignKit

/// 应用内新建 PR（Gitea）。原版标题直接用分支名、正文为空；这里标题、正文、目标分支都可编辑。
struct CreatePullRequestForm: View {
    let onClose: () -> Void
    @State private var form: CreatePullRequestModel

    init(repository: RepositoryModel, model: RepositoryHostingModel, context: RepositoryHostingModel.Context, onClose: @escaping () -> Void) {
        self.onClose = onClose
        _form = State(initialValue: CreatePullRequestModel(repository: repository, hosting: model, context: context))
    }

    var body: some View {
        AppKitModal(id: 0, width: 520, onDismiss: { if !form.submission.value.isRunning { onClose() } }) {
            CreatePullRequestDialog.content(form: form, onClose: onClose)
        }
        // 助手起草的标题 / 正文 / 目标分支。
        .onChange(of: form.hosting.pullRequestDraft, initial: true) { form.applyDraft() }
        // 换了目标分支（或推送后上游变了）重新比一次。
        .task(id: form.comparisonID) { await form.compare() }
    }
}

/// 「新建 PR」填到一半的内容，与能不能提交的判断。
@Observable
final class CreatePullRequestModel {
    let repository: RepositoryModel
    let hosting: RepositoryHostingModel
    let context: RepositoryHostingModel.Context
    let submission = DialogState(DialogSubmission())

    var base = ""
    var title = ""
    var body = ""
    /// 源分支相对所选目标分支的新提交数（远端跟踪分支之间比）；还在比或比不了为 nil。
    private(set) var commitsAhead: Int?

    init(repository: RepositoryModel, hosting: RepositoryHostingModel, context: RepositoryHostingModel.Context) {
        self.repository = repository
        self.hosting = hosting
        self.context = context
        let candidates = baseCandidates
        base = candidates.contains(hosting.defaultBranch) ? hosting.defaultBranch : (candidates.first ?? hosting.defaultBranch)
        title = branchName ?? ""
    }

    private var branchName: String? { repository.status?.branch.branchName }
    private var upstream: String? { repository.status?.branch.upstream }

    var head: String? {
        branchName.map { PullRequestHead.remoteBranchName(upstream: upstream, fallback: $0) }
    }

    /// 目标 remote 上的分支（不含 `HEAD`）。
    var baseCandidates: [String] {
        repository.branches
            .filter { $0.kind == .remote(context.target.remoteName) && $0.name != "HEAD" }
            .map(\.name)
            .sorted()
    }

    /// 不能提交的原因（未推送、分离头指针、与目标相同等）。
    var blocker: String? {
        guard let branchName else { return String(localized: "当前处于分离头指针状态，先切换到分支。") }
        guard upstream != nil else { return String(localized: "分支 \(branchName) 还没有推送到远端，先推送再创建 PR。") }
        if head == base { return String(localized: "源分支与目标分支相同。") }
        if commitsAhead == 0, let head { return PullRequestBranchDiff.noChangesMessage(head: head, base: base) }
        return nil
    }

    var canSubmit: Bool { blocker == nil && !title.trimmingCharacters(in: .whitespaces).isEmpty && !base.isEmpty }

    var comparisonID: String { "\(base)|\(upstream ?? "")|\(repository.lastRefreshedAt?.timeIntervalSince1970 ?? 0)" }

    func compare() async {
        commitsAhead = nil
        guard !base.isEmpty else { return }
        let ahead = await hosting.currentBranchCommitsAhead(of: base)
        if !Task.isCancelled { commitsAhead = ahead }
    }

    /// 读走助手的草稿即清空，用户之后的编辑不会被覆盖。
    func applyDraft() {
        guard let draft = hosting.pullRequestDraft else { return }
        hosting.pullRequestDraft = nil
        if baseCandidates.isEmpty || baseCandidates.contains(draft.base) { base = draft.base }
        title = draft.title
        body = draft.body
    }

    func submit(onSuccess: @escaping () -> Void) {
        guard canSubmit, let head else { return }
        let (base, title, body) = (base, title.trimmingCharacters(in: .whitespacesAndNewlines), body)
        submission.run({ [hosting] in _ = try await hosting.createPullRequest(base: base, head: head, title: title, body: body) }, onSuccess: onSuccess)
    }
}

enum CreatePullRequestDialog {
    static func content(form: CreatePullRequestModel, onClose: @escaping () -> Void) -> DialogFormView {
        let head = UDBadgeView(chip: "")
        let base = UDPickerView(selection: form.base, options: [], placeholder: String(localized: "选择目标分支"), menuWidth: 240,
                                accessibilityName: String(localized: "目标分支")) { form.base = $0 }
        let branches = UDDialogStack.row([head, UDSymbolView("arrow.right", size: 11, color: UDNSColor.text3), base, UDDialogStack.spacer()],
                                         spacing: UD.Space.sm)
        let title = UDTextFieldView(label: String(localized: "标题"), placeholder: String(localized: "PR 标题")) { form.title = $0 }
        let body = UDTextAreaView(label: String(localized: "描述"), placeholder: String(localized: "描述这次改动（可选）"), minHeight: 110, maxHeight: 240) {
            form.body = $0
        }
        let problem = UDLabel(style: .note)
        title.focus()
        return DialogFormView(title: String(localized: "新建 PR"), confirmTitle: String(localized: "创建 PR"), rows: [branches, title, body, problem],
                              onCancel: onClose) { dialog in
            let submission = form.submission.value
            let blocker = form.blocker
            head.text = form.head ?? "—"
            base.options = form.baseCandidates.map { ($0, $0) }
            base.selection = form.base
            title.text = form.title
            body.text = form.body
            problem.text = submission.error ?? blocker ?? ""
            problem.color = submission.error == nil ? UDNSColor.caution : UDNSColor.danger
            problem.isHidden = submission.error == nil && blocker == nil
            dialog.isBusy = submission.isRunning
            dialog.confirmTitle = submission.isRunning ? String(localized: "正在创建…") : String(localized: "创建 PR")
            dialog.canConfirm = form.canSubmit
        } onConfirm: { form.submit(onSuccess: onClose) }
    }
}
