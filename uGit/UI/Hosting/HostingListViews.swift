import AppKit
import HostingKit
import SwiftUI
import UAppKitBridge
import UDesignKit

/// PR 页与 Issue 页共用的列表侧组件：托管位置解析的几种状态、空状态、列表头、行的次要信息、「加载更多」。

/// 托管位置还没就绪时的各种状态（读取中、认不出平台、没登录、没权限）；就绪后交给 `ready`。
/// `noRemote` 各页自己给（PR 页是发布面板，Issue 页是一句说明）。
struct HostingResolutionGate<NoRemote: View, Ready: View>: View {
    let model: RepositoryHostingModel
    /// 「…功能不可用」里的功能名（「PR 与 CI」「Issue」）。
    let feature: String
    /// 「这里会显示该仓库的…」里的条目名（「PR」「Issue」）。
    let items: String
    @ViewBuilder let noRemote: () -> NoRemote
    @ViewBuilder let ready: (RepositoryHostingModel.Context) -> Ready

    var body: some View {
        switch model.resolution {
        case .loading, .resolving:
            ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
        case .noRemote:
            noRemote()
        case .unsupportedRemote:
            HostingEmptyState(
                symbol: "questionmark.folder",
                title: String(localized: "无法识别仓库的托管平台"),
                message: String(localized: "远端地址不是 GitHub / Gitea 仓库（例如本地路径），\(feature) 功能不可用。")
            )
        case .signInRequired(let host):
            HostingEmptyState(
                symbol: "person.crop.circle.badge.questionmark",
                title: String(localized: "还没有登录 \(host) 的账号"),
                message: String(localized: "在「设置 › 账号」中登录 GitHub 或 Gitea 后，这里会显示该仓库的 \(items)。"),
                showsSettingsLink: true
            )
        case .noAccess(let host):
            HostingEmptyState(
                symbol: "lock",
                title: String(localized: "已登录的账号都无法访问该仓库"),
                message: String(localized: "\(host) 上的账号没有该仓库的权限，或仓库已被删除。"),
                showsSettingsLink: true
            )
        case .ready(let context):
            ready(context)
        }
    }
}

/// 托管页（PR / Issue / 克隆选择器）的空状态：图标、标题、说明，可带「在设置中登录」。
struct HostingEmptyState: View {
    let symbol: String
    let title: String
    let message: String
    var showsSettingsLink = false
    @Environment(\.openSettings) private var openSettings

    var body: some View {
        AppKitPane {
            let detail = UDLabel(message, style: UDTextStyle(size: 12.5, line: 18), color: UDNSColor.text2)
            detail.alignment = .center
            return PlaceholderView(symbol: symbol, title: title, titleStyle: .section, titleColor: UDNSColor.text, extras: [detail],
                                   button: showsSettingsLink ? UDButtonView(String(localized: "在设置中登录"), style: .link) {
                                       // 直接落到「账号」页签（设置窗口已开着时也会切过去）。
                                       UserDefaults.standard.set(SettingsRoot.Tab.accounts.rawValue, forKey: SettingsRoot.tabKey)
                                       openSettings()
                                   } : nil)
        }
        .id("\(symbol)|\(title)|\(message)")
    }
}

// MARK: - 列表

/// PR / Issue 的列表栏：标题行（`owner/name`、刷新、新建）、筛选、下面的列表或一句话。
///
/// 三种状态由 `show(…)` 给：还没读到、空或失败、有数据。
final class HostingListColumnView: NSView {
    enum State {
        case loading
        case empty(String)
        case failed(String, fix: HostingErrorFix?)
        case list
    }

    private let column: ListColumnView
    private let refresh: UDRefreshButtonView

    init(title: String, context: RepositoryHostingModel.Context, createHelp: String, blocks: [NSView], onRefresh: @escaping () -> Void, onCreate: @escaping () -> Void) {
        let path = UDLabel("\(context.owner)/\(context.name)", style: .metric, color: UDNSColor.text3, lines: 1, truncation: .byTruncatingMiddle, yieldsWidth: true)
        path.toolTip = path.text
        refresh = UDRefreshButtonView(side: 24, accessibilityName: String(localized: "刷新"), onPress: onRefresh)
        refresh.toolTip = String(localized: "刷新")
        let create = UDIconButtonView(systemImage: "plus", side: 24, accessibilityName: createHelp, onPress: onCreate)
        create.toolTip = createHelp
        column = ListColumnView(header: [UDLabel(title, style: .emphasis, lines: 1), path, UDDialogStack.spacer(), refresh, create], blocks: blocks)
        super.init(frame: .zero)
        pin(column)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ state: State, isRefreshing: Bool, list: @autoclosure () -> some View) {
        refresh.isRefreshing = isRefreshing
        switch state {
        case .loading:
            column.show("loading") { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
        case .empty(let text):
            column.show(["empty", text]) { PlaceholderView(symbol: "tray", title: text) }
        case .failed(let message, let fix):
            column.show(["failed", message, fix?.title ?? ""]) {
                PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: message, titleColor: UDNSColor.danger,
                                button: fix.map(Self.fixButton))
            }
        case .list:
            column.showList(list())
        }
    }

    /// 托管错误旁的一键修复：在浏览器里打开 `fix.url`（悬停显示地址）。
    private static func fixButton(_ fix: HostingErrorFix) -> UDButtonView {
        let button = UDButtonView(fix.title, style: .secondary, systemImage: "arrow.up.right.square", height: 28) { NSWorkspace.shared.open(fix.url) }
        button.toolTip = fix.url.absoluteString
        button.setAccessibilityIdentifier("hosting-error-fix")
        return button
    }
}

/// 检出 / 创建 / 发布的结果提示条：图标 + 文字（可选中）+ 关闭。没有要提示的不占位置。
final class HostingOperationBannerView: NSView {
    private let spinner = NSProgressIndicator()
    private let label = UDLabel(style: UDTextStyle(size: 11.5, line: 18), yieldsWidth: true)
    private var observation: UDObservation?

    init(model: RepositoryHostingModel) {
        super.init(frame: .zero)
        spinner.style = .spinning
        spinner.controlSize = .mini
        label.isSelectable = true
        label.setContentHuggingPriority(.init(1), for: .horizontal)
        let done = UDSymbolView("checkmark.circle.fill", size: 11, color: UDNSColor.success)
        let failed = UDSymbolView("exclamationmark.triangle.fill", size: 11, color: UDNSColor.danger)
        let close = UDIconButtonView(systemImage: "xmark", side: 18, accessibilityName: String(localized: "关闭")) { model.dismissOperation() }
        close.toolTip = String(localized: "关闭")
        let row = UDDialogStack.row([spinner, done, failed, label, close], spacing: UD.Space.xs)
        // 折成多行时图标和关闭钮留在第一行；图标比一行字矮，各自往下让到首行中间。
        row.alignment = .top
        for icon in [spinner, done, failed] as [NSView] { icon.heightAnchor.constraint(equalToConstant: 18).isActive = true }
        pin(row, vertical: UD.Space.xs + 1, horizontal: UD.Space.sm)
        observation = UDObservation { [weak self] in
            guard let self else { return }
            let operation = model.operation
            spinner.isHidden = true
            done.isHidden = true
            failed.isHidden = true
            isHidden = false
            close.isHidden = model.isOperationRunning
            label.color = UDNSColor.text2
            switch operation {
            case .idle: isHidden = true
            case .running(let text):
                label.text = text
                spinner.isHidden = false
            case .succeeded(let text):
                label.text = text
                label.color = UDNSColor.success
                done.isHidden = false
            case .failed(let text):
                label.text = text
                failed.isHidden = false
            }
            if spinner.isHidden { spinner.stopAnimation(nil) } else { spinner.startAnimation(nil) }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UD.Radius.sm, yRadius: UD.Radius.sm).stroke()
    }
}

/// 行的次要信息「作者 · 相对时间」（PR、Issue、标题栏分支下拉共用）。
enum HostingRowMeta {
    static func text(author: HostingUser?, updatedAt: Date?, createdAt: Date?) -> String {
        let login = author?.login ?? ""
        guard let date = updatedAt ?? createdAt else { return login }
        return "\(login) · \(UFormat.relative(date))"
    }

    static func text(_ pullRequest: HostingPullRequest) -> String {
        text(author: pullRequest.author, updatedAt: pullRequest.updatedAt, createdAt: pullRequest.createdAt)
    }

    static func text(_ issue: HostingIssue) -> String {
        text(author: issue.author, updatedAt: issue.updatedAt, createdAt: issue.createdAt)
    }
}

/// 分页列表的底部：滚到这里就接着读下一页（页号变了、行还在可视区里就再读，一页里没有可显示的条目时也会继续往下翻）；
/// 失败显示原因和「重试」。
final class HostingLoadMoreRow: NSView {
    private let page: @MainActor @Sendable () -> Int
    private let loadMore: () -> Void
    private let spinner: ListSpinnerView
    private let errorLabel = UDLabel(style: .label, color: UDNSColor.danger, lines: 2, yieldsWidth: true)
    private let errorRow: NSStackView
    private var observations: [UDObservation] = []

    /// - Parameters:
    ///   - loadingLabel: 读取中的无障碍说明（「正在加载更多 PR」）。
    ///   - page: 已读到第几页（变了就再触发一次）。
    init(loadingLabel: String, page: @escaping @MainActor @Sendable () -> Int, error: @escaping () -> String?, loadMore: @escaping () -> Void) {
        self.page = page
        self.loadMore = loadMore
        spinner = ListSpinnerView(size: .small, label: loadingLabel)
        errorRow = UDDialogStack.row([errorLabel, UDButtonView(String(localized: "重试"), style: .ghost, height: 24, onPress: loadMore)], spacing: UD.Space.sm)
        super.init(frame: .zero)
        pin(spinner)
        errorRow.translatesAutoresizingMaskIntoConstraints = false
        addSubview(errorRow)
        NSLayoutConstraint.activate([
            errorRow.leadingAnchor.constraint(equalTo: leadingAnchor, constant: UD.Space.md), errorRow.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -UD.Space.md),
            errorRow.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        observations = [UDObservation { [weak self] in
            let message = error()
            self?.errorLabel.text = message ?? ""
            self?.errorRow.isHidden = message == nil
            self?.spinner.isHidden = message != nil
        }]
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 滚进来才读；滚出去就不再跟着页号走。
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        observations = Array(observations.prefix(1))
        guard window != nil else { return }
        var last: Int?
        observations.append(UDObservation(reading: page, apply: { [weak self] page in
            guard page != last else { return }
            last = page
            // 正在给列表建行，读下一页会改列表：放到下一轮。
            DispatchQueue.main.async { if self?.window != nil { self?.loadMore() } }
        }))
    }
}
