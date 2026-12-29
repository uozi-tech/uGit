import Foundation

/// 托管平台 API 的统一接口。GitHub（含 Enterprise）与 Gitea 各一个实现。
///
/// 约定：
/// - 所有方法在非 2xx 时抛 `HostingError`；取消时抛 `CancellationError`。
/// - 「查不到即 nil」的语义只用在 `user(login:)`（头像查询），其它 404 都抛 `.notFound`。
public protocol HostingClient: Sendable {
    var endpoint: HostingEndpoint { get }

    /// 当前 token 对应的账号（含邮箱；邮箱接口失败时为空数组，不影响登录）。
    /// 返回的 `HostingAccount.token` 就是本客户端的 token。
    func authenticatedAccount() async throws -> HostingAccount

    /// 当前用户能访问的仓库，按页推送（每个元素是一页）。供克隆页边加载边显示。
    func userRepositories() -> AsyncThrowingStream<[HostingRepository], any Error>

    /// 当前用户所属组织（发布仓库时选择归属）。
    func organizations() async throws -> [HostingUser]

    /// 仓库详情（含 parent、permissions）。
    func repository(owner: String, name: String) async throws -> HostingRepository

    /// 全部 open 状态的 PR。
    func openPullRequests(owner: String, name: String) async throws -> [HostingPullRequest]

    /// 只看已合并或只看已关闭的 PR，按更新时间倒序，一次一页；`cursor` 传上一页的 `nextCursor`，第一页传 nil。
    /// 一页可能为空而后面还有，到没到底只看 `nextCursor`。
    func endedPullRequests(owner: String, name: String, state: EndedPullRequestState, after cursor: String?) async throws -> HostingPullRequestPage

    /// 已结束（已合并 / 已关闭）的 PR，按更新时间倒序的第 `page` 页（从 1 起），每页最多 `limit` 条。
    /// 合并与否看 `state`；返回不足 `limit` 条即最后一页。
    func closedPullRequests(owner: String, name: String, page: Int, limit: Int) async throws -> [HostingPullRequest]

    /// `since` 之后（含）更新过的 PR，任意状态，按更新时间倒序。
    /// 超过 `maxResults` 时抛 `HostingError.tooManyResults`，调用方应改为 `openPullRequests`。
    func pullRequests(owner: String, name: String, updatedSince since: Date, maxResults: Int) async throws -> [HostingPullRequest]

    func pullRequest(owner: String, name: String, number: Int) async throws -> HostingPullRequest

    func createPullRequest(owner: String, name: String, _ request: CreatePullRequestRequest) async throws -> HostingPullRequest

    /// PR 的对话：普通评论、审查结论、代码行上的审查评论，按时间先后排。
    /// 普通评论读不到时抛错；审查相关的两类读不到（旧版平台、权限不够）时只是不出现。
    func pullRequestComments(owner: String, name: String, number: Int) async throws -> [HostingComment]

    /// 合并 PR。不能合并（有冲突、分支保护不满足、head 已变）时平台返回 405 / 409，抛 `HostingError.http`。
    func mergePullRequest(owner: String, name: String, number: Int, _ request: MergePullRequestRequest) async throws

    /// 合并前要满足的条件（审查、必需检查、合并权限、自动合并），两个平台对齐成一份，见 `PullRequestMergeRequirements`。
    /// 部分信息读不到（权限、旧版平台）时对应字段为空 / nil；要重新登录、限流时抛。
    func pullRequestMergeRequirements(owner: String, name: String, pullRequest: HostingPullRequest) async throws -> PullRequestMergeRequirements

    /// 开启自动合并：条件（审查、必需检查）都满足后由平台合并。Gitea 在条件已满足时直接合并（`.merged`）；
    /// GitHub 要仓库允许自动合并，且 PR 还有没满足的条件，否则拒绝（`HostingError.http`，带平台原话）。
    func enableAutoMerge(owner: String, name: String, number: Int, _ request: MergePullRequestRequest) async throws -> AutoMergeOutcome

    /// 取消已开启的自动合并。
    func disableAutoMerge(owner: String, name: String, number: Int) async throws

    /// 关闭（`isOpen: false`）或重新打开 PR，返回更新后的 PR。
    func setPullRequestOpen(owner: String, name: String, number: Int, isOpen: Bool) async throws -> HostingPullRequest

    /// 改 PR 的标题 / 正文（`PATCH pulls/{n}`），只发给了的字段，返回更新后的 PR。
    func updatePullRequest(owner: String, name: String, number: Int, _ request: UpdatePullRequestRequest) async throws -> HostingPullRequest

    /// 能被请求审查的人（不含团队）。GitHub 先取协作者，没权限列协作者时退回可指派的人；Gitea 用 `reviewers` 接口。
    /// 结果里可能有 PR 作者本人，调用方自己排除（平台不允许请作者审查自己的 PR）。
    func reviewerCandidates(owner: String, name: String) async throws -> [HostingUser]

    /// 增删已请求的评审人（login），返回更新后的 PR（`requestedReviewers` 是最新的）。先删后加；两边都空时只重读 PR。
    func updateRequestedReviewers(owner: String, name: String, number: Int, adding: [String], removing: [String]) async throws -> HostingPullRequest

    /// ref（分支名、tag 或 sha）的 CI 汇总；没有任何检查时为 nil。
    func commitStatus(owner: String, name: String, ref: String) async throws -> CommitStatusSummary?

    /// 一批提交 sha 的 CI 结论（列表图标用），整批一起返回。每个 sha 各自成功或失败。
    /// GitHub 一次 GraphQL 只查总结论（`checksIncluded == false`，明细用 `commitStatus` 另查）；
    /// 默认（Gitea，没有更便宜的总结论接口）逐个调 `commitStatus` 并发查，带完整明细。
    func commitStatuses(owner: String, name: String, refs: [String]) async -> [String: CommitStatusResult]

    /// 按 login 查用户（头像解析用）；不存在时返回 nil。
    func user(login: String) async throws -> HostingUser?

    /// fork 到当前用户名下，返回新仓库（平台可能异步创建，克隆前可稍等）。
    func fork(owner: String, name: String) async throws -> HostingRepository

    /// 新建仓库（Publish）。
    func createRepository(_ request: CreateRepositoryRequest) async throws -> HostingRepository

    // MARK: Issue

    /// 符合条件的 Issue（不含 PR），第 `page` 页（从 1 起），每页最多 `limit` 条。GitHub 按更新时间倒序（有关键字时走搜索接口），
    /// Gitea 按平台默认顺序。仓库关了 Issue 时平台报错（GitHub 410、Gitea 404）：调用方先看 `HostingRepository.hasIssues`。
    func issues(owner: String, name: String, query: IssueListQuery, page: Int, limit: Int) async throws -> HostingIssuePage

    /// 仓库的全部标签（Issue 的标签选择器与筛选用）。
    func issueLabels(owner: String, name: String) async throws -> [HostingLabel]

    /// 能被指派为 Issue 负责人的人（对仓库有写权限的）。
    func assigneeCandidates(owner: String, name: String) async throws -> [HostingUser]

    /// 仓库进行中的里程碑。
    func milestones(owner: String, name: String) async throws -> [HostingMilestone]

    func issue(owner: String, name: String, number: Int) async throws -> HostingIssue

    /// Issue（或 PR，同号的 issue thread）下面的普通评论，按时间先后排（`kind` 都是 `.comment`）。`pullRequestComments` 用它取普通评论那部分。
    func issueComments(owner: String, name: String, number: Int) async throws -> [HostingComment]

    /// 在 Issue（或 PR，两者共用 `issues/{n}/comments`）下面发一条评论，返回平台存下来的那条。
    func createIssueComment(owner: String, name: String, number: Int, body: String) async throws -> HostingComment

    /// 上传一张要贴进 Issue / PR 评论的图，返回能写进 Markdown 的地址。Gitea 走附件接口；GitHub 没有公开接口，
    /// 只在 github.com 上试 `user-attachments`，不支持时抛 `CommentImageUploadError.unsupported`。
    func uploadCommentImage(owner: String, name: String, number: Int, _ image: CommentImage) async throws -> URL

    func createIssue(owner: String, name: String, _ request: CreateIssueRequest) async throws -> HostingIssue

    /// 改标题 / 正文、关闭（可带原因）或重新打开、换标签 / 负责人 / 里程碑，只发给了的字段，返回更新后的 Issue。
    /// Gitea 的标签走单独的 `PUT issues/{n}/labels`。
    func updateIssue(owner: String, name: String, number: Int, _ request: UpdateIssueRequest) async throws -> HostingIssue
}

extension HostingClient {
    public func commitStatuses(owner: String, name: String, refs: [String]) async -> [String: CommitStatusResult] {
        await CommitStatusBatch.fanOut(refs) { try await commitStatus(owner: owner, name: name, ref: $0) }
    }

    /// 在 PR 下面发一条普通评论：PR 的对话就是同号的 issue thread，走 `createIssueComment`。
    public func createPullRequestComment(owner: String, name: String, number: Int, body: String) async throws -> HostingComment {
        try await createIssueComment(owner: owner, name: name, number: number, body: body)
    }

    public func pullRequests(owner: String, name: String, updatedSince since: Date) async throws -> [HostingPullRequest] {
        try await pullRequests(owner: owner, name: name, updatedSince: since, maxResults: 320)
    }

    /// 把 `userRepositories()` 收集成一个数组。
    public func allUserRepositories() async throws -> [HostingRepository] {
        var result: [HostingRepository] = []
        for try await page in userRepositories() {
            result.append(contentsOf: page)
        }
        return result
    }
}

/// 按账号所属平台创建客户端。
public enum HostingClients {
    /// 账号的客户端；`configuration.tokenSource` 给这个账号提供了续期器时，请求前向它取 token。
    public static func client(for account: HostingAccount, configuration: HostingClientConfiguration) -> any HostingClient {
        client(endpoint: account.endpoint, token: account.token, configuration: configuration,
               tokenSource: configuration.tokenSource?(account))
    }

    public static func client(
        endpoint: HostingEndpoint,
        token: String,
        configuration: HostingClientConfiguration,
        tokenSource: (any HostingTokenSource)? = nil
    ) -> any HostingClient {
        switch endpoint.platform {
        case .github, .githubEnterprise:
            GitHubClient(endpoint: endpoint, token: token, configuration: configuration, tokenSource: tokenSource)
        case .gitea:
            GiteaClient(endpoint: endpoint, token: token, configuration: configuration, tokenSource: tokenSource)
        }
    }
}

/// 把「逐页拉取」包装成 `AsyncThrowingStream`；消费方提前结束时取消底层任务。
func pagedStream<Element: Sendable>(
    _ body: @escaping @Sendable (_ yield: @Sendable ([Element]) -> Void) async throws -> Void
) -> AsyncThrowingStream<[Element], any Error> {
    AsyncThrowingStream { continuation in
        let task = Task {
            do {
                try await body { page in continuation.yield(page) }
                continuation.finish()
            } catch {
                continuation.finish(throwing: error)
            }
        }
        continuation.onTermination = { _ in task.cancel() }
    }
}
