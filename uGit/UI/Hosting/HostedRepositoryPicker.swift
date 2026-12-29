import AppKit
import HostingKit
import SwiftUI
import UDesignKit

/// 托管仓库选择器（独立视图，给克隆页的 GitHub / Gitea 页签用）：选账号 → 过滤 → 点选仓库。
///
/// - GitHub（含 Enterprise）：`/user/repos`，包含自己、协作与所在组织的仓库；
/// - Gitea：`repos/search?uid=<当前用户>&private=true` 分页（HostingKit 的 `GiteaClient`）。
/// 按 owner 分组，自己的仓库在最前（「我的仓库」），其余是组织 / 协作。选中后回调 `onSelect`，
/// 克隆本身由调用方执行。
final class HostedRepositoryPicker: NSView {
    enum Scope: Equatable {
        /// GitHub.com 与 GitHub Enterprise。
        case gitHub
        case gitea
        case all

        func includes(_ platform: HostingPlatform) -> Bool {
            switch self {
            case .gitHub: platform != .gitea
            case .gitea: platform == .gitea
            case .all: true
            }
        }
    }

    private let hosting: HostingServices
    private let scope: Scope
    private let onSelect: (HostedRepositorySelection) -> Void
    private let accountID = DialogState<String?>(nil)
    private let query = DialogState("")
    private let highlighted: DialogState<String?>
    private var loadedAccount: String?
    private var observation: UDObservation?

    private var accounts: [HostingAccount] { hosting.accounts.usableAccounts.filter { scope.includes($0.platform) } }
    private var account: HostingAccount? { accounts.first { $0.identifier == accountID.value } ?? accounts.first }

    init(scope: Scope, hosting: HostingServices, selectedFullName: String? = nil, onSelect: @escaping (HostedRepositorySelection) -> Void) {
        self.scope = scope
        self.hosting = hosting
        self.onSelect = onSelect
        highlighted = DialogState(selectedFullName)
        super.init(frame: .zero)
        let accountPicker = UDPickerView(selection: "", options: [], menuWidth: 280, height: 32, accessibilityName: String(localized: "账号")) { [accountID] in accountID.value = $0 }
        let search = UDSearchFieldView(placeholder: String(localized: "过滤仓库"), showsHotkeyChip: false) { [query] in query.value = $0 }
        search.setContentHuggingPriority(.init(1), for: .horizontal)
        search.focus()
        let refresh = UDRefreshButtonView(side: 28, accessibilityName: String(localized: "重新加载")) { [weak self] in self?.reload(force: true) }
        refresh.toolTip = String(localized: "重新加载")
        let bar = UDDialogStack.row([accountPicker, search, refresh], spacing: UD.Space.sm)
        let list = ListColumnView(header: [], blocks: []), well = BorderBoxView(list, inset: 1)
        well.setContentHuggingPriority(.init(1), for: .vertical)
        // 吸顶标题的底铺满整行，按外框的圆角裁掉四角。
        list.wantsLayer = true
        list.layer?.cornerRadius = UD.Radius.md - 1
        list.layer?.masksToBounds = true
        // 没有账号时整块是去登录的入口。
        let signIn = HostedListView(height: 260, HostingEmptyState(
            symbol: "person.crop.circle.badge.plus", title: scope == .gitea ? String(localized: "还没有登录 Gitea") : String(localized: "还没有登录 GitHub"),
            message: String(localized: "在「设置 › 账号」中登录后，这里会列出你能访问的仓库。"), showsSettingsLink: true))
        pin(UDDialogStack.group([signIn, bar, well], spacing: UD.Space.sm))
        // 弹窗放不下时先压矮列表。
        let height = heightAnchor.constraint(equalToConstant: 300)
        height.priority = .init(480)
        NSLayoutConstraint.activate([height, heightAnchor.constraint(greaterThanOrEqualToConstant: 140)])

        observation = UDObservation { [weak self] in
            guard let self else { return }
            let accounts = accounts, account = account, repositories = hosting.repositoryList
            signIn.isHidden = account != nil
            bar.isHidden = account == nil
            well.isHidden = account == nil
            accountPicker.isHidden = accounts.count < 2
            accountPicker.options = accounts.map { ($0.identifier, "\($0.login) · \($0.endpoint.webHost)") }
            accountPicker.selection = account?.identifier ?? ""
            refresh.isRefreshing = repositories.isLoading
            if account?.identifier != loadedAccount {
                loadedAccount = account?.identifier
                // 换账号就重新读；不在观察的这一轮里改被观察的状态。
                DispatchQueue.main.async { [weak self] in self?.reload(force: false) }
            }
            let isEmpty = repositories.repositories.isEmpty
            if let error = repositories.errorMessage, isEmpty {
                list.show(["failed", error]) { PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: error, titleColor: UDNSColor.danger) }
            } else if isEmpty, repositories.isLoading {
                list.show("loading") { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
            } else if groups().isEmpty {
                let text = query.value.isEmpty ? String(localized: "该账号下没有仓库") : String(localized: "没有匹配的仓库")
                list.show(["empty", text]) { PlaceholderView(symbol: "tray", title: text) }
            } else {
                list.showList(HostedRepositoryRows(list: repositories, highlighted: highlighted, groups: { [weak self] in self?.groups() ?? [] },
                                                   onChoose: { [weak self] in self?.choose($0) }))
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func groups() -> [HostedRepositoryGroup] {
        HostedRepositoryFilter.groups(hosting.repositoryList.repositories, login: account?.login ?? "", query: query.value)
    }

    private func reload(force: Bool) {
        guard let account else { return }
        hosting.repositoryList.load(account: account, client: hosting.client(for: account), force: force)
    }

    private func choose(_ repository: HostingRepository) {
        guard let account else { return }
        highlighted.value = repository.fullName
        let cloneURL = repository.cloneURL
            ?? PullRequestWebLinks.repositoryURL(endpoint: account.endpoint, owner: repository.owner.login, name: repository.name)
                .appendingPathExtension("git")
        onSelect(HostedRepositorySelection(repository: repository, account: account, cloneURL: cloneURL, sshURL: repository.sshURL))
    }
}

private struct HostedRepositoryRows: View {
    let list: HostedRepositoryListModel
    let highlighted: DialogState<String?>
    let groups: () -> [HostedRepositoryGroup]
    let onChoose: (HostingRepository) -> Void

    var body: some View {
        NativeList(
            sections: sections(groups()),
            metrics: Self.metrics,
            row: { row, _ in self.row(row.repository) },
            onClick: { row, _ in onChoose(row.repository) },
            accessibilityLabel: String(localized: "仓库列表")
        )
    }

    /// 按 `owner/name` 认的一行。
    private struct Row: Identifiable, Equatable {
        let repository: HostingRepository
        var id: String { repository.fullName }
    }

    private static let metrics = NativeListMetrics(rowHeight: 28, inset: UD.Space.xxs, bottomPadding: UD.Space.xxs, cornerRadius: 5, pinsHeaders: true)

    private func sections(_ groups: [HostedRepositoryGroup]) -> [NativeListSection<Row>] {
        var sections = groups.map { group in
            let title = group.isOwn ? String(localized: "我的仓库") : group.title
            return NativeListSection(
                header: .init(height: 26, view: { ListCaptionHeader(title) }, token: title,
                              pinnedFill: UDNSColor.overlay),
                rows: group.repositories.map(Row.init))
        }
        if list.isLoading {
            sections.append(NativeListSection(header: .init(height: 30, view: { ListSpinnerView() }), rows: []))
        }
        return sections
    }

    private static let nameFont = DrawFont.system(12.5)
    private static let noteFont = DrawFont.system(10.5)
    private static let dateFont = DrawFont.system(11)

    private func row(_ repository: HostingRepository) -> NativeRow {
        let selected = highlighted.value == repository.fullName
        let archived = repository.isArchived ? String(localized: "已归档") : nil
        let date = repository.pushedAt.map { UFormat.relative($0) }
        var items: [NativeRow.Item] = [
            .symbol(.init(name: repository.isPrivate ? "lock" : (repository.isFork ? "tuningfork" : "book.closed"), size: 11,
                          color: NativeRowInk.text3, width: 14)),
            .text(.init(string: repository.fullName, font: Self.nameFont, color: NativeRowInk.text, truncation: .byTruncatingMiddle)),
        ]
        if let archived { items.append(.text(.init(string: archived, font: Self.noteFont, color: NativeRowInk.text3, priority: 1))) }
        items.append(.spacer(min: 0))
        if let date { items.append(.text(.init(string: date, font: Self.dateFont, color: NativeRowInk.text3, priority: 1))) }
        return NativeRow(items: items, spacing: UD.Space.sm, isSelected: selected, accessibility: .init(
            label: [repository.fullName, archived, date].compactMap { $0 }.joined(separator: "，"), isSelected: selected))
    }
}
