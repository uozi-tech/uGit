import Foundation
import HostingKit
import Observation

/// 合并按钮现在为什么不能点、还差哪些条件。纯判断：PR、合并条件（`PullRequestMergeRequirements`，GitHub / Gitea
/// 已对齐成一份）、head 提交的 CI 结论、当前账号的推送权限。
///
/// 有合并条件时按条件判（必需的检查、审查、能否合并进受保护分支），不必需的检查没过只提醒、不拦；
/// 还没读到合并条件（旧版平台、读失败）时退回只看平台的「能否合并」和整体 CI 结论，宁可多拦。
nonisolated enum PullRequestMergeGate {
    enum Blocker: Equatable, Sendable {
        case merged
        case closed
        case noPermission
        /// Gitea `user_can_merge == false`：受保护分支只允许名单里的人合并。
        case cannotMergeIntoBranch(String)
        case draft
        case conflicts
        /// 还差批准。`required` 读不到（GitHub）时为 nil。
        case reviewRequired(approvals: Int, required: Int?)
        /// 有人请求修改，平台据此拦着。
        case changesRequested([String])
        /// 分支保护的条件没满足、又说不出是哪条（GitHub `blocked`）。
        case protection
        case behind
        /// 平台还在算能不能合并，或合并条件还在读。
        case computing
        case checksFailed
        case checksPending
    }

    /// 合并区逐条列出的条件。
    struct Condition: Equatable, Sendable {
        enum Status: Equatable, Sendable {
            case met
            case pending
            case failed
            /// 没满足但不拦合并（不必需的检查没过、Gitea 上的请求修改）。
            case warning
        }

        enum Kind: Equatable, Sendable {
            case reviews
            case checks
            case conflicts
            case permission
        }

        var kind: Kind
        var status: Status
        var title: String
        var detail: String?
    }

    struct Verdict: Equatable, Sendable {
        /// 拦着合并的原因，按「先处理哪个」排；空即可以合并。
        var blockers: [Blocker]
        var conditions: [Condition]
        /// 可以开自动合并：剩下的都是平台能等的（审查、检查、分支保护），还没开、平台也没说不行。
        var canEnableAutoMerge: Bool

        var blocker: Blocker? { blockers.first }
    }

    /// 没有拦着的理由时为 nil。`checks` 是 head 提交的 CI 结论（没有 CI 或还没查到为 nil），
    /// `canPush` 是当前账号对仓库的推送权限（不知道为 nil，按能推处理，交给平台拒绝）。
    static func blocker(pullRequest: HostingPullRequest, requirements: PullRequestMergeRequirements? = nil,
                        checks: CommitCheckState?, canPush: Bool?) -> Blocker? {
        evaluate(pullRequest: pullRequest, requirements: requirements, checks: checks, canPush: canPush).blocker
    }

    static func evaluate(pullRequest: HostingPullRequest, requirements: PullRequestMergeRequirements?,
                         checks: CommitCheckState?, canPush: Bool?) -> Verdict {
        switch pullRequest.state {
        case .merged: return Verdict(blockers: [.merged], conditions: [], canEnableAutoMerge: false)
        case .closed: return Verdict(blockers: [.closed], conditions: [], canEnableAutoMerge: false)
        case .open: break
        }
        let base = pullRequest.base.ref
        var blockers: [Blocker] = []
        var conditions: [Condition] = []

        // 权限
        if canPush == false {
            blockers.append(.noPermission)
            conditions.append(Condition(kind: .permission, status: .failed, title: Blocker.noPermission.message))
        } else if requirements?.viewerCanMerge == false {
            blockers.append(.cannotMergeIntoBranch(base))
            conditions.append(Condition(kind: .permission, status: .failed, title: Blocker.cannotMergeIntoBranch(base).message))
        }
        if pullRequest.isDraft || pullRequest.mergeability == .draft { blockers.append(.draft) }

        // 冲突 / 落后
        switch pullRequest.mergeability {
        case .conflicting:
            blockers.append(.conflicts)
            conditions.append(Condition(kind: .conflicts, status: .failed, title: String(localized: "与 \(base) 有冲突"),
                                        detail: String(localized: "在本地合并或变基解决冲突后推送")))
        case .behind:
            blockers.append(.behind)
            conditions.append(Condition(kind: .conflicts, status: .failed, title: String(localized: "落后于 \(base)"),
                                        detail: String(localized: "分支保护要求先把 \(base) 合并进来")))
        case .unknown:
            blockers.append(.computing)
        case .mergeable, .unstable, .blocked:
            conditions.append(Condition(kind: .conflicts, status: .met, title: String(localized: "与 \(base) 没有冲突")))
        case .draft, nil:
            break
        }

        if let requirements {
            evaluateRequirements(requirements, pullRequest: pullRequest, checks: checks, blockers: &blockers, conditions: &conditions)
        } else {
            // 不知道合并条件：只能看平台的总判断和整体 CI。
            if pullRequest.mergeability == .blocked { blockers.append(.protection) }
            switch checks {
            case .failure: blockers.append(.checksFailed)
            case .pending: blockers.append(.checksPending)
            case .success: break
            // 平台说「有检查没过」，但这边还没查到是哪种：先按进行中拦住。
            case nil: if pullRequest.mergeability == .unstable { blockers.append(.checksPending) }
            }
        }

        // 条件按「审查 → 检查 → 冲突 → 权限」排，同 GitHub 网页。
        let order: [Condition.Kind] = [.reviews, .checks, .conflicts, .permission]
        conditions.sort { order.firstIndex(of: $0.kind)! < order.firstIndex(of: $1.kind)! }
        let waitable: Set<BlockerGroup> = [.reviews, .checks, .protection]
        let canAutoMerge = !blockers.isEmpty
            && blockers.allSatisfy { waitable.contains($0.group) }
            && requirements?.autoMerge == nil
            && requirements?.viewerCanEnableAutoMerge != false
            && requirements != nil
        return Verdict(blockers: blockers.sorted { $0.rank < $1.rank }, conditions: conditions, canEnableAutoMerge: canAutoMerge)
    }

    private static func evaluateRequirements(
        _ requirements: PullRequestMergeRequirements,
        pullRequest: HostingPullRequest,
        checks: CommitCheckState?,
        blockers: inout [Blocker],
        conditions: inout [Condition]
    ) {
        // 审查
        let approvals = requirements.approvals.count
        let approvers = requirements.approvals.map(\.login)
        let objectors = requirements.changesRequestedBy.map(\.login)
        switch requirements.reviewDecision {
        case .reviewRequired:
            blockers.append(.reviewRequired(approvals: approvals, required: requirements.requiredApprovals))
            let title = requirements.requiredApprovals.map { String(localized: "需要 \($0) 个批准，已有 \(approvals) 个") }
                ?? String(localized: "需要审查批准")
            conditions.append(Condition(kind: .reviews, status: .failed, title: title, detail: reviewDetail(approvers, objectors)))
        case .changesRequested:
            blockers.append(.changesRequested(objectors))
            conditions.append(Condition(kind: .reviews, status: .failed, title: Blocker.changesRequested(objectors).message,
                                        detail: String(localized: "对方重新审查批准后才能合并")))
        case .approved:
            let title = requirements.requiredApprovals.map { String(localized: "已获得 \(approvals)/\($0) 个批准") }
                ?? String(localized: "审查已通过")
            conditions.append(Condition(kind: .reviews, status: .met, title: title, detail: reviewDetail(approvers, objectors)))
        case nil:
            if !objectors.isEmpty {
                conditions.append(Condition(kind: .reviews, status: .warning,
                                            title: String(localized: "\(objectors.formatted(.list(type: .and))) 请求修改"),
                                            detail: String(localized: "目标分支不要求审查，不拦合并")))
            } else if !approvers.isEmpty {
                conditions.append(Condition(kind: .reviews, status: .met,
                                            title: String(localized: "\(approvers.formatted(.list(type: .and))) 已批准")))
            }
        }

        // 检查：有必需的检查时只看它们；没有时整体没过只提醒。
        if let state = requirements.requiredChecksState {
            let failed = requirements.requiredChecks.filter { $0.state == .failure }.map(\.name)
            let waiting = requirements.requiredChecks.filter { $0.state == nil || $0.state == .pending }.map(\.name)
            switch state {
            case .failure:
                blockers.append(.checksFailed)
                conditions.append(Condition(kind: .checks, status: .failed,
                                            title: String(localized: "必需的检查未通过"), detail: failed.formatted(.list(type: .and))))
            case .pending:
                blockers.append(.checksPending)
                conditions.append(Condition(kind: .checks, status: .pending,
                                            title: String(localized: "必需的检查还没完成"), detail: waiting.formatted(.list(type: .and))))
            case .success:
                conditions.append(Condition(kind: .checks, status: .met, title: String(localized: "必需的检查都已通过")))
            }
        } else {
            switch checks {
            case .failure:
                conditions.append(Condition(kind: .checks, status: .warning, title: String(localized: "有检查未通过"),
                                            detail: String(localized: "都不是必需的检查，不拦合并")))
            case .pending:
                conditions.append(Condition(kind: .checks, status: .warning, title: String(localized: "有检查还在进行"),
                                            detail: String(localized: "都不是必需的检查，不拦合并")))
            case .success:
                conditions.append(Condition(kind: .checks, status: .met, title: String(localized: "检查都已通过")))
            case nil:
                break
            }
        }

        // GitHub 说被分支保护挡着、上面又没找出具体原因（规则集里的其它要求、签名提交等）：笼统地说。
        if pullRequest.mergeability == .blocked, !blockers.contains(where: { [.reviews, .checks, .permission].contains($0.group) }) {
            blockers.append(.protection)
        }
    }

    private static func reviewDetail(_ approvers: [String], _ objectors: [String]) -> String? {
        var parts: [String] = []
        if !approvers.isEmpty { parts.append(String(localized: "\(approvers.formatted(.list(type: .and))) 已批准")) }
        if !objectors.isEmpty { parts.append(String(localized: "\(objectors.formatted(.list(type: .and))) 请求修改")) }
        return parts.isEmpty ? nil : parts.joined(separator: "；")
    }

    enum BlockerGroup: Hashable {
        case state, permission, conflicts, reviews, checks, protection, computing
    }
}

nonisolated extension PullRequestMergeGate.Blocker {
    var group: PullRequestMergeGate.BlockerGroup {
        switch self {
        case .merged, .closed, .draft: .state
        case .noPermission, .cannotMergeIntoBranch: .permission
        case .conflicts, .behind: .conflicts
        case .reviewRequired, .changesRequested: .reviews
        case .checksFailed, .checksPending: .checks
        case .protection: .protection
        case .computing: .computing
        }
    }

    /// 先处理哪个：状态 > 权限 > 冲突 > 还在算 > 审查 > 检查 > 笼统的分支保护。
    var rank: Int {
        switch group {
        case .state: 0
        case .permission: 1
        case .conflicts: 2
        case .computing: 3
        case .reviews: 4
        case .checks: 5
        case .protection: 6
        }
    }

    /// 合并区里显示的原因。
    var message: String {
        switch self {
        case .merged: String(localized: "已合并")
        case .closed: String(localized: "已关闭，未合并")
        case .noPermission: String(localized: "当前账号没有该仓库的推送权限，无法合并")
        case .cannotMergeIntoBranch(let branch): String(localized: "当前账号不在 \(branch) 的合并名单里，无法合并")
        case .draft: String(localized: "草稿 PR，标记为可审查后才能合并")
        case .conflicts: String(localized: "与目标分支有冲突，需先解决冲突")
        case .reviewRequired(let approvals, let required?):
            String(localized: "需要 \(required) 个审查批准，已有 \(approvals) 个")
        case .reviewRequired:
            String(localized: "需要审查批准后才能合并")
        case .changesRequested(let logins) where !logins.isEmpty:
            String(localized: "\(logins.formatted(.list(type: .and))) 请求修改")
        case .changesRequested:
            String(localized: "有审查人请求修改")
        case .protection: String(localized: "未满足分支保护条件（需审查通过，或必需的检查未通过）")
        case .behind: String(localized: "落后于目标分支，需先更新分支")
        case .computing: String(localized: "正在检查能否合并…")
        case .checksFailed: String(localized: "有检查未通过，修复后才能合并")
        case .checksPending: String(localized: "检查仍在进行，完成后才能合并")
        }
    }
}

extension PullRequestMergeMethod {
    var title: String {
        switch self {
        case .merge: String(localized: "创建合并提交")
        case .squash: String(localized: "压缩合并")
        case .rebase: String(localized: "变基合并")
        }
    }

    /// 方式下拉里的一句说明。
    var explanation: String {
        switch self {
        case .merge: String(localized: "保留全部提交，并新增一个合并提交")
        case .squash: String(localized: "将全部提交压缩为一个，合入目标分支")
        case .rebase: String(localized: "把提交逐个变基到目标分支上，不产生合并提交")
        }
    }
}

/// 选中 PR 的详情：对话与回复、正文勾选框、编辑（共用的 `thread`）、能否合并、合并 / 关闭 / 重新打开、评审人。
///
/// 归 `RepositoryHostingModel` 所有（`pullRequestDetail`）；详情栏用 `.task(id: 选中的 PR 号) { show(号) }` 切换。
/// PR 本身（标题、状态、能否合并）仍由 `RepositoryHostingModel` 拿着（`selectedPullRequest`），这里读到新的就交给
/// `replacePullRequest` 换掉。
@Observable
final class PullRequestDetailModel {
    enum Action: Equatable {
        case merging
        case enablingAutoMerge
        case disablingAutoMerge
        case closing
        case reopening
    }

    @ObservationIgnored weak var host: RepositoryHostingModel? {
        didSet { thread.host = host }
    }

    /// 对话（评论 / 审查）、回复草稿、勾选框写回、编辑标题描述：与 Issue 共用。
    let thread = HostingThread(source: .pullRequests)

    /// 正在显示的 PR 号。
    var number: Int? { thread.number }
    /// 正在读这个 PR 的详情（能否合并）。
    private(set) var isLoadingDetail = false
    private(set) var action: Action?
    private(set) var actionError: String?
    /// 合并条件（审查、必需检查、能否合并进目标分支、自动合并），按 PR 号与 head sha 读；还没读到为 nil。
    private(set) var requirements: PullRequestMergeRequirements?
    /// `requirements` 对应的 PR 号与 head：head 变了（又推了提交）就作废重读。
    @ObservationIgnored private var requirementsKey: RequirementsKey?
    /// 正在读这个 PR 的合并条件。
    private(set) var isLoadingRequirements = false
    /// 用户选的合并方式；没选过用仓库允许的第一种。
    var preferredMergeMethod: PullRequestMergeMethod?

    /// GitHub 刚打开 / 刚推送后「能否合并」还在后台算：隔一会儿再问，最多问这么多次。
    @ObservationIgnored var mergeabilityRetryDelay: Duration = .seconds(2)
    @ObservationIgnored var mergeabilityAttempts = 4
    /// Gitea 正在重新检查 PR（刚有推送）时合并 / 安排自动合并会被 405「Please try again later」拒掉：
    /// 隔 `mergeabilityRetryDelay` 再试，最多这么多次（合计十来秒）。
    @ObservationIgnored var stillCheckingAttempts = 6

    /// 能被请求审查的人（按仓库，切 PR 不清；托管位置变了才清）。
    private(set) var reviewerCandidates: [HostingUser] = []
    private(set) var reviewerCandidatesLoad: HostingLoadState = .idle
    /// 正在把评审人的增删写回平台。
    private(set) var isSavingReviewers = false
    /// 评审人没改成的原因（平台原话，如「不能请作者审查」「没有权限」）。
    private(set) var reviewerError: String?

    struct RequirementsKey: Equatable {
        var number: Int
        var head: String
    }

    @ObservationIgnored private var detailTask: Task<Void, Never>?
    @ObservationIgnored private var candidatesTask: Task<Void, Never>?

    init() {
        thread.current = { [weak self] in self?.host?.selectedPullRequest }
        thread.replace = { [weak self] in self?.host?.replacePullRequest($0) }
    }

    // MARK: - 切换 / 读取

    /// 详情栏换了 PR（或没有选中）。同一个 PR 重复调用不重读。
    func show(_ number: Int?) {
        guard number != self.number else { return }
        thread.show(number)
        actionError = nil
        reviewerError = nil
        detailTask?.cancel()
        isLoadingDetail = false
        requirements = nil
        requirementsKey = nil
        isLoadingRequirements = false
        guard number != nil else { return }
        refreshDetail()
    }

    /// 托管位置变了（换 remote / 账号）：全部清空。
    func reset() {
        show(nil)
        thread.reset()
        action = nil
        candidatesTask?.cancel()
        reviewerCandidates = []
        reviewerCandidatesLoad = .idle
    }

    /// 重读对话与 PR 详情。已有的评论先留着，读到新的再换。
    func reload() {
        thread.reloadComments()
        refreshDetail()
    }

    /// 只重读 PR 本身（状态、能否合并）；列表刷新之后也会调。
    func refreshDetail() {
        guard let host, let context = host.context, let number else { return }
        let client = host.services.client(for: context.account)
        detailTask?.cancel()
        detailTask = Task { [weak self] in
            await self?.loadDetail(client: client, context: context, number: number)
        }
    }

    /// 等这一轮读取结束（测试用）。
    func waitForLoad() async {
        await thread.waitForComments()
        await detailTask?.value
    }

    private func isCurrent(_ context: RepositoryHostingModel.Context, _ number: Int) -> Bool {
        host?.context == context && self.number == number
    }

    /// 读单个 PR（列表接口不带「能否合并」），再读合并条件。PR 读不到就用列表里的那份：合并时平台还会再判断一次。
    private func loadDetail(client: any HostingClient, context: RepositoryHostingModel.Context, number: Int) async {
        isLoadingDetail = true
        defer { if isCurrent(context, number), !Task.isCancelled { isLoadingDetail = false } }
        var latest = host?.selectedPullRequest.flatMap { $0.number == number ? $0 : nil }
        if latest?.state == .open || latest == nil, requirements == nil { isLoadingRequirements = true }
        for attempt in 1...max(1, mergeabilityAttempts) {
            guard let fresh = try? await client.pullRequest(owner: context.owner, name: context.name, number: number) else { break }
            guard !Task.isCancelled, isCurrent(context, number) else { return }
            host?.replacePullRequest(fresh)
            latest = fresh
            // 合并条件和「能否合并」无关，第一轮就读，不等平台算完。
            if attempt == 1 { await loadRequirements(client: client, context: context, pullRequest: fresh) }
            guard !Task.isCancelled, isCurrent(context, number) else { return }
            guard fresh.state == .open, fresh.mergeability == .unknown, attempt < mergeabilityAttempts else { return }
            try? await Task.sleep(for: mergeabilityRetryDelay)
            guard !Task.isCancelled else { return }
        }
        // 单个 PR 读不到：用列表里那份读合并条件。
        guard isCurrent(context, number), !Task.isCancelled else { return }
        if let latest {
            await loadRequirements(client: client, context: context, pullRequest: latest)
        } else {
            // 列表里也没有这个 PR：读不了合并条件，收起转圈（闸门退回只看平台的总判断）。
            isLoadingRequirements = false
        }
    }

    /// 读合并条件。已结束的 PR 不读；失败（读不到、要重新登录）时为 nil，闸门退回只看平台的总判断。
    private func loadRequirements(client: any HostingClient, context: RepositoryHostingModel.Context, pullRequest: HostingPullRequest) async {
        guard pullRequest.state == .open else {
            requirements = nil
            requirementsKey = nil
            isLoadingRequirements = false
            return
        }
        let key = RequirementsKey(number: pullRequest.number, head: pullRequest.head.sha)
        if requirementsKey != key { requirements = nil }
        isLoadingRequirements = true
        let fresh = try? await client.pullRequestMergeRequirements(owner: context.owner, name: context.name, pullRequest: pullRequest)
        guard !Task.isCancelled, isCurrent(context, pullRequest.number) else { return }
        requirements = fresh
        requirementsKey = fresh == nil ? nil : key
        isLoadingRequirements = false
    }

    // MARK: - 合并

    /// 仓库允许的合并方式；不知道（没读到仓库详情、平台没返回）时三种都列出，平台不允许的会被拒绝并给出原因。
    var mergeMethods: [PullRequestMergeMethod] {
        let allowed = host?.repositoryDetail?.mergeMethods ?? []
        return allowed.isEmpty ? PullRequestMergeMethod.allCases : allowed
    }

    var mergeMethod: PullRequestMergeMethod {
        if let preferredMergeMethod, mergeMethods.contains(preferredMergeMethod) { return preferredMergeMethod }
        return mergeMethods.first ?? .merge
    }

    /// 现在不能合并的原因；能合并时为 nil。
    func mergeBlocker(for pullRequest: HostingPullRequest) -> PullRequestMergeGate.Blocker? {
        mergeVerdict(for: pullRequest).blocker
    }

    /// 能否合并、逐条的条件、能否开自动合并。
    func mergeVerdict(for pullRequest: HostingPullRequest) -> PullRequestMergeGate.Verdict {
        let computing = PullRequestMergeGate.Verdict(blockers: [.computing], conditions: [], canEnableAutoMerge: false)
        guard let host else { return computing }
        if pullRequest.state == .open, number == pullRequest.number {
            // 列表接口没给「能否合并」、详情还在路上，或合并条件还没读到：先不让点（不然要审查的 PR 会先闪一下「可以合并」）。
            if pullRequest.mergeability == nil, isLoadingDetail { return computing }
            if requirements == nil, isLoadingRequirements { return computing }
        }
        let current = requirementsKey == RequirementsKey(number: pullRequest.number, head: pullRequest.head.sha) ? requirements : nil
        return PullRequestMergeGate.evaluate(
            pullRequest: pullRequest,
            requirements: current,
            checks: host.statuses.state(for: pullRequest.head.sha),
            canPush: host.repositoryDetail?.permissions?.push
        )
    }

    /// 合并前的确认（窗口级 `UDConfirmModal`）。
    func requestMerge(_ pullRequest: HostingPullRequest) {
        guard action == nil, mergeBlocker(for: pullRequest) == nil, let repository = host?.repository else { return }
        let method = mergeMethod
        repository.confirmation = RepositoryConfirmation(
            title: String(localized: "合并 #\(pullRequest.number)？"),
            message: String(localized: "用「\(method.title)」把 \(pullRequest.head.ref) 合并进 \(pullRequest.base.ref)。合并发生在托管平台上，之后不能在 uGit 里撤销。"),
            confirmTitle: String(localized: "合并")
        ) { [weak self] in
            Task { await self?.merge(pullRequest, method: method) }
        }
    }

    /// 操作失败：还停在这个 PR 上就显示在详情里；期间换到了别的 PR，改用横幅说明是哪个 PR（不把错误挂到别人头上）。
    private func reportActionFailure(_ message: String, for pullRequest: HostingPullRequest, host: RepositoryHostingModel) {
        if number == pullRequest.number {
            actionError = message
        } else {
            host.reportOperation(.failed(String(localized: "#\(pullRequest.number)：\(message)")))
        }
    }

    /// 合并。带上看到的 head sha：这期间又有新提交时平台会拒绝，不会合进没看过的改动。
    func merge(_ pullRequest: HostingPullRequest, method: PullRequestMergeMethod) async {
        guard let host, let context = host.context, action == nil else { return }
        let client = host.services.client(for: context.account)
        action = .merging
        actionError = nil
        defer { action = nil }
        do {
            try await retryingWhileChecking {
                try await client.mergePullRequest(
                    owner: context.owner,
                    name: context.name,
                    number: pullRequest.number,
                    MergePullRequestRequest(method: method, expectedHeadSHA: pullRequest.head.sha)
                )
            }
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context else { return }
            reportActionFailure(Self.mergeFailureMessage(error), for: pullRequest, host: host)
            // head 变了 / 平台说不能合并：把最新状态读回来。
            if number == pullRequest.number { reload() }
            return
        }
        guard host.context == context else { return }
        var merged = pullRequest
        merged.state = .merged
        merged.mergedAt = Date()
        merged.mergeability = nil
        host.replacePullRequest(merged)
        // 列表重读之后会再向平台要一次这个 PR：合并时间、状态以平台为准。
        host.loadPullRequests(force: true)
        host.reportOperation(.succeeded(String(localized: "已合并 #\(pullRequest.number)：\(pullRequest.title)")))
    }

    /// 平台在重新检查 PR 时先等等再试（见 `isStillChecking`），别的错误照常抛。
    private func retryingWhileChecking<T>(_ operation: () async throws -> T) async throws -> T {
        var attempt = 1
        while true {
            do {
                return try await operation()
            } catch where Self.isStillChecking(error) && attempt < stillCheckingAttempts {
                attempt += 1
                try await Task.sleep(for: mergeabilityRetryDelay)
            }
        }
    }

    /// Gitea（28.x）在 PR 的检查状态不是「可合并」时（刚推了提交、正在重新检查冲突）拒绝合并与安排自动合并：
    /// 405 + 「Please try again later」（`ErrNotMergeableState`）。等它检查完再发就会成功，网页上也是同一段检查。
    static func isStillChecking(_ error: any Error) -> Bool {
        guard case let HostingError.http(405, detail)? = error as? HostingError, let detail else { return false }
        return detail.range(of: "try again later", options: .caseInsensitive) != nil
    }

    private static var stillCheckingMessage: String {
        String(localized: "Gitea 还在重新检查这个 PR 能否合并（刚推送过提交时常见），等了十来秒还没检查完，请稍后再试。")
    }

    /// 405 / 409 是「现在不能合并」，给出比「请求被拒绝」更具体的话；平台的原话附在后面。
    static func mergeFailureMessage(_ error: any Error) -> String {
        if isStillChecking(error) { return stillCheckingMessage }
        guard case let HostingError.http(status, detail)? = error as? HostingError, status == 405 || status == 409 else {
            return HostingErrorPresentation.message(for: error)
        }
        let base = status == 409
            ? String(localized: "该 PR 在你查看后有了新提交，已刷新，请确认后再合并。")
            : String(localized: "平台拒绝合并：可能有冲突、未满足分支保护条件，或不允许该合并方式。")
        guard let detail, !detail.isEmpty else { return base }
        return "\(base)\n\(detail)"
    }

    // MARK: - 自动合并

    /// 开启自动合并前的确认：之后合并发生在平台上、不再经过 uGit 确认。
    func requestAutoMerge(_ pullRequest: HostingPullRequest) {
        guard action == nil, mergeVerdict(for: pullRequest).canEnableAutoMerge, let repository = host?.repository else { return }
        let method = mergeMethod
        repository.confirmation = RepositoryConfirmation(
            title: String(localized: "满足条件后自动合并 #\(pullRequest.number)？"),
            message: String(localized: "审查和必需的检查都满足后，平台会用「\(method.title)」把 \(pullRequest.head.ref) 合并进 \(pullRequest.base.ref)，不再询问。之后又推了新提交时不会自动合并。开启后可以随时取消。"),
            confirmTitle: String(localized: "开启自动合并")
        ) { [weak self] in
            Task { await self?.enableAutoMerge(pullRequest, method: method) }
        }
    }

    /// 开启自动合并。带上看到的 head sha：之后又推了提交时平台不会合进没看过的改动。
    func enableAutoMerge(_ pullRequest: HostingPullRequest, method: PullRequestMergeMethod) async {
        guard let host, let context = host.context, action == nil else { return }
        let client = host.services.client(for: context.account)
        action = .enablingAutoMerge
        actionError = nil
        defer { action = nil }
        let outcome: AutoMergeOutcome
        do {
            outcome = try await retryingWhileChecking {
                try await client.enableAutoMerge(
                    owner: context.owner, name: context.name, number: pullRequest.number,
                    MergePullRequestRequest(method: method, expectedHeadSHA: pullRequest.head.sha)
                )
            }
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context else { return }
            reportActionFailure(Self.autoMergeFailureMessage(error), for: pullRequest, host: host)
            if number == pullRequest.number { reload() }
            return
        }
        guard host.context == context else { return }
        switch outcome {
        case .merged:
            // 条件其实都满足了，平台直接合并（Gitea）。
            var merged = pullRequest
            merged.state = .merged
            merged.mergedAt = Date()
            merged.mergeability = nil
            host.replacePullRequest(merged)
            host.loadPullRequests(force: true)
            host.reportOperation(.succeeded(String(localized: "条件已满足，已直接合并 #\(pullRequest.number)：\(pullRequest.title)")))
        case .scheduled:
            if number == pullRequest.number {
                var scheduled = requirements ?? PullRequestMergeRequirements()
                scheduled.autoMerge = .init(method: method, enabledBy: host.context.map { HostingUser(id: 0, login: $0.account.login) }, enabledAt: Date())
                requirements = scheduled
                requirementsKey = RequirementsKey(number: pullRequest.number, head: pullRequest.head.sha)
                refreshDetail()
            }
            host.reportOperation(.succeeded(String(localized: "已开启自动合并 #\(pullRequest.number)：满足条件后由平台合并")))
        }
    }

    /// 取消自动合并（不用确认：随时能再开）。
    func disableAutoMerge(_ pullRequest: HostingPullRequest) async {
        guard let host, let context = host.context, action == nil else { return }
        let client = host.services.client(for: context.account)
        action = .disablingAutoMerge
        actionError = nil
        defer { action = nil }
        do {
            try await client.disableAutoMerge(owner: context.owner, name: context.name, number: pullRequest.number)
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context else { return }
            reportActionFailure(HostingErrorPresentation.message(for: error), for: pullRequest, host: host)
            return
        }
        guard host.context == context else { return }
        if number == pullRequest.number, requirements != nil {
            requirements?.autoMerge = nil
            refreshDetail()
        }
        host.reportOperation(.succeeded(String(localized: "已取消 #\(pullRequest.number) 的自动合并")))
    }

    /// 平台不让开自动合并时，把常见原因说清楚；平台原话附在后面。
    static func autoMergeFailureMessage(_ error: any Error) -> String {
        if isStillChecking(error) { return stillCheckingMessage }
        guard case let HostingError.http(status, detail)? = error as? HostingError, [405, 409, 422].contains(status) else {
            return HostingErrorPresentation.message(for: error)
        }
        let base = status == 409
            ? String(localized: "已经开启过自动合并，或该 PR 在你查看后有了新提交，已刷新。")
            : String(localized: "平台拒绝开启自动合并：仓库可能没有允许自动合并，或该 PR 已经满足合并条件（直接合并即可）。")
        guard let detail, !detail.isEmpty else { return base }
        return "\(base)\n\(detail)"
    }

    // MARK: - 关闭 / 重新打开

    /// 关闭前的确认。
    func requestClose(_ pullRequest: HostingPullRequest) {
        guard action == nil, pullRequest.state == .open, let repository = host?.repository else { return }
        repository.confirmation = RepositoryConfirmation(
            title: String(localized: "关闭 #\(pullRequest.number)？"),
            message: String(localized: "关闭后不会合并 \(pullRequest.head.ref) 的改动，分支和提交仍会保留，之后可以重新打开。"),
            confirmTitle: String(localized: "关闭 PR")
        ) { [weak self] in
            Task { await self?.setOpen(pullRequest, isOpen: false) }
        }
    }

    /// 关闭（`isOpen: false`）或重新打开。
    func setOpen(_ pullRequest: HostingPullRequest, isOpen: Bool) async {
        guard let host, let context = host.context, action == nil else { return }
        let client = host.services.client(for: context.account)
        action = isOpen ? .reopening : .closing
        actionError = nil
        defer { action = nil }
        do {
            let updated = try await client.setPullRequestOpen(owner: context.owner, name: context.name, number: pullRequest.number, isOpen: isOpen)
            guard host.context == context else { return }
            host.replacePullRequest(updated)
            host.loadPullRequests(force: true)
            host.reportOperation(.succeeded(isOpen
                ? String(localized: "已重新打开 #\(pullRequest.number)")
                : String(localized: "已关闭 #\(pullRequest.number)")))
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context else { return }
            reportActionFailure(HostingErrorPresentation.message(for: error), for: pullRequest, host: host)
        }
    }

    func dismissActionError() {
        actionError = nil
    }

    // MARK: - 评审人

    /// 评审人一览：已请求的人 + 对话里审查过的人的最新结论。
    func reviewers(for pullRequest: HostingPullRequest) -> [PullRequestReviewer] {
        PullRequestReviewer.summarize(
            requested: pullRequest.requestedReviewers,
            mayIncludeReviewed: pullRequest.requestedReviewersMayIncludeReviewed,
            comments: thread.comments,
            reviewsLoaded: thread.commentsLoad == .loaded,
            author: pullRequest.author?.login
        )
    }

    /// 读候选评审人（打开选择面板时调）。读过且没出错就不重读，`force` 时重读。
    func loadReviewerCandidates(force: Bool = false) {
        guard let host, let context = host.context else { return }
        if !force, reviewerCandidatesLoad == .loaded || reviewerCandidatesLoad == .loading { return }
        let client = host.services.client(for: context.account)
        candidatesTask?.cancel()
        reviewerCandidatesLoad = .loading
        candidatesTask = Task { [weak self] in
            do {
                let users = try await client.reviewerCandidates(owner: context.owner, name: context.name)
                guard let self, self.host?.context == context else { return }
                self.reviewerCandidates = users
                self.reviewerCandidatesLoad = .loaded
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.host?.context == context else { return }
                self.reviewerCandidatesLoad = .failed(HostingErrorPresentation.message(for: error))
            }
        }
    }

    /// 请求 / 取消请求某人审查。成功后用平台返回的 PR 换掉当前那份（评审人列表随之更新）；失败原因写进 `reviewerError`。
    func setReviewer(_ login: String, requested: Bool, on pullRequest: HostingPullRequest) async {
        guard let host, let context = host.context, !isSavingReviewers else { return }
        let client = host.services.client(for: context.account)
        isSavingReviewers = true
        reviewerError = nil
        defer { isSavingReviewers = false }
        do {
            let updated = try await client.updateRequestedReviewers(
                owner: context.owner, name: context.name, number: pullRequest.number,
                adding: requested ? [login] : [], removing: requested ? [] : [login]
            )
            guard host.context == context else { return }
            host.replacePullRequest(updated)
        } catch is CancellationError {
            return
        } catch {
            guard host.context == context, number == pullRequest.number else { return }
            reviewerError = HostingErrorPresentation.message(for: error)
        }
    }

    func dismissReviewerError() {
        reviewerError = nil
    }
}

/// 编辑 PR 标题 / 描述的草稿。
typealias PullRequestEditDraft = HostingEditDraft<HostingPullRequest>

extension HostingThreadSource<HostingPullRequest> {
    static var pullRequests: Self {
        Self(
            fetch: { client, owner, name, number in try await client.pullRequest(owner: owner, name: name, number: number) },
            update: { client, owner, name, number, title, body in
                try await client.updatePullRequest(owner: owner, name: name, number: number, UpdatePullRequestRequest(title: title, body: body))
            },
            comments: { client, owner, name, number in try await client.pullRequestComments(owner: owner, name: name, number: number) }
        )
    }
}
