import AppKit
import GitKit
import HostingKit
import SwiftUI
import UDesignKit

/// PR 页右栏：顶上一行页签（对话 / 提交 / 改动文件，`PullRequestDetailTabBar`），下面是当前页签的内容。
///
/// 「对话」：标题与元信息、评审人、检出 / 打开、CI、合并区、正文、讨论与回复。各段之间统一 `sectionSpacing`；
/// CI 与合并区各铺一层浅底撑满栏宽（填充即边界），正文和讨论直接排在卡面上。
/// 「提交」「改动文件」用本地 git 读（`PullRequestChangesModel`）：选中 PR 就开始读，页签上的数量随即出来。
struct PullRequestDetailColumn: View {
    let repository: RepositoryModel
    let model: RepositoryHostingModel

    var body: some View {
        // CI 结果到达只递增 `statuses.version`（列表预取也算）：只在检查面板与合并区里读它，别让整栏（含每条评论）跟着重算。
        if let pullRequest = model.selectedPullRequest {
            let detail = model.pullRequestDetail
            let changes = model.pullRequestChanges
            VStack(alignment: .leading, spacing: 0) {
                AppKitPane(make: { PullRequestDetailTabBar(changes: changes) }, update: { $0.show(pullRequest) })
                    .id(ObjectIdentifier(changes))
                    .frame(height: 40)
                UDPaneDivider(.horizontal)
                switch changes.tab {
                case .conversation:
                    conversation(pullRequest, detail: detail)
                case .commits:
                    PullRequestCommitsTab(repository: repository, changes: changes, pullRequest: pullRequest)
                case .files:
                    PullRequestFilesTab(repository: repository, changes: changes, pullRequest: pullRequest)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .task(id: pullRequest.number) { detail.show(pullRequest.number) }
            // 换了 PR、有新推送（head 变）或目标分支前进（base 变）时重读提交与改动文件。
            .onChange(of: PullRequestChangesModel.Target(pullRequest), initial: true) {
                model.showPullRequestChanges(pullRequest)
            }
        } else {
            HostingDetailPlaceholder(symbol: "arrow.triangle.pull", text: String(localized: "选择左侧的 PR 查看详情"))
                .task {
                    model.pullRequestDetail.show(nil)
                    model.showPullRequestChanges(nil)
                }
        }
    }

    private func conversation(_ pullRequest: HostingPullRequest, detail: PullRequestDetailModel) -> some View {
        // 懒加载：正文按块平铺进 LazyVStack（`HostingBodySection` 的 body 是多个子项），长正文只建看得见的块。
        // 以前整段正文在一个 VStack 里同步排完才出画面，Renovate 那种几十 KB 的正文点开要等半秒多。
        HostingDetailScroll {
            AppKitBlock(make: { PullRequestHeadView(repository: repository, model: model, pullRequest: pullRequest) }, update: { $0.show(pullRequest) })
                // 懒加载的栈里各段的 id 不能相同，否则后一段只占位置不画。
                .id("head \(ObjectIdentifier(model))")
            PullRequestChecksSection(statuses: model.statuses, sha: pullRequest.head.sha) { repository.openWebPage($0) }
                .padding(.top, HostingDetailLayout.sectionSpacing)
            AppKitBlock(make: { PullRequestMergeSection(pullRequest: pullRequest, detail: detail, statuses: model.statuses) }, update: { $0.show(pullRequest) })
                .id("merge \(ObjectIdentifier(model))")
                .padding(.top, HostingDetailLayout.sectionSpacing)
            HostingBodySection(subject: pullRequest, thread: detail.thread, onOpenLink: { repository.openWebPage($0) })
            // 讨论也平铺进 LazyVStack（评论一条一个子项）；段落间距在它里面给，这里不加 padding。
            HostingConversation(thread: detail.thread, onRefresh: { detail.reload() }, onOpenLink: { repository.openWebPage($0) })
        }
    }
}

// MARK: - 头部

/// 标题 + 编号，「状态 谁 请求合并 head → base · 更新时间」，评审人一行，操作按钮。
final class PullRequestHeadView: BlockView {
    private let pullRequest: DialogState<HostingPullRequest>
    private var observation: UDObservation?

    init(repository: RepositoryModel, model: RepositoryHostingModel, pullRequest initial: HostingPullRequest) {
        let pullRequest = DialogState(initial), detail = model.pullRequestDetail
        self.pullRequest = pullRequest
        let title = HostingTitleView()
        let reviewers = PullRequestReviewersRow(pullRequest: pullRequest, detail: detail)
        let checkout = UDButtonView(String(localized: "检出"), systemImage: "arrow.down.to.line", height: 28) { Task { await model.checkout(pullRequest.value) } }
        let browse = UDButtonView(String(localized: "在浏览器中打开"), style: .secondary, systemImage: "safari", height: 28) {
            if let url = pullRequest.value.htmlURL { repository.openWebPage(url) }
        }
        let edit = UDButtonView(String(localized: "编辑"), style: .secondary, systemImage: "pencil", height: 28) { detail.thread.beginEdit(pullRequest.value) }
        edit.toolTip = String(localized: "编辑标题和描述")
        super.init(frame: .zero)
        pin(UDDialogStack.group([title, reviewers, UDDialogStack.row([checkout, browse, edit, UDDialogStack.spacer()], spacing: UD.Space.sm)], spacing: UD.Space.lg))
        var shown: HostingPullRequest?
        observation = UDObservation { [weak self] in
            let current = pullRequest.value
            if current != shown {
                shown = current
                title.show(title: current.title, number: current.number, meta: Self.meta(current))
            }
            reviewers.refresh(current, detail: detail)
            checkout.isLoading = model.isOperationRunning
            checkout.isEnabled = !model.isOperationRunning
            browse.isHidden = current.htmlURL == nil
            edit.isHidden = !detail.thread.canEdit(current)
            self?.heightChanged()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ pullRequest: HostingPullRequest) { if self.pullRequest.value != pullRequest { self.pullRequest.value = pullRequest } }

    /// 窄栏里放不下一行时自动折行。两个分支标签各是一格：长的那个自己截断，不拖累另一个。
    private static func meta(_ pullRequest: HostingPullRequest) -> [NSView] {
        var views: [NSView] = []
        if let style = PullRequestStateTag.style(pullRequest, hidesOpen: false) {
            views.append(DetailCell.row([ChipView.state(symbol: style.symbol, title: style.title, tint: NSColor(style.tint))]))
        }
        views += [
            DetailCell.user(pullRequest.author, trailing: [UDLabel(String(localized: "请求合并"), style: .note, color: UDNSColor.text3, lines: 1)]),
            DetailCell.row([ChipView.branch(headLabel(pullRequest))]),
            DetailCell.row([UDSymbolView("arrow.right", size: 10, color: UDNSColor.text3)]),
            DetailCell.row([ChipView.branch(pullRequest.base.ref)]),
        ]
        if let date = pullRequest.updatedAt { views.append(DetailCell.text(String(localized: "· 更新于 \(UFormat.relative(date))"))) }
        return views
    }

    /// fork 来的 PR 显示 `owner:branch`。
    static func headLabel(_ pullRequest: HostingPullRequest) -> String {
        if PullRequestCheckoutPlan.isSameRepository(pullRequest) { return pullRequest.head.ref }
        let owner = pullRequest.head.repository?.owner.login
        return owner.map { "\($0):\(pullRequest.head.ref)" } ?? pullRequest.head.ref
    }
}

/// PR 状态的样子：进行中 / 草稿 / 已合并 / 已关闭（详情标题与列表行共用）。
enum PullRequestStateTag {
    /// - Parameter hidesOpen: 列表行里只标出「不是进行中」的状态。
    static func style(_ pullRequest: HostingPullRequest, hidesOpen: Bool) -> (symbol: String, title: String, tint: Color)? {
        switch pullRequest.state {
        case .merged:
            return ("arrow.triangle.merge", String(localized: "已合并"), UD.accentViolet)
        case .closed:
            return ("xmark.circle", String(localized: "已关闭"), UD.danger)
        case .open where pullRequest.isDraft:
            return ("pencil.line", String(localized: "草稿"), UD.text3)
        case .open:
            return hidesOpen ? nil : ("arrow.triangle.pull", String(localized: "进行中"), UD.success)
        }
    }
}

// MARK: - CI

/// 详情里的 CI 检查面板：单独一个视图，CI 结果到达（`version` 递增）时只重画这一块。
private struct PullRequestChecksSection: View {
    let statuses: CommitStatusStore
    let sha: String
    let onOpen: (URL) -> Void

    var body: some View {
        // CI 结果存在不参与观察的字典里，到达时只递增 version：读一下，结果到了才会重画。
        let _ = statuses.version
        CommitChecksPanel(
            summary: statuses.summary(for: sha),
            entry: statuses.entry(for: sha),
            presentation: .inline,
            onRefresh: { statuses.refresh(sha) },
            isRefreshing: statuses.isLoading(sha),
            loadDetails: { statuses.loadDetails(sha) },
            onOpen: onOpen
        )
    }
}

// MARK: - 合并区

/// 能否合并的现状 + 逐条条件（审查 / 必需检查 / 冲突 / 权限，同 GitHub 网页）+ 合并（可选方式）/ 满足条件后自动合并 /
/// 取消自动合并 / 关闭 / 重新打开。合并、开自动合并、关闭先过窗口级确认框。
final class PullRequestMergeSection: BlockView {
    private let pullRequest: DialogState<HostingPullRequest>
    private let detail: PullRequestDetailModel
    private let column = NSView()
    private var built: String?
    private var observation: UDObservation?

    /// - Parameter statuses: 合并闸门要看 CI 总结论：读 `version`，CI 结果到了这里跟着重算。
    init(pullRequest: HostingPullRequest, detail: PullRequestDetailModel, statuses: CommitStatusStore) {
        self.pullRequest = DialogState(pullRequest)
        self.detail = detail
        super.init(frame: .zero)
        pin(column, inset: UD.Space.md)
        observation = UDObservation { [weak self] in
            _ = statuses.version
            self?.rebuildIfNeeded()
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ pullRequest: HostingPullRequest) { if self.pullRequest.value != pullRequest { self.pullRequest.value = pullRequest } }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UD.Radius.md, yRadius: UD.Radius.md).stroke()
    }

    private func rebuildIfNeeded() {
        let current = pullRequest.value
        let verdict = detail.mergeVerdict(for: current)
        let autoMerge = current.state == .open ? detail.requirements?.autoMerge : nil
        let key = "\(current.number)|\(current.state)|\(String(describing: current.mergedAt))|\(verdict)|\(String(describing: autoMerge))|\(String(describing: detail.action))"
            + "|\(detail.actionError ?? "")|\(detail.mergeMethods)|\(detail.mergeMethod)"
        guard key != built else { return }
        built = key
        var rows = [status(verdict, autoMerge: autoMerge)]
        if !verdict.conditions.isEmpty, verdict.blocker != .computing { rows.append(conditionList(verdict.conditions)) }
        if let message = detail.actionError {
            let error = ErrorLineView { [detail] in detail.dismissActionError() }
            error.text = message
            rows.append(error)
        }
        if current.state != .merged { rows.append(buttons(current, verdict, autoMerge: autoMerge)) }
        column.subviews.forEach { $0.removeFromSuperview() }
        column.pin(UDDialogStack.group(rows, spacing: UD.Space.md))
        heightChanged()
    }

    // MARK: 状态行

    private func status(_ verdict: PullRequestMergeGate.Verdict, autoMerge: PullRequestMergeRequirements.AutoMerge?) -> NSView {
        let blocker = verdict.blocker
        let mark: NSView
        if blocker == .computing {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .mini
            spinner.startAnimation(nil)
            mark = spinner
        } else {
            mark = UDSymbolView(autoMerge != nil ? "clock.badge.checkmark.fill" : Self.symbol(blocker), size: 12, weight: .semibold,
                                color: autoMerge != nil ? UDNSColor.accentInk : NSColor(Self.tint(blocker)))
        }
        let headline = UDLabel(statusText(verdict, autoMerge: autoMerge), style: UDTextStyle(size: 12.5, line: 18, weight: .medium))
        let note = autoMerge.map { UDLabel(autoMergeDetail($0), style: UDTextStyle(size: 11.5, line: 16), color: UDNSColor.text3) }
        return Self.item(mark, height: 18, texts: [headline] + (note.map { [$0] } ?? []), identifier: "pull-request-merge-status")
    }

    /// 图标对齐第一行字，右边几行字左对齐；读屏合成一句。
    private static func item(_ mark: NSView, height: CGFloat, texts: [UDLabel], identifier: String? = nil) -> NSView {
        let box = NSView()
        mark.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(mark)
        NSLayoutConstraint.activate([
            box.widthAnchor.constraint(equalToConstant: 16), box.heightAnchor.constraint(equalToConstant: height),
            mark.centerXAnchor.constraint(equalTo: box.centerXAnchor), mark.centerYAnchor.constraint(equalTo: box.centerYAnchor),
        ])
        let column = UDDialogStack.group(texts, spacing: 1)
        column.setHuggingPriority(.init(1), for: .horizontal)
        let row = UDDialogStack.row([box, column], spacing: UD.Space.xs)
        row.alignment = .top
        let view = NSView()
        view.pin(row)
        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.staticText)
        view.setAccessibilityLabel(texts.map(\.text).joined(separator: "，"))
        view.setAccessibilityIdentifier(identifier)
        return view
    }

    private func statusText(_ verdict: PullRequestMergeGate.Verdict, autoMerge: PullRequestMergeRequirements.AutoMerge?) -> String {
        guard let blocker = verdict.blocker else { return String(localized: "可以合并") }
        if blocker == .merged, let date = pullRequest.value.mergedAt {
            return String(localized: "已合并 · \(UFormat.relative(date))")
        }
        if autoMerge != nil { return String(localized: "已开启自动合并") }
        // 原因下面逐条列出了：标题只说结论，不重复。
        if verdict.conditions.contains(where: { $0.status == .failed || $0.status == .pending }) {
            return String(localized: "暂不能合并")
        }
        return blocker.message
    }

    private func autoMergeDetail(_ autoMerge: PullRequestMergeRequirements.AutoMerge) -> String {
        var parts = [autoMerge.method.map { String(localized: "满足条件后用「\($0.title)」自动合并") }
            ?? String(localized: "满足条件后自动合并")]
        if let login = autoMerge.enabledBy?.login { parts.append(String(localized: "由 \(login) 开启")) }
        if let date = autoMerge.enabledAt { parts.append(UFormat.relative(date)) }
        return parts.joined(separator: " · ")
    }

    private static func symbol(_ blocker: PullRequestMergeGate.Blocker?) -> String {
        switch blocker {
        case nil: "checkmark.circle.fill"
        case .merged: "arrow.triangle.merge"
        case .closed: "xmark.circle.fill"
        case .draft: "pencil.line"
        case .checksPending, .computing: "clock.fill"
        case .reviewRequired: "person.badge.clock.fill"
        case .conflicts, .protection, .behind, .checksFailed, .noPermission, .cannotMergeIntoBranch, .changesRequested:
            "exclamationmark.triangle.fill"
        }
    }

    private static func tint(_ blocker: PullRequestMergeGate.Blocker?) -> Color {
        switch blocker {
        case nil: UD.success
        case .merged: UD.accentViolet
        case .closed, .conflicts, .checksFailed, .changesRequested: UD.danger
        case .draft, .noPermission, .cannotMergeIntoBranch, .computing: UD.text3
        case .checksPending, .protection, .behind, .reviewRequired: UD.warning
        }
    }

    // MARK: 条件

    private func conditionList(_ conditions: [PullRequestMergeGate.Condition]) -> NSView {
        let list = UDDialogStack.group(conditions.map { condition in
            var texts = [UDLabel(condition.title, style: .note, color: UDNSColor.text2)]
            if let detail = condition.detail, !detail.isEmpty {
                let label = UDLabel(detail, style: .label, color: UDNSColor.text3)
                label.isSelectable = true
                texts.append(label)
            }
            return Self.item(UDSymbolView(Self.symbol(condition.status), size: 11, weight: .semibold, color: NSColor(Self.tint(condition.status))), height: 17, texts: texts)
        }, spacing: UD.Space.xs)
        list.setAccessibilityElement(true)
        list.setAccessibilityRole(.group)
        list.setAccessibilityIdentifier("pull-request-merge-conditions")
        return list
    }

    private static func symbol(_ status: PullRequestMergeGate.Condition.Status) -> String {
        switch status {
        case .met: "checkmark"
        case .pending: "circle.dotted"
        case .failed: "xmark"
        case .warning: "exclamationmark"
        }
    }

    private static func tint(_ status: PullRequestMergeGate.Condition.Status) -> Color {
        switch status {
        case .met: UD.success
        case .pending: UD.warning
        case .failed: UD.danger
        case .warning: UD.text3
        }
    }

    // MARK: 按钮

    private func buttons(_ pullRequest: HostingPullRequest, _ verdict: PullRequestMergeGate.Verdict, autoMerge: PullRequestMergeRequirements.AutoMerge?) -> NSView {
        let action = detail.action, detail = detail
        func button(_ title: String, busyTitle: String, _ busy: PullRequestDetailModel.Action, style: UDButtonKind = .primary, symbol: String? = nil,
                    isEnabled: Bool = true, run: @escaping () -> Void) -> UDButtonView {
            let button = UDButtonView(action == busy ? busyTitle : title, style: style, systemImage: symbol, height: 28, isLoading: action == busy, onPress: run)
            button.isEnabled = isEnabled && action == nil
            return button
        }
        guard pullRequest.state == .open else {
            return UDDialogStack.row([
                button(String(localized: "重新打开"), busyTitle: String(localized: "正在重新打开…"), .reopening, style: .secondary, symbol: "arrow.uturn.backward") {
                    Task { await detail.setOpen(pullRequest, isOpen: true) }
                }, UDDialogStack.spacer(),
            ], spacing: UD.Space.sm)
        }
        var views: [NSView] = []
        if autoMerge != nil {
            views.append(button(String(localized: "取消自动合并"), busyTitle: String(localized: "正在取消…"), .disablingAutoMerge, style: .secondary, symbol: "xmark.circle") {
                Task { await detail.disableAutoMerge(pullRequest) }
            })
        } else if verdict.canEnableAutoMerge {
            let enable = button(String(localized: "满足条件后自动合并"), busyTitle: String(localized: "正在开启…"), .enablingAutoMerge, symbol: "clock.badge.checkmark") {
                detail.requestAutoMerge(pullRequest)
            }
            enable.toolTip = String(localized: "审查和必需的检查都满足后由平台自动合并")
            views += [enable, methodPicker(isEnabled: action == nil)]
        } else {
            let canMerge = verdict.blocker == nil
            views += [button(String(localized: "合并"), busyTitle: String(localized: "正在合并…"), .merging, symbol: "arrow.triangle.merge", isEnabled: canMerge) {
                detail.requestMerge(pullRequest)
            }, methodPicker(isEnabled: canMerge && action == nil)]
        }
        views += [UDDialogStack.spacer(), button(String(localized: "关闭 PR"), busyTitle: String(localized: "正在关闭…"), .closing, style: .ghost) { detail.requestClose(pullRequest) }]
        return UDDialogStack.row(views, spacing: UD.Space.sm)
    }

    /// 合并方式：只允许一种时就是一行说明，多种时是下拉。
    private func methodPicker(isEnabled: Bool) -> NSView {
        let methods = detail.mergeMethods, current = detail.mergeMethod
        guard methods.count > 1 else { return UDLabel(current.title, style: .note, color: UDNSColor.text3, lines: 1) }
        let picker = UDPickerView(selection: current, options: methods.map { ($0, $0.title) }, menuWidth: 240,
                                  accessibilityName: String(localized: "合并方式：\(current.title)")) { [detail] in detail.preferredMergeMethod = $0 }
        picker.toolTip = current.explanation
        picker.isEnabled = isEnabled
        return picker
    }
}
