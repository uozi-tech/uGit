import Foundation
import HostingKit
import Observation
import os

/// Issue 页的列表：进行中 / 已关闭两类，各自分页读（滚到底接下一页）；按标签 / 负责人 / 作者 / 关键字筛选；
/// 选中的 Issue；仓库的标签、可指派的人、里程碑（选择器与筛选用）。
///
/// 归 `RepositoryHostingModel` 所有（`issues`），托管位置变了（换 remote / 账号）由它调 `reset()`。
/// 选中的那份 Issue 单独拿着（`selectedIssue`）：切筛选、刷新列表时详情栏不跟着丢；关闭 / 重新打开后它挪到另一类，
/// 选中期间仍留在当前列表里显示（`keepsSelectedInList`），能看到结果、能再点回去。
@Observable
final class IssuesModel {
    typealias Filter = HostingIssue.State

    private static let logger = Logger(subsystem: "com.uozi.uGit", category: "hosting")
    static let pageSize = 30

    @ObservationIgnored weak var host: RepositoryHostingModel? {
        didSet { detail.thread.host = host }
    }

    var filter: Filter = .open {
        didSet { if filter != oldValue { load() } }
    }

    /// 列表的范围：全部 / 指派给我 / 我创建的。
    enum Scope: CaseIterable {
        case all, assignedToMe, createdByMe

        var title: String {
            switch self {
            case .all: String(localized: "全部")
            case .assignedToMe: String(localized: "指派给我")
            case .createdByMe: String(localized: "我创建的")
            }
        }
    }

    /// 只看带这个标签的（nil 不限）。改筛选条件就清掉两类列表、重读当前这类。
    var labelFilter: String? {
        didSet { if labelFilter != oldValue { queryChanged() } }
    }
    var scope: Scope = .all {
        didSet { if scope != oldValue { queryChanged() } }
    }
    /// 关键字（视图去抖后写入）。
    var searchText = "" {
        didSet { if searchText != oldValue { queryChanged() } }
    }

    /// 仓库的标签、可指派的人、进行中的里程碑：第一次要用时读，托管位置变了才清。
    private(set) var labelOptions = HostingOptionList<HostingLabel>()
    private(set) var assigneeOptions = HostingOptionList<HostingUser>()
    private(set) var milestoneOptions = HostingOptionList<HostingMilestone>()

    private(set) var lists: [Filter: HostingPagedList<HostingIssue>] = [:]
    /// 第一页读失败时的一键修复（组织还没批准 uGit 等），按筛选。
    private(set) var listFixes: [Filter: HostingErrorFix] = [:]
    private(set) var selectedIssue: HostingIssue?
    /// 选中的那个刚关闭 / 重新打开、换了类：选中期间仍显示在当前列表的最前面。
    private var keepsSelectedInList = false
    /// 选中 Issue 的评论、回复、关闭 / 重新打开、编辑。
    let detail = IssueDetailModel()

    @ObservationIgnored private var tasks: [Filter: Task<Void, Never>] = [:]
    @ObservationIgnored private var optionTasks: [String: Task<Void, Never>] = [:]
    /// `reset()` 里清筛选条件时不触发重读。
    @ObservationIgnored private var isResetting = false

    init() {
        detail.list = self
    }

    /// 仓库在平台上关了 Issue 功能（以仓库详情的 `has_issues` 为准）。
    var isDisabled: Bool { host?.repositoryDetail?.hasIssues == false }

    func list(_ filter: Filter) -> HostingPagedList<HostingIssue> {
        lists[filter] ?? HostingPagedList()
    }

    /// 当前筛选的列表状态。
    var current: HostingPagedList<HostingIssue> { list(filter) }
    var currentFix: HostingErrorFix? { listFixes[filter] }

    /// 有标签 / 范围 / 关键字筛选。
    var isFiltered: Bool { labelFilter != nil || scope != .all || !searchText.trimmingCharacters(in: .whitespaces).isEmpty }

    /// 当前账号能不能改标签、负责人、里程碑（对仓库有推送 / 管理权限；不知道时允许，平台拒绝时按原话提示）。
    var canTriage: Bool { HostingEditPermission.canTriage(permissions: host?.repositoryDetail?.permissions) }

    func query(for filter: Filter) -> IssueListQuery {
        let login = host?.context?.account.login
        return IssueListQuery(
            state: filter,
            labels: labelFilter.map { [$0] } ?? [],
            assignee: scope == .assignedToMe ? login : nil,
            author: scope == .createdByMe ? login : nil,
            text: searchText
        )
    }

    /// 筛选条件变了：两类列表都作废，重读当前这类。选中的留着。
    private func queryChanged() {
        guard !isResetting else { return }
        for task in tasks.values { task.cancel() }
        tasks = [:]
        lists = [:]
        keepsSelectedInList = false
        load()
    }

    /// 清掉全部筛选条件。
    func clearFilters() {
        isResetting = true
        labelFilter = nil
        scope = .all
        searchText = ""
        isResetting = false
        queryChanged()
    }

    /// 当前列表显示的 Issue：刚换了类、还选中着的那个排在最前面。
    var listed: [HostingIssue] {
        let items = current.items
        guard keepsSelectedInList, let selected = selectedIssue,
              !items.contains(where: { $0.number == selected.number }) else { return items }
        return [selected] + items
    }

    /// 托管位置变了：全部清空。
    func reset() {
        for task in tasks.values { task.cancel() }
        tasks = [:]
        for task in optionTasks.values { task.cancel() }
        optionTasks = [:]
        lists = [:]
        listFixes = [:]
        selectedIssue = nil
        keepsSelectedInList = false
        isResetting = true
        labelFilter = nil
        scope = .all
        searchText = ""
        isResetting = false
        labelOptions = HostingOptionList()
        assigneeOptions = HostingOptionList()
        milestoneOptions = HostingOptionList()
        detail.reset()
    }

    // MARK: - 读列表

    /// 读当前筛选的第一页（读过的不重读，`force` 时重读）。
    func load(force: Bool = false) {
        let filter = filter
        guard let host, let context = host.context, force || (!current.loaded && !current.isLoading) else { return }
        tasks[filter]?.cancel()
        lists[filter, default: HostingPagedList()].beginFirstPage()
        listFixes[filter] = nil
        let query = query(for: filter)
        let client = host.services.client(for: context.account)
        tasks[filter] = Task { [weak self] in
            do {
                let page = try await client.issues(owner: context.owner, name: context.name, query: query, page: 1, limit: Self.pageSize)
                guard let self, !Task.isCancelled, self.host?.context == context else { return }
                Self.logger.notice("issues loaded: \(filter.rawValue, privacy: .public) \(page.issues.count)")
                self.lists[filter, default: HostingPagedList()].applyFirstPage(page.issues, hasMore: page.hasMore)
                self.refreshSelected(from: page.issues)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.host?.context == context else { return }
                self.lists[filter, default: HostingPagedList()].failFirstPage(HostingErrorPresentation.message(for: error, account: context.account))
                self.listFixes[filter] = self.host?.services.errorFix(for: error, account: context.account)
            }
        }
    }

    /// 接着读当前筛选的下一页（列表滚到底时）。同号的以新读到的为准。
    func loadMore() {
        let filter = filter
        guard let host, let context = host.context, current.canLoadMore else { return }
        let next = current.page + 1
        lists[filter, default: HostingPagedList()].beginNextPage()
        let query = query(for: filter)
        let client = host.services.client(for: context.account)
        tasks[filter] = Task { [weak self] in
            do {
                let page = try await client.issues(owner: context.owner, name: context.name, query: query, page: next, limit: Self.pageSize)
                guard let self, !Task.isCancelled, self.host?.context == context else { return }
                self.lists[filter, default: HostingPagedList()].applyNextPage(page.issues, hasMore: page.hasMore, id: \.number)
                self.refreshSelected(from: page.issues)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.host?.context == context else { return }
                self.lists[filter, default: HostingPagedList()].failNextPage(HostingErrorPresentation.message(for: error, account: context.account))
            }
        }
    }

    /// 重读当前筛选的列表（选中的那份跟着列表里的新版本换；讨论有自己的刷新按钮）。
    func refresh() {
        load(force: true)
    }

    /// 选中的那份在新读到的列表里有、且变了：换成新的。
    private func refreshSelected(from list: [HostingIssue]) {
        guard let selected = selectedIssue, let fresh = list.first(where: { $0.number == selected.number }),
              fresh != selected else { return }
        selectedIssue = fresh
    }

    // MARK: - 选中

    /// 选中一个 Issue 并读它的讨论。`isNew`：刚新建的，讨论一定是空的，不读。
    func select(_ issue: HostingIssue, isNew: Bool = false) {
        guard issue.number != selectedIssue?.number else { return }
        keepsSelectedInList = false
        selectedIssue = issue
        detail.show(issue.number, isNew: isNew, commentCount: issue.commentCount)
    }

    /// 用平台上刚读到的那份换掉同号的 Issue：两类列表里的那份都换；状态变了就挪到另一类的最前面
    /// （那一类还没读过就不放，第一次切过去时会读到）。选中的是它时详情一起换；换了类就留在当前列表里显示。
    /// 没变的不写（免得列表白白重画）。
    func replace(_ issue: HostingIssue) {
        let target = issue.state
        for filter in Array(lists.keys) {
            guard let index = lists[filter]?.items.firstIndex(where: { $0.number == issue.number }) else {
                if filter == target, lists[filter]?.loaded == true {
                    lists[filter]?.modifyItems { $0.insert(issue, at: 0) }
                }
                continue
            }
            if filter != target {
                lists[filter]?.modifyItems { $0.remove(at: index) }
            } else if lists[filter]?.items[index] != issue {
                lists[filter]?.modifyItems { $0[index] = issue }
            }
        }
        guard let selected = selectedIssue, selected.number == issue.number, selected != issue else { return }
        if selected.state != issue.state, target != filter { keepsSelectedInList = true }
        selectedIssue = issue
    }

    // MARK: - 新建

    /// 新建 Issue（可带标签、负责人、里程碑）：成功后放进进行中列表最前面、切到进行中并选中它。
    func createIssue(_ request: CreateIssueRequest) async throws {
        guard let host, let context = host.context else { throw HostingError.notFound }
        let client = host.services.client(for: context.account)
        let created = try await client.createIssue(owner: context.owner, name: context.name, request)
        guard host.context == context else { return }
        lists[.open, default: HostingPagedList()].modifyItems { items in
            items.removeAll { $0.number == created.number }
            items.insert(created, at: 0)
        }
        filter = .open
        select(created, isNew: true)
    }

    // MARK: - 标签 / 负责人 / 里程碑的候选

    /// 读仓库的标签（读过且没出错就不重读，`force` 时重读）。
    func loadLabels(force: Bool = false) {
        loadOptions(\.labelOptions, key: "labels", force: force) { client, owner, name in
            try await client.issueLabels(owner: owner, name: name)
        }
    }

    func loadAssignees(force: Bool = false) {
        loadOptions(\.assigneeOptions, key: "assignees", force: force) { client, owner, name in
            try await client.assigneeCandidates(owner: owner, name: name)
        }
    }

    func loadMilestones(force: Bool = false) {
        loadOptions(\.milestoneOptions, key: "milestones", force: force) { client, owner, name in
            try await client.milestones(owner: owner, name: name)
        }
    }

    private func loadOptions<Item>(
        _ keyPath: ReferenceWritableKeyPath<IssuesModel, HostingOptionList<Item>>,
        key: String,
        force: Bool,
        fetch: @escaping (any HostingClient, String, String) async throws -> [Item]
    ) {
        guard let host, let context = host.context else { return }
        let load = self[keyPath: keyPath].load
        if !force, load == .loaded || load == .loading { return }
        optionTasks[key]?.cancel()
        self[keyPath: keyPath].load = .loading
        let client = host.services.client(for: context.account)
        optionTasks[key] = Task { [weak self] in
            do {
                let items = try await fetch(client, context.owner, context.name)
                guard let self, !Task.isCancelled, self.host?.context == context else { return }
                self[keyPath: keyPath] = HostingOptionList(items: items, load: .loaded)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.host?.context == context else { return }
                self[keyPath: keyPath].load = .failed(HostingErrorPresentation.message(for: error))
            }
        }
    }

    /// 等这一轮读取结束（测试用）。
    func waitForLoad() async {
        for task in tasks.values { await task.value }
        for task in optionTasks.values { await task.value }
    }
}

/// 一组候选项（标签、可指派的人、里程碑）与它的读取状态。
struct HostingOptionList<Item> {
    var items: [Item] = []
    var load: HostingLoadState = .idle
}

extension HostingIssue.State {
    static let allCases: [HostingIssue.State] = [.open, .closed]

    var title: String {
        switch self {
        case .open: String(localized: "进行中")
        case .closed: String(localized: "已关闭")
        }
    }

    var symbol: String { self == .open ? "smallcircle.filled.circle" : "checkmark.circle" }
}

extension HostingIssue {
    /// 状态的图标与文字：已关闭按原因分（不计划 / 重复与已完成在 GitHub 上是两种图标）。
    var stateSymbol: String {
        switch (state, closeReason) {
        case (.closed, .notPlanned?), (.closed, .duplicate?): "slash.circle"
        default: state.symbol
        }
    }

    var stateTitle: String {
        switch (state, closeReason) {
        case (.closed, .notPlanned?): String(localized: "已关闭 · 不计划")
        case (.closed, .duplicate?): String(localized: "已关闭 · 重复")
        default: state.title
        }
    }

    /// 关了但不算完成（不计划、重复）：用灰色。
    var isClosedWithoutCompletion: Bool {
        state == .closed && (closeReason == .notPlanned || closeReason == .duplicate)
    }
}

/// 选中 Issue 的详情：对话与回复、正文勾选框、编辑（共用的 `thread`），以及关闭 / 重新打开。
/// 切换由 `IssuesModel.select` 直接调 `show`；Issue 本身由 `IssuesModel.selectedIssue` 拿着。
@Observable
final class IssueDetailModel {
    enum Action: Equatable {
        case closing
        case reopening
    }

    @ObservationIgnored weak var list: IssuesModel?

    /// 对话、回复草稿、勾选框写回、编辑标题正文：与 PR 共用。
    let thread = HostingThread(source: .issues)

    private(set) var action: Action?
    private(set) var actionError: String?
    /// 详情里能改的元数据。
    enum MetadataField: Equatable {
        case labels, assignees, milestone
    }

    /// 正在写回平台的那一项（一次只写一项）。
    private(set) var savingMetadata: MetadataField?
    /// 哪一项没改成、原因。
    private(set) var metadataError: (field: MetadataField, message: String)?

    init() {
        thread.current = { [weak self] in self?.list?.selectedIssue }
        thread.replace = { [weak self] in self?.list?.replace($0) }
        thread.onCommentPosted = { [weak self] in
            guard var issue = self?.list?.selectedIssue else { return }
            issue.commentCount += 1
            self?.list?.replace(issue)
        }
    }

    var host: RepositoryHostingModel? { list?.host }

    /// 换了 Issue（或没有选中）：只读讨论，Issue 本身用列表里那份（列表接口给的字段已经全了）。
    /// `commentCount`：列表给的评论数（为 0 时讨论区直接显示为空，后台核对）。
    func show(_ number: Int?, isNew: Bool = false, commentCount: Int? = nil) {
        guard number != thread.number else { return }
        thread.show(number, commentsKnownEmpty: isNew, commentCount: commentCount)
        actionError = nil
        metadataError = nil
    }

    func reset() {
        thread.reset()
        action = nil
        actionError = nil
        savingMetadata = nil
        metadataError = nil
    }

    // MARK: - 关闭 / 重新打开

    /// 关闭（`isOpen: false`，可带原因：GitHub 的「已完成 / 不计划」，Gitea 忽略）或重新打开。都能再改回来，不另弹确认。
    func setOpen(_ issue: HostingIssue, isOpen: Bool, reason: HostingIssue.CloseReason? = nil) async {
        guard let host, let context = host.context, action == nil else { return }
        let client = host.services.client(for: context.account)
        action = isOpen ? .reopening : .closing
        actionError = nil
        defer { action = nil }
        do {
            let updated = try await client.updateIssue(owner: context.owner, name: context.name, number: issue.number,
                                                       UpdateIssueRequest(isOpen: isOpen, closeReason: isOpen ? nil : reason))
            guard host.context == context else { return }
            list?.replace(updated)
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context, thread.number == issue.number else { return }
            actionError = HostingErrorPresentation.message(for: error)
        }
    }

    func dismissActionError() {
        actionError = nil
    }

    // MARK: - 标签 / 负责人 / 里程碑

    /// 打勾 / 取消一个标签（按名字认，大小写不敏感）。
    func toggleLabel(_ label: HostingLabel, on issue: HostingIssue) async {
        var labels = issue.labels
        if let index = labels.firstIndex(where: { $0.name.caseInsensitiveCompare(label.name) == .orderedSame }) {
            labels.remove(at: index)
        } else {
            labels.append(label)
        }
        await saveMetadata(.labels, issue, UpdateIssueRequest(labels: labels))
    }

    /// 加上 / 去掉一位负责人。
    func toggleAssignee(_ user: HostingUser, on issue: HostingIssue) async {
        var logins = issue.assignees.map(\.login)
        if let index = logins.firstIndex(where: { $0.caseInsensitiveCompare(user.login) == .orderedSame }) {
            logins.remove(at: index)
        } else {
            logins.append(user.login)
        }
        await saveMetadata(.assignees, issue, UpdateIssueRequest(assignees: logins))
    }

    /// 换里程碑；nil 清掉。和现在一样就不发。
    func setMilestone(_ milestone: HostingMilestone?, on issue: HostingIssue) async {
        guard milestone?.id != issue.milestone?.id else { return }
        await saveMetadata(.milestone, issue, UpdateIssueRequest(milestone: milestone.map { .set($0.id) } ?? .clear))
    }

    func dismissMetadataError() {
        metadataError = nil
    }

    /// 某一项没改成的原因（详情里那一行下面显示）。
    func metadataError(for field: MetadataField) -> String? {
        metadataError?.field == field ? metadataError?.message : nil
    }

    /// 一次只写一项：写回中再点不发（面板里的行此时变灰）。成功后用平台返回的那份替换列表里的。
    private func saveMetadata(_ field: MetadataField, _ issue: HostingIssue, _ request: UpdateIssueRequest) async {
        guard let host, let context = host.context, savingMetadata == nil else { return }
        let client = host.services.client(for: context.account)
        savingMetadata = field
        metadataError = nil
        defer { savingMetadata = nil }
        do {
            let updated = try await client.updateIssue(owner: context.owner, name: context.name, number: issue.number, request)
            guard host.context == context else { return }
            list?.replace(updated)
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context, thread.number == issue.number else { return }
            metadataError = (field, HostingErrorPresentation.message(for: error))
        }
    }
}

extension HostingThreadSource<HostingIssue> {
    static var issues: Self {
        Self(
            fetch: { client, owner, name, number in try await client.issue(owner: owner, name: name, number: number) },
            update: { client, owner, name, number, title, body in
                try await client.updateIssue(owner: owner, name: name, number: number, UpdateIssueRequest(title: title, body: body))
            },
            comments: { client, owner, name, number in try await client.issueComments(owner: owner, name: name, number: number) }
        )
    }
}
