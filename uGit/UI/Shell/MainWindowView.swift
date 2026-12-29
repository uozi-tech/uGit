import GitKit
import AppKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// 主窗口：分区方案 v3.3。
///
/// 画布 `UD.pageBg` 上直接画标题栏、图标导航轨和状态栏；内容区是**一张** `.udCard()`，卡里的
/// 栏（列表 | 内容）只用 `UDPaneDivider` 分开（线和底色差只用其一）。⌘K 切换器、重命名、
/// 移除确认都是窗口内的 `UDModal`。
struct MainWindowView: View {
    let window: WindowModel

    var body: some View {
        VStack(spacing: 0) {
            TitleBar(window: window)
                .zIndex(1)
            HStack(spacing: 0) {
                NavRail(window: window)
                card
                    .padding(.trailing, UD.Layout.cardInset)
            }
            WindowStatusBar(window: window)
        }
        .background(UD.pageBg)
        .foregroundStyle(UD.text)
        // 系统控件（光标、勾选等实心部位）的强调色；文字图标各自取 `accentInk`。
        .tint(UD.accent)
        .ignoresSafeArea()
        .frame(minWidth: 900, minHeight: 520)
        // 切换器开关的淡入淡出只作用在浮层自己身上：挂在根视图上会把同一帧里整棵树的布局变化都带上动画（U25）。
        .overlay { modals.animation(.easeOut(duration: 0.12), value: window.isSwitcherPresented) }
    }

    private var card: some View {
        HStack(spacing: 0) {
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                // 弹窗盖着时，页里旁观鼠标的双击（`onDoubleClick`）不响应：在弹窗里双击选词不会切到底下的分支。
                .environment(\.modalCoversContent, isModalPresented)
            if let assistant = window.assistant, assistant.isPresented {
                UDPaneDivider()
                AssistantPanel(assistant: assistant)
                    .frame(width: 380)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .udCard()
        // 角帽：卡里贴边的是 AppKit 内容（提交表格），圆角裁剪对 NSView 不一定生效，
        // 方角会从圆角外漏出来；用画布色盖住四角之外（同 uTable）。
        .overlay {
            CardCornerCaps(radius: UD.Layout.cardRadius)
                .fill(UD.pageBg, style: FillStyle(eoFill: true))
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    private var content: some View {
        Group {
            if let repository = window.repository {
                VStack(spacing: 0) {
                    if let state = repository.operationState {
                        OperationBanner(repository: repository, state: state)
                        UDPaneDivider(.horizontal)
                    }
                    // U6 页面保活：打开过的页一直挂着，切走只是藏起来（不拆 NSTableView、不丢滚动位置和选中）。
                    // 透明度和命中测试管不到 AppKit 的光标矩形与跟踪区，藏起来的页要经 `appKitScreenHidden`
                    // 让原生视图自己 `isHidden`（见 AppKitScreenHidden.swift）。
                    ZStack {
                        HostingWatch(repository: repository)
                        ForEach(window.retainedSections) { section in
                            let hidden = section != window.section
                            page(section, repository: repository)
                                .opacity(hidden ? 0 : 1)
                                .allowsHitTesting(!hidden)
                                .disabled(hidden)
                                .accessibilityHidden(hidden)
                                .environment(\.appKitScreenHidden, hidden)
                        }
                    }
                    // 换仓库时整组页重建：页里的 `@State`（分支过滤词、没写完的 Issue / PR 表单）不能带到下一个仓库。
                    // 保活的页本来就在 `WindowModel.open` 里清成只剩当前一页，重建的只是这一页。
                    .id(ObjectIdentifier(repository))
                }
            } else {
                AppKitPane { WelcomeView(window: window) }
            }
        }
    }

    @ViewBuilder
    private func page(_ section: WorkspaceSection, repository: RepositoryModel) -> some View {
        switch section {
        case .changes: ChangesView(repository: repository)
        case .history: HistoryView(repository: repository)
        case .branches: BranchesView(repository: repository)
        case .stashes: StashView(repository: repository)
        case .pullRequests: PullRequestsView(repository: repository)
        case .issues: IssuesView(repository: repository)
        case .graph: GraphView(repository: repository)
        case .worktrees: WorktreesView(window: window, repository: repository)
        case .config: ConfigEditorView(repository: repository)
        }
    }

    /// 有没有窗口内弹窗：与下面 `modals` 的分支一一对应（改其一要改另一）。
    private var isModalPresented: Bool {
        let repository = window.repository
        return window.credentials.prompt(for: window.id) != nil
            || window.quitConfirmation != nil
            || window.identityPrompt != nil
            || window.hub?.cleanups?.request(forWindow: window.id) != nil
            || (repository.map { window.hub?.reviews.pending(forRepository: $0.root.path) != nil } ?? false)
            || repository?.alert != nil
            || repository?.confirmation != nil
            || repository?.branchDialog != nil
            || repository?.dialog != nil
            || window.clone != nil
            || window.newRepository != nil
            || window.nonRepositoryFolder != nil
            || window.isSwitcherPresented
            || window.aliasEditing != nil
            || window.removalCandidate != nil
    }

    @ViewBuilder
    private var modals: some View {
        // 凭据弹窗优先：git 正在等它。
        if let prompt = window.credentials.prompt(for: window.id) {
            CredentialPromptModal(prompt: prompt) { response in
                window.credentials.resolve(prompt, with: response)
            }
            .id(prompt.id)
        } else if let quit = window.quitConfirmation {
            AppKitConfirmModal(
                title: quit.title,
                message: quit.message,
                confirmTitle: String(localized: "退出"),
                width: 440,
                onCancel: { window.quitGuard?.cancelQuit() },
                onConfirm: { window.quitGuard?.confirmQuit() }
            )
            .id(quit.id)
        } else if let prompt = window.identityPrompt {
            // 身份弹窗排在仓库级弹窗之前：提交 / 新建仓库正等着它。
            GitIdentitySheet(prompt: prompt)
                .id(prompt.id)
        } else if let cleanups = window.hub?.cleanups, let cleanup = cleanups.request(forWindow: window.id) {
            // 外部 agent 推来的清理（`ugitctl cleanup apply`）：用户勾选确认后才删。
            CleanupReviewSheet(center: cleanups, request: cleanup)
                .id(cleanup.id)
        } else if let repository = window.repository, let reviews = window.hub?.reviews,
                  let review = reviews.pending(forRepository: repository.root.path) {
            // 外部 agent 推来的提交审阅（`ugitctl review`）：用户确认后才提交。
            ReviewSheet(reviews: reviews, request: review, draft: repository.changes.draft)
                .id(review.id)
        } else if let repository = window.repository, let alert = repository.alert {
            RepositoryAlertModal(alert: alert, onDismiss: { repository.alert = nil }, onRecover: { recovery in
                if case .removeLockFile(let path) = recovery { repository.removeLockFile(path) }
            })
        } else if let repository = window.repository, let confirmation = repository.confirmation {
            AppKitConfirmModal(
                id: confirmation.id,
                title: confirmation.title,
                message: confirmation.message,
                confirmTitle: confirmation.confirmTitle,
                width: 420,
                onCancel: { repository.confirmation = nil },
                onConfirm: {
                    repository.confirmation = nil
                    confirmation.action()
                }
            )
        } else if let repository = window.repository, let dialog = repository.branchDialog {
            BranchDialogView(repository: repository, dialog: dialog)
                .id(dialog.id)
        } else if let repository = window.repository, let dialog = repository.dialog {
            RepositoryDialogView(window: window, repository: repository, dialog: dialog)
                .id(dialog.id)
        } else if let clone = window.clone {
            CloneSheet(window: window, model: clone)
        } else if let newRepository = window.newRepository {
            NewRepositorySheet(window: window, model: newRepository)
        } else if let folder = window.nonRepositoryFolder {
            AppKitConfirmModal(
                title: String(localized: "「\(folder.lastPathComponent)」不是 Git 仓库"),
                message: String(localized: "\(RepositoryListItem.abbreviatingHome(folder.path)) 还不是 Git 仓库。可以直接在此文件夹中创建仓库（git init），其中已有的文件会一并放入首个提交。"),
                confirmTitle: String(localized: "在这里创建仓库"),
                width: 440,
                onCancel: { window.nonRepositoryFolder = nil },
                onConfirm: { window.presentNewRepository(inPlace: folder) }
            )
        } else if window.isSwitcherPresented {
            RepositorySwitcher(window: window)
                .transition(.opacity)
        } else if let item = window.aliasEditing {
            AliasEditor(item: item, onCancel: { window.aliasEditing = nil }, onSave: { window.rename(item, to: $0) })
        } else if let item = window.removalCandidate {
            AppKitConfirmModal(
                title: String(localized: "从列表移除「\(item.title)」？"),
                message: String(localized: "仅从 uGit 的仓库列表中移除，不会删除磁盘上的 \(item.displayPath)。"),
                confirmTitle: String(localized: "移除"),
                onCancel: { window.removalCandidate = nil },
                onConfirm: { window.confirmRemoval() }
            )
        }
    }
}

/// 不显示任何东西：仓库开着时让托管模型盯着 PR 的 CI（开了通知才真的查，M6）。
private struct HostingWatch: View {
    let repository: RepositoryModel
    /// 可选：部分界面测试不注入托管服务。
    @Environment(HostingServices.self) private var hosting: HostingServices?

    var body: some View {
        if let model = hosting?.model(for: repository) {
            Color.clear
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
                .task(id: model.syncKey) {
                    await model.syncTarget()
                    await model.watchChecks()
                }
        }
    }
}

/// 卡片四角之外的区域（偶奇填充：整块矩形减去圆角矩形）。
private struct CardCornerCaps: Shape {
    let radius: CGFloat

    nonisolated func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addRoundedRect(in: rect, cornerSize: CGSize(width: radius, height: radius), style: .continuous)
        return path
    }
}

/// 重命名（别名）弹层。
private struct AliasEditor: View {
    let item: RepositoryListItem
    let onCancel: () -> Void
    let onSave: (String) -> Void

    var body: some View {
        AppKitModal(id: item.id, width: 400, onDismiss: onCancel) {
            let field = UDTextFieldView(placeholder: item.name, text: item.alias ?? "")
            let save = { [weak field] in onSave(field?.text ?? "") }
            field.onSubmit = save
            field.focus()
            let saveButton = UDButtonView(String(localized: "保存"), onPress: save)
            saveButton.keyEquivalent = "\r"
            return UDDialogStack(
                title: String(localized: "重命名仓库"),
                rows: [UDLabel(String(localized: "别名只影响 uGit 里的显示，不会改动磁盘上的目录。留空则显示目录名「\(item.name)」。"),
                               style: .note, color: UDNSColor.text2), field],
                footer: UDDialogStack.footer(buttons: [UDButtonView(String(localized: "取消"), style: .secondary, onPress: onCancel), saveButton])
            )
        }
    }
}

/// 没有打开仓库时卡里显示的内容：空状态，或已有仓库的分组列表。
private final class WelcomeView: NSView {
    private let library: RepositoryLibrary
    private var observation: UDObservation?

    init(window: WindowModel) {
        library = window.library
        super.init(frame: .zero)
        let library = library
        let title = UDLabel(style: .section)
        title.alignment = .center
        let actions = UDDialogStack.row([
            UDButtonView(String(localized: "添加仓库…"), systemImage: "plus") { window.presentAddPanel() },
            UDButtonView(String(localized: "扫描工作区…"), style: .secondary, systemImage: "magnifyingglass") { window.presentScanPanel() },
            UDButtonView(String(localized: "克隆仓库…"), style: .secondary, systemImage: "square.and.arrow.down") { window.presentClone() },
            UDButtonView(String(localized: "新建仓库…"), style: .secondary, systemImage: "folder.badge.plus") { window.presentNewRepository() },
        ], spacing: UD.Space.sm)
        let list = BorderBoxView(HostedListView(height: 420, WelcomeRepositories(window: window)), inset: UD.Space.xs)
        let column = NSStackView(views: [UDSymbolView("arrow.triangle.branch", size: 34, weight: .light, color: UDNSColor.text3), title, actions, list])
        column.orientation = .vertical
        column.alignment = .centerX
        column.spacing = UD.Space.xl
        column.translatesAutoresizingMaskIntoConstraints = false
        addSubview(column)
        NSLayoutConstraint.activate([
            column.centerXAnchor.constraint(equalTo: centerXAnchor), column.centerYAnchor.constraint(equalTo: centerYAnchor),
            column.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: UD.Space.xxxl),
            column.topAnchor.constraint(greaterThanOrEqualTo: topAnchor, constant: UD.Space.xxxl),
            // 按钮行和仓库列表左右对齐；换语言后按钮变宽，列表跟着变。
            list.widthAnchor.constraint(equalTo: actions.widthAnchor),
        ])
        observation = UDObservation {
            title.text = library.items.isEmpty ? String(localized: "添加本地 Git 仓库开始使用") : String(localized: "选择仓库")
            list.isHidden = library.items.isEmpty
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil, !library.items.isEmpty { library.indicators.refreshStale() }
    }
}

private struct WelcomeRepositories: View {
    let window: WindowModel

    var body: some View {
        RepositoryLibraryList(
            groups: window.library.groups,
            currentPath: nil,
            onOpen: { window.open(path: $0.path) },
            onRename: { window.aliasEditing = $0 },
            onReveal: { window.reveal($0) },
            onRemove: { window.removalCandidate = $0 },
            external: .window(window),
            indicators: window.library.indicators,
            inset: UD.Space.xs
        )
    }
}
