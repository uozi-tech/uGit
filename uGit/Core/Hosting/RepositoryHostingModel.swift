import Foundation
import GitKit
import HostingKit
import Observation
import os

/// 一个打开仓库的托管状态：对应的托管仓库与账号、PR 列表、CI 状态、PR 检出 / 创建、发布。
///
/// 由 `HostingServices.model(for:)` 按 `RepositoryModel` 取得。视图用
/// `.task(id: model.syncKey) { await model.syncTarget() }` 在 remote 或账号变化时重新解析。
@Observable
final class RepositoryHostingModel {
    struct Context: Equatable {
        var target: HostedRepositoryTarget
        var account: HostingAccount
        var owner: String { target.owner }
        var name: String { target.name }
        var endpoint: HostingEndpoint { account.endpoint }
        var platform: HostingPlatform { account.platform }
    }

    enum Resolution: Equatable {
        /// 仓库还在首次读取。
        case loading
        /// 没有 remote：可以发布。
        case noRemote
        /// 有 remote，但都不是可识别的托管地址（本地路径、GitLab 子组等）。
        case unsupportedRemote
        /// 没有对应平台的账号。
        case signInRequired(host: String)
        /// 正在探测哪个账号能访问。
        case resolving
        /// 同主机上的账号都访问不了这个仓库。
        case noAccess(host: String)
        case ready(Context)

        /// 日志用（不能直接 `String(describing:)`：账号里有 token）。
        var logDescription: String {
            switch self {
            case .loading: "loading"
            case .noRemote: "noRemote"
            case .unsupportedRemote: "unsupportedRemote"
            case .signInRequired(let host): "signInRequired \(host)"
            case .resolving: "resolving"
            case .noAccess(let host): "noAccess \(host)"
            case .ready(let context): "ready \(context.platform.rawValue) \(context.owner)/\(context.name) via \(context.account.identifier) remote \(context.target.remoteName)"
            }
        }
    }

    enum OperationState: Equatable {
        case idle
        case running(String)
        case succeeded(String)
        case failed(String)
    }

    private static let logger = Logger(subsystem: "com.uozi.uGit", category: "hosting")

    @ObservationIgnored weak var repository: RepositoryModel?
    @ObservationIgnored unowned let services: HostingServices

    private(set) var resolution: Resolution = .loading
    /// 仓库详情（网页地址、默认分支），就绪后取一次。
    private(set) var repositoryDetail: HostingRepository?
    let statuses = CommitStatusStore()

    /// 进行中（open）的 PR。标题栏分支下拉、助手、命令行、通知都读它。
    private(set) var pullRequests: [HostingPullRequest] = []
    /// 刚在详情栏合并 / 关闭的那个 PR：已经不在 open 列表里，选中着它时详情栏和 PR 页的列表还显示它（能看到结果、
    /// 能重新打开），选了别的就不再显示。
    private(set) var finishedPullRequest: HostingPullRequest?
    private(set) var pullRequestsLoaded = false

    /// PR 页列表看哪一类：进行中（默认）/ 已合并 / 已关闭。后两类各自分页，第一次切过去才读。
    enum PullRequestListFilter: String, CaseIterable, Identifiable {
        case open, merged, closed
        var id: String { rawValue }
        var title: String {
            switch self {
            case .open: String(localized: "进行中")
            case .merged: String(localized: "已合并")
            case .closed: String(localized: "已关闭")
            }
        }
        /// 已结束的两类对应的状态；进行中为 nil。
        var endedState: EndedPullRequestState? {
            switch self {
            case .open: nil
            case .merged: .merged
            case .closed: .closed
            }
        }
    }

    var pullRequestFilter: PullRequestListFilter = .open {
        didSet { if let state = pullRequestFilter.endedState { loadEndedPullRequests(state) } }
    }
    /// 一类已结束的 PR：按更新时间倒序，按页读（与 Issue 列表共用 `HostingPagedList`）。
    struct EndedPullRequests {
        var list = HostingPagedList<HostingPullRequest>()
        /// 下一页的游标（平台给的，原样传回）。
        var nextCursor: String?
        /// 第一页读失败时的一键修复。
        var fix: HostingErrorFix?
    }
    /// 已合并、已关闭各读各的：混在一起读再筛，合并占多数的仓库要翻很多页才凑得出一屏已关闭的。
    private var ended: [EndedPullRequestState: EndedPullRequests] = [:]
    @ObservationIgnored private var endedTasks: [EndedPullRequestState: Task<Void, Never>] = [:]
    private(set) var isLoadingPullRequests = false
    private(set) var pullRequestError: String?
    /// 读进行中的 PR 失败时的一键修复（组织还没批准 uGit 等）；已结束的在 `EndedPullRequests.fix`。
    private(set) var pullRequestFix: HostingErrorFix?
    var selectedPullRequestNumber: Int?
    /// 选中 PR 的对话、回复、合并 / 关闭（详情栏用）。
    let pullRequestDetail = PullRequestDetailModel()
    /// 选中 PR 的「提交」「改动文件」页签（本地 git 读，缺提交时取 `refs/pull/<N>/head`）。
    let pullRequestChanges = PullRequestChangesModel()
    /// Issue 页：列表、选中的 Issue 与它的详情。
    let issues = IssuesModel()
    /// 检出 / 创建 / 发布这类一次性操作的状态（PR 页顶部提示条）。
    private(set) var operation: OperationState = .idle

    @ObservationIgnored private var resolvedKey: String?
    @ObservationIgnored private var resolveTask: Task<Void, Never>?
    @ObservationIgnored private var pullRequestTask: Task<Void, Never>?

    init(repository: RepositoryModel, services: HostingServices) {
        self.repository = repository
        self.services = services
        pullRequestDetail.host = self
        issues.host = self
        statuses.onStateChange = { [weak self] sha, old, new in self?.checkStateChanged(sha: sha, old: old, new: new) }
        // 「在 GitHub / Gitea 查看」：历史 / 图谱 / 分支菜单经 `RepositoryModel.webLinks` 读到这里。
        repository.webLinksProvider = { [weak self] in self?.webLinks }
    }

    var context: Context? {
        if case .ready(let context) = resolution { return context }
        return nil
    }

    /// remote 或账号（含 token 有无）变化时改变。
    var syncKey: String {
        guard let repository else { return "" }
        let loaded = repository.lastRefreshedAt != nil ? "1" : "0"
        let remotes = repository.remotes.map { "\($0.name)=\($0.url)" }.joined(separator: ";")
        let accounts = services.accounts.accounts.map { "\($0.identifier):\($0.token.isEmpty ? 0 : 1)" }.joined(separator: ";")
        return "\(loaded)|\(remotes)|\(accounts)"
    }

    // MARK: - 解析托管位置

    func syncTarget() async {
        let key = syncKey
        guard key != resolvedKey, let repository else { return }
        resolvedKey = key
        resolveTask?.cancel()

        guard repository.lastRefreshedAt != nil else {
            apply(.loading)
            return
        }
        guard !repository.remotes.isEmpty else {
            apply(.noRemote)
            return
        }
        guard let target = HostedRepositoryResolver.resolve(remotes: repository.remotes, accounts: services.accounts.accounts) else {
            apply(.unsupportedRemote)
            return
        }
        switch target.match {
        case .account(let account):
            apply(.ready(Context(target: target, account: account)))
        case .none:
            apply(.signInRequired(host: target.hostLabel))
        case .candidates(let candidates):
            apply(.resolving)
            let services = services
            let task = Task { [weak self] in
                var found: HostingAccount?
                for candidate in candidates {
                    if (try? await services.client(for: candidate).repository(owner: target.owner, name: target.name)) != nil {
                        found = candidate
                        break
                    }
                }
                guard let self, !Task.isCancelled, self.resolvedKey == key else { return }
                if let found {
                    self.apply(.ready(Context(target: target, account: found)))
                } else {
                    self.apply(.noAccess(host: target.hostLabel))
                }
            }
            resolveTask = task
            await task.value
        }
    }

    private func apply(_ resolution: Resolution) {
        guard resolution != self.resolution else { return }
        let previousContext = context
        self.resolution = resolution
        Self.logger.notice("hosting resolution: \(resolution.logDescription, privacy: .public)")
        guard context != previousContext else { return }
        pullRequestTask?.cancel()
        pullRequests = []
        pullRequestsLoaded = false
        pullRequestError = nil
        pullRequestFix = nil
        isLoadingPullRequests = false
        endedTasks.values.forEach { $0.cancel() }
        endedTasks = [:]
        ended = [:]
        selectedPullRequestNumber = nil
        finishedPullRequest = nil
        pullRequestDetail.reset()
        pullRequestChanges.reset()
        issues.reset()
        repositoryDetail = nil
        if let context {
            let client = services.client(for: context.account)
            let owner = context.owner, name = context.name
            statuses.reset(
                fetch: { shas in await client.commitStatuses(owner: owner, name: name, refs: shas) },
                details: { sha in try await client.commitStatus(owner: owner, name: name, ref: sha) }
            )
            Task { [weak self] in
                let detail = try? await client.repository(owner: owner, name: name)
                guard let self, self.context == context else { return }
                self.repositoryDetail = detail
            }
        } else {
            statuses.reset(fetch: nil)
        }
    }

    /// 仓库网页地址：优先 API 详情，否则按 remote 推。
    var repositoryWebURL: URL? {
        guard let context else { return nil }
        return repositoryDetail?.htmlURL
            ?? PullRequestWebLinks.repositoryURL(endpoint: context.endpoint, owner: context.owner, name: context.name)
    }

    var defaultBranch: String { repositoryDetail?.defaultBranch ?? "main" }

    /// 仓库 / 分支 / 提交的网页地址。解析到账号时用它的平台与仓库地址；还没解析到（没登录、正在探测）时
    /// 按 remote 推（只认 github.com 与已登录的主机）。没有 remote 或认不出的主机为 nil：菜单项隐藏。
    var webLinks: HostingWebLinks? {
        if let context, let url = repositoryWebURL {
            return HostingWebLinks(platform: context.platform, repositoryURL: url, remoteName: context.target.remoteName)
        }
        guard let repository else { return nil }
        return HostingWebLinks.resolve(remotes: repository.remotes, accounts: services.accounts.accounts)
    }

    // MARK: - PR 列表

    func loadPullRequests(force: Bool = false) {
        guard let context, force || (!pullRequestsLoaded && !isLoadingPullRequests) else { return }
        pullRequestTask?.cancel()
        isLoadingPullRequests = true
        let client = services.client(for: context.account)
        pullRequestTask = Task { [weak self] in
            do {
                let list = try await client.openPullRequests(owner: context.owner, name: context.name)
                guard let self, !Task.isCancelled, self.context == context else { return }
                Self.logger.notice("pull requests loaded: \(list.count)")
                self.applyPullRequests(list)
                self.statuses.request(list.map(\.head.sha))
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.context == context else { return }
                self.pullRequestError = HostingErrorPresentation.message(for: error, account: context.account)
                self.pullRequestFix = self.services.errorFix(for: error, account: context.account)
                self.pullRequestsLoaded = true
                self.isLoadingPullRequests = false
            }
        }
    }

    /// 换上新读到的 open PR 列表（按更新时间倒序）；选中的 PR 不在了就清掉（刚合并 / 关闭、还选中着的那个除外）。
    func applyPullRequests(_ list: [HostingPullRequest]) {
        // 列表接口不一定带「能否合并」（GitHub 只在单个 PR 的接口里给）：head 没变就先沿用已知的，免得合并区闪一下。
        let known = Dictionary(pullRequests.map { ($0.number, $0) }, uniquingKeysWith: { first, _ in first })
        pullRequests = Self.newestFirst(list.map { pullRequest in
            guard let old = known[pullRequest.number] else { return pullRequest }
            var copy = pullRequest
            if copy.mergeability == nil, old.head.sha == copy.head.sha { copy.mergeability = old.mergeability }
            // 详情栏开着的那个：列表给的评审人没筛过（Gitea），先沿用筛过的，下面重读详情时再换。
            if copy.number == pullRequestDetail.number, copy.requestedReviewersMayIncludeReviewed, !old.requestedReviewersMayIncludeReviewed {
                copy.requestedReviewers = old.requestedReviewers
                copy.requestedReviewersMayIncludeReviewed = false
            }
            return copy
        })
        pullRequestError = nil
        pullRequestFix = nil
        pullRequestsLoaded = true
        isLoadingPullRequests = false
        let selected = selectedPullRequestNumber
        if let finished = finishedPullRequest, finished.number != selected || list.contains(where: { $0.number == finished.number }) {
            finishedPullRequest = nil
        }
        if let selected, !list.contains(where: { $0.number == selected }), finishedPullRequest?.number != selected,
           endedPullRequest(selected) == nil {
            selectedPullRequestNumber = nil
        }
        // 详情栏开着的那个 PR：「能否合并」跟着列表一起刷新。
        if let number = selectedPullRequestNumber, pullRequestDetail.number == number {
            pullRequestDetail.refreshDetail()
        }
    }

    private static func newestFirst(_ list: [HostingPullRequest]) -> [HostingPullRequest] {
        list.sorted { ($0.updatedAt ?? .distantPast) > ($1.updatedAt ?? .distantPast) }
    }

    func endedPullRequests(_ state: EndedPullRequestState) -> EndedPullRequests {
        ended[state] ?? EndedPullRequests()
    }

    private func endedPullRequest(_ number: Int) -> HostingPullRequest? {
        for state in EndedPullRequestState.allCases {
            if let match = ended[state]?.list.items.first(where: { $0.number == number }) { return match }
        }
        return nil
    }

    /// 读某一类已结束的 PR 的第一页；往后由列表滚到底调 `loadMoreEndedPullRequests` 一页页接上。
    func loadEndedPullRequests(_ state: EndedPullRequestState, force: Bool = false) {
        let current = endedPullRequests(state).list
        guard let context, force || (!current.loaded && !current.isLoading) else { return }
        endedTasks[state]?.cancel()
        ended[state, default: .init()].list.beginFirstPage()
        ended[state]?.fix = nil
        let client = services.client(for: context.account)
        endedTasks[state] = Task { [weak self] in
            do {
                let page = try await client.endedPullRequests(owner: context.owner, name: context.name, state: state, after: nil)
                guard let self, !Task.isCancelled, self.context == context else { return }
                self.ended[state]?.nextCursor = page.nextCursor
                self.ended[state]?.list.applyFirstPage(Self.newestFirst(page.pullRequests), hasMore: page.nextCursor != nil)
                self.requestStatuses(page.pullRequests)
                self.refreshDetailIfReviewersUnfiltered()
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled, self.context == context else { return }
                self.ended[state]?.list.failFirstPage(HostingErrorPresentation.message(for: error, account: context.account))
                self.ended[state]?.fix = self.services.errorFix(for: error, account: context.account)
            }
        }
    }

    /// 接着读下一页（列表滚到底时；已读的页里一条都没有时也由列表底部接着触发）。同号的以新读到的为准；
    /// 首页在读、没有下一页时不动。
    func loadMoreEndedPullRequests(_ state: EndedPullRequestState) {
        let current = endedPullRequests(state)
        guard let context, current.list.canLoadMore, let cursor = current.nextCursor else { return }
        ended[state]?.list.beginNextPage()
        let client = services.client(for: context.account)
        endedTasks[state] = Task { [weak self] in
            do {
                let page = try await client.endedPullRequests(owner: context.owner, name: context.name, state: state, after: cursor)
                guard let self, !Task.isCancelled, self.context == context else { return }
                self.ended[state]?.nextCursor = page.nextCursor
                self.ended[state]?.list.applyNextPage(page.pullRequests, hasMore: page.nextCursor != nil, id: \.number)
                self.ended[state]?.list.modifyItems { $0 = Self.newestFirst($0) }
                self.requestStatuses(page.pullRequests)
                self.refreshDetailIfReviewersUnfiltered()
            } catch is CancellationError {
                return
            } catch {
                guard let self, !Task.isCancelled, self.context == context else { return }
                self.ended[state]?.list.failNextPage(HostingErrorPresentation.message(for: error, account: context.account))
            }
        }
    }

    /// 详情栏开着的那个被列表里的换掉了：评审人没筛过（Gitea），重读一次详情。
    private func refreshDetailIfReviewersUnfiltered() {
        guard let selected = selectedPullRequest, selected.number == pullRequestDetail.number,
              selected.requestedReviewersMayIncludeReviewed else { return }
        pullRequestDetail.refreshDetail()
    }

    /// 空页不查：`request` 会顶掉还在排队的那些。
    private func requestStatuses(_ list: [HostingPullRequest]) {
        guard !list.isEmpty else { return }
        statuses.request(list.map(\.head.sha))
    }

    /// 刷新当前筛选下的列表。
    func refreshListedPullRequests() {
        loadPullRequests(force: true)
        if let state = pullRequestFilter.endedState { loadEndedPullRequests(state, force: true) }
    }

    /// 当前筛选对应的已结束列表；看进行中时为 nil。
    private var listedEnded: EndedPullRequests? {
        pullRequestFilter.endedState.map(endedPullRequests)
    }

    var isLoadingListedPullRequests: Bool {
        listedEnded?.list.isLoading ?? isLoadingPullRequests
    }

    var listedPullRequestsLoaded: Bool {
        listedEnded?.list.loaded ?? pullRequestsLoaded
    }

    var listedPullRequestError: String? {
        listedEnded.map(\.list.error) ?? pullRequestError
    }

    var listedPullRequestFix: HostingErrorFix? {
        listedEnded.map(\.fix) ?? pullRequestFix
    }

    /// 当前筛选还有没有下一页（进行中一次读全，没有）。一条都没读到但还有下一页时，不能当成「真的没有」。
    var listedPullRequestsHaveMore: Bool {
        listedEnded?.list.hasMore ?? false
    }

    /// PR 页列表显示的 PR：按筛选。进行中 = open 的，加上选中着的那个刚合并 / 关闭的；
    /// 已合并 / 已关闭 = 各自读到的（刚在详情栏合并 / 关闭的那个也算进去）。
    var listedPullRequests: [HostingPullRequest] {
        guard let state = pullRequestFilter.endedState else { return openListed }
        // 读到之后在别处重新打开又合并的，详情刷新会把它换成新状态：不再属于这一类。
        let list = endedPullRequests(state).list.items.filter { $0.state == state.pullRequestState }
        guard let finished = finishedPullRequest, finished.state == state.pullRequestState,
              !list.contains(where: { $0.number == finished.number }) else { return list }
        return Self.newestFirst(list + [finished])
    }

    private var openListed: [HostingPullRequest] {
        guard let finished = finishedPullRequest, finished.number == selectedPullRequestNumber,
              !pullRequests.contains(where: { $0.number == finished.number }) else { return pullRequests }
        return Self.newestFirst(pullRequests + [finished])
    }

    var selectedPullRequest: HostingPullRequest? {
        guard let number = selectedPullRequestNumber else { return nil }
        return pullRequests.first { $0.number == number }
            ?? (finishedPullRequest?.number == number ? finishedPullRequest : nil)
            ?? endedPullRequest(number)
    }

    /// 用平台上刚读到的那份换掉同号的 PR（详情里的「能否合并」、合并 / 关闭 / 重新打开后的状态）。
    /// 不再是 open 的挪进 `finishedPullRequest`，重新打开的挪回列表；本来就没在显示的不管。
    func replacePullRequest(_ pullRequest: HostingPullRequest) {
        // 已结束列表里的那份也换掉（重新打开的从里面拿走）。
        for state in EndedPullRequestState.allCases {
            guard let index = ended[state]?.list.items.firstIndex(where: { $0.number == pullRequest.number }) else { continue }
            if pullRequest.state == .open {
                ended[state]?.list.modifyItems { $0.remove(at: index) }
                if !pullRequests.contains(where: { $0.number == pullRequest.number }) {
                    pullRequests = Self.newestFirst(pullRequests + [pullRequest])
                }
                return
            }
            ended[state]?.list.modifyItems { $0[index] = pullRequest }
        }
        if let index = pullRequests.firstIndex(where: { $0.number == pullRequest.number }) {
            guard pullRequests[index] != pullRequest else { return }
            guard pullRequest.state == .open else {
                pullRequests.remove(at: index)
                finishedPullRequest = pullRequest
                return
            }
            let headChanged = pullRequests[index].head.sha != pullRequest.head.sha
            pullRequests[index] = pullRequest
            if headChanged { statuses.prioritize(pullRequest.head.sha) }
        } else if finishedPullRequest?.number == pullRequest.number {
            if pullRequest.state == .open {
                finishedPullRequest = nil
                pullRequests = Self.newestFirst(pullRequests + [pullRequest])
            } else {
                finishedPullRequest = pullRequest
            }
        }
    }

    // MARK: - 检出 PR

    func checkout(_ pullRequest: HostingPullRequest) async {
        guard let repository, let context, !isOperationRunning else { return }
        let locals = Set(repository.branches.filter { !$0.isRemote }.map(\.name))
        let plan = PullRequestCheckoutPlan.make(
            pullRequest: pullRequest,
            remote: context.target.remoteName,
            localBranches: locals,
            currentBranch: repository.status?.branch.branchName
        )
        operation = .running(String(localized: "正在检出 #\(pullRequest.number)…"))
        do {
            for step in plan.steps {
                if let fetch = PullRequestCheckoutPlan.fetchStep(step) {
                    // 网络步骤走 M2 的统一入口：askpass → 账号凭据（有账号时跳过用户的 credential helper）。
                    let client = repository.client, root = repository.root
                    try await repository.withCredentials(remoteURLs: [context.target.remoteURL]) { options in
                        try await client.fetch(remote: fetch.remote, refspecs: fetch.refspecs, options: options, in: root)
                    }
                } else {
                    try await Self.run(step, in: repository.root, runner: repository.client.runner)
                }
            }
            operation = .succeeded(String(localized: "已检出 #\(pullRequest.number) 到分支 \(plan.localBranch)"))
        } catch {
            operation = .failed(String(localized: "检出 #\(pullRequest.number) 失败：\(GitErrorPresentation.message(for: error))"))
        }
        repository.refreshNow()
    }

    // MARK: - 创建 PR

    /// 待填进「新建 PR」表单的草稿（助手 `draft_pull_request` 写入；PR 页看到就打开表单，表单读走后清空）。
    struct PullRequestDraft: Equatable {
        var id = UUID()
        var base: String
        var title: String
        var body: String
    }

    var pullRequestDraft: PullRequestDraft?

    /// 「分支 ▸ 创建 PR…」（⌥⌘R）发来的请求：PR 页看到就走与「新建 PR」按钮相同的流程，读走后清空。
    private(set) var createPullRequestRequest: UUID?

    func requestCreatePullRequest() {
        createPullRequestRequest = UUID()
    }

    func consumeCreatePullRequestRequest() -> Bool {
        guard createPullRequestRequest != nil else { return false }
        createPullRequestRequest = nil
        return true
    }

    /// 应用内创建（Gitea 用；GitHub 走 `webCompareURL`）。成功后刷新列表并选中新 PR。
    func createPullRequest(base: String, head: String, title: String, body: String) async throws -> HostingPullRequest {
        guard let context else { throw HostingError.notFound }
        let client = services.client(for: context.account)
        let created = try await client.createPullRequest(
            owner: context.owner,
            name: context.name,
            CreatePullRequestRequest(base: base, head: head, title: title, body: body)
        )
        operation = .succeeded(String(localized: "已创建 #\(created.number)：\(created.title)"))
        selectedPullRequestNumber = created.number
        loadPullRequests(force: true)
        return created
    }

    /// GitHub 网页上新建 PR 的地址。
    func webCompareURL(base: String, head: String) -> URL? {
        repositoryWebURL.flatMap { PullRequestWebLinks.compareURL(repositoryHTMLURL: $0, base: base, head: head) }
    }

    // MARK: - 发布

    /// 发布本地仓库：在平台上新建仓库 → `git remote add origin <https 地址>` → 有提交时 `git push -u origin <当前分支>`。
    func publish(account: HostingAccount, request: CreateRepositoryRequest) async throws -> HostingRepository {
        guard let repository else { throw CancellationError() }
        let created = try await services.client(for: account).createRepository(request)
        guard let cloneURL = created.cloneURL?.absoluteString else {
            throw HostingError.decoding("created repository has no clone URL")
        }
        let git = repository.client, root = repository.root
        defer { repository.refreshNow() }
        do {
            try await Self.run(["remote", "add", "origin", cloneURL], in: root, runner: git.runner)
            if repository.status?.branch.oid != nil, let branch = repository.status?.branch.branchName {
                // 刚加的 origin 还没刷新进 `repository.remotes`，显式给地址。凭据经 askpass → 账号。
                try await repository.withCredentials(remoteURLs: [cloneURL]) { options in
                    try await git.push(remote: "origin", localBranch: branch, setUpstream: true, options: options, in: root)
                }
            }
        } catch {
            // 平台上的仓库已经建好：发布面板会因为有了 remote 而消失，结果放到 PR 页的提示条里。
            operation = .failed(String(localized: "已在托管平台上新建 \(created.fullName)，但添加远端或推送失败：\(GitErrorPresentation.message(for: error))"))
            throw error
        }
        operation = .succeeded(String(localized: "已发布到 \(created.fullName)"))
        return created
    }

    // MARK: - CI 通知（M6）

    /// 打开着的 PR 的检查从「进行中」变成失败 / 通过时发通知（第一次查到的结论不通知，免得一打开就刷屏）。
    func checkStateChanged(sha: String, old: CommitCheckState?, new: CommitCheckState) {
        guard old == .pending, new != .pending, let repository, let notifier = services.notifier,
              let pullRequest = pullRequests.first(where: { $0.head.sha == sha }) else { return }
        let title = new == .failure
            ? String(localized: "PR #\(pullRequest.number) 的检查失败")
            : String(localized: "PR #\(pullRequest.number) 的检查已通过")
        notifier.post(UGitNotification(
            kind: .checks,
            title: title,
            body: "\(repository.name)：\(pullRequest.title)",
            repositoryPath: repository.root.path,
            pullRequestNumber: pullRequest.number,
            identifier: "checks:\(repository.root.path):\(pullRequest.number)"
        ))
    }

    /// 窗口开着时盯着 PR 的 CI：开了通知才做。PR 列表 5 分钟重读一次；没有结论或进行中的 PR 头提交排进查询
    /// （缓存没过期的不会真的发请求，见 `CommitStatusCachePolicy`）。
    func watchChecks(interval: Duration = .seconds(60), listInterval: TimeInterval = 5 * 60) async {
        var listLoadedAt: Date?
        while !Task.isCancelled {
            if let notifier = services.notifier, notifier.isEnabled(.checks), context != nil {
                if !pullRequestsLoaded || listLoadedAt.map({ Date().timeIntervalSince($0) > listInterval }) ?? true {
                    loadPullRequests(force: pullRequestsLoaded)
                    listLoadedAt = Date()
                }
                for pullRequest in pullRequests {
                    let state = statuses.state(for: pullRequest.head.sha)
                    if state == nil || state == .pending { statuses.prioritize(pullRequest.head.sha) }
                }
            }
            try? await Task.sleep(for: interval)
        }
    }

    // MARK: - 辅助

    var isOperationRunning: Bool {
        if case .running = operation { return true }
        return false
    }

    func dismissOperation() {
        if !isOperationRunning { operation = .idle }
    }

    func reportOperation(_ state: OperationState) {
        operation = state
    }

    /// 本地步骤（`remote add`、`checkout`、`merge --ff-only`），不需要凭据。
    @concurrent
    private static func run(_ arguments: [String], in directory: URL, runner: GitRunner) async throws {
        var options = GitRunOptions()
        options.timeout = .seconds(300)
        _ = try await runner.run(arguments, in: directory, options: options)
    }
}
