import Foundation
import GitKit
import HostingKit
import Observation

/// PR 详情的「提交」「改动文件」页签：PR 带来的提交（`<base>..<head>`）与改动的文件（三点 `<base>...<head>`，
/// 同 GitHub 网页的 Files changed），全部用本地 git 读，不走托管平台的 API。
///
/// 选中 PR 就先在本地找 head / base 两个提交（`rev-parse`，很快）：都在就马上读提交列表与改动文件，页签上的数量
/// 随即出来，切过去不用再等。base 的 sha 不在本地时退回目标 remote 的跟踪分支 `<remote>/<base.ref>`。
/// 还缺提交时先不联网：用户打开「提交」或「改动文件」页签才从目标 remote 取 `refs/pull/<N>/head`（GitHub 与
/// Gitea 都有；fork 来的 PR 也在目标仓库上），只落到 FETCH_HEAD、不建本地分支；base 也缺时顺带更新
/// `<remote>/<base.ref>` 这个跟踪分支（同一次普通 fetch 会做的事）。
///
/// 归 `RepositoryHostingModel` 所有（`pullRequestChanges`）；详情栏在 PR 号、head / base 的 sha 变了时调
/// `RepositoryHostingModel.showPullRequestChanges(_:)`。换了 PR 取消前一次读取并清空；读到的结果按 `token`
/// 认领，过期的丢掉。页签按窗口记（切 PR 不变）。
@Observable
final class PullRequestChangesModel {
    enum Tab: String, CaseIterable, Identifiable, Hashable {
        case conversation, commits, files
        var id: String { rawValue }
    }

    /// 要看的 PR：号与两端的 sha（列表刷新或有新推送时变）。
    nonisolated struct Target: Equatable, Sendable {
        var number: Int
        var head: String
        var base: String
        /// 目标分支名（base 的 sha 不在本地时退回 `<remote>/<baseRef>`）。
        var baseRef: String

        init(number: Int, head: String, base: String, baseRef: String) {
            self.number = number
            self.head = head
            self.base = base
            self.baseRef = baseRef
        }

        init(_ pullRequest: HostingPullRequest) {
            self.init(number: pullRequest.number, head: pullRequest.head.sha, base: pullRequest.base.sha, baseRef: pullRequest.base.ref)
        }
    }

    /// 在哪个仓库读、缺提交时从哪个 remote 怎么取。
    struct Source {
        var repository: URL
        var client: GitClient
        var remoteNames: Set<String>
        /// PR 所在托管仓库对应的 remote：`refs/pull/<N>/head` 在它上面。
        var remote: String
        /// 从 `remote` 取这些 refspec（App 里经 `RepositoryModel.withCredentials` 走 GitKit 的 `runNetwork`）。
        var fetch: @MainActor (_ remote: String, _ refspecs: [String]) async throws -> Void
    }

    /// 解析到本地的两端（完整 sha）。
    nonisolated struct Range: Equatable, Sendable {
        var base: String
        var head: String
    }

    enum Phase: Equatable {
        /// 没有选中 PR。
        case idle
        /// 正在本地找 head / base。
        case resolving
        /// 本地缺提交，还没去取（等用户打开「提交」/「改动文件」）。
        case missing
        /// 正在从 remote 取 PR 的提交。
        case fetching
        case ready(Range)
        /// 取不到 / 读不了：说明 + git 原始输出（可能没有）。
        case failed(message: String, detail: String?)
    }

    var tab: Tab = .conversation {
        didSet { if tab != oldValue { tabChanged() } }
    }

    private(set) var target: Target?
    private(set) var phase: Phase = .idle
    /// 「提交」：`<base>..<head>`（分页）+ 选中提交的详情。
    let history = WorktreeHistoryModel()
    /// 「改动文件」：nil = 还没读到。
    private(set) var files: [GitChangedFile]?
    private(set) var isLoadingFiles = false
    private(set) var filesError: String?
    /// 改动文件的增删行数合计（另跑一条 numstat，到了才有；读失败为 nil）。
    private(set) var stats: GitDiffStat?
    private(set) var selectedFilePath: String?
    let diff = DiffSlot()

    @ObservationIgnored private var source: Source?
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var filesTask: Task<Void, Never>?
    @ObservationIgnored private var statsTask: Task<Void, Never>?
    @ObservationIgnored private var token = 0

    var range: Range? {
        if case .ready(let range) = phase { return range }
        return nil
    }

    var selectedFile: GitChangedFile? {
        guard let selectedFilePath else { return nil }
        return files?.first { $0.path == selectedFilePath }
    }

    /// 页签上的提交数：读到了才有；第一页没读完全部时是下限（界面写成「100+」）。
    var commitCount: (count: Int, isComplete: Bool)? {
        guard range != nil, history.hasLoaded, history.errorMessage == nil || history.list.count > 0 else { return nil }
        return (history.list.count, history.reachedEnd)
    }

    // MARK: - 切换

    /// 详情栏换了 PR（或 head / base 变了）。同一个 PR 同一对 sha 重复调用不重读。
    func show(_ pullRequest: HostingPullRequest?, source: Source?) {
        guard let pullRequest, let source else {
            reset()
            return
        }
        let target = Target(pullRequest)
        let sameRepository = self.source?.repository == source.repository && self.source?.remote == source.remote
        self.source = source
        guard target != self.target || !sameRepository else { return }
        begin(target)
        start(fetching: tab != .conversation)
    }

    /// 「重试」：重新在本地找，还缺就去取。
    func retry() {
        guard target != nil, source != nil else { return }
        clearContent()
        start(fetching: true)
    }

    /// 托管位置变了 / 没有选中 PR：全部清空（页签留着）。
    func reset() {
        cancelTasks()
        token += 1
        target = nil
        source = nil
        phase = .idle
        clearContent()
    }

    func selectFile(_ file: GitChangedFile) {
        guard let range, let source else { return }
        selectedFilePath = file.path
        let paths = [file.oldPath, file.path].compactMap { $0 }
        diff.load(
            DiffLoader.Request(repository: source.repository, target: .compare(base: range.base, head: range.head, threeDot: true), paths: paths),
            client: source.client
        )
    }

    /// 等这一轮（本地解析 / 取提交 / 读文件与提交列表）结束（测试用）。
    func waitForLoad() async {
        while let task {
            await task.value
            if self.task == task { break }
        }
        await filesTask?.value
        await statsTask?.value
        await history.waitForCurrentLoad()
    }

    // MARK: - 读取

    private func begin(_ target: Target) {
        cancelTasks()
        token += 1
        self.target = target
        clearContent()
    }

    private func cancelTasks() {
        task?.cancel()
        filesTask?.cancel()
        statsTask?.cancel()
    }

    private func clearContent() {
        history.reset()
        files = nil
        isLoadingFiles = false
        filesError = nil
        stats = nil
        selectedFilePath = nil
        diff.clear()
    }

    private func tabChanged() {
        guard tab != .conversation else { return }
        if case .missing = phase { start(fetching: true) }
        selectFirstFileIfNeeded()
    }

    /// 「改动文件」开着、还没选文件时选第一个（diff 只在这个页签开着时才读）。
    private func selectFirstFileIfNeeded() {
        guard tab == .files, selectedFilePath == nil, let first = files?.first else { return }
        selectFile(first)
    }

    private func isCurrent(_ token: Int, _ target: Target) -> Bool {
        self.token == token && self.target == target
    }

    private func start(fetching: Bool) {
        guard let target, let source else { return }
        cancelTasks()
        token += 1
        let token = token
        phase = .resolving
        task = Task { [weak self] in
            await self?.run(target, source: source, fetching: fetching, token: token)
        }
    }

    private func run(_ target: Target, source: Source, fetching: Bool, token: Int) async {
        do {
            var resolved = try await Self.resolve(target, client: source.client, repository: source.repository, remote: source.remote)
            guard isCurrent(token, target) else { return }
            if let range = resolved.range {
                apply(range, source: source, token: token)
                return
            }
            guard fetching else {
                phase = .missing
                return
            }
            guard !target.head.isEmpty else {
                phase = .failed(message: String(localized: "没有读到 PR #\(target.number) 的头提交，无法列出它的提交与改动。刷新列表后重试，或在网页上查看。"), detail: nil)
                return
            }
            phase = .fetching
            try await source.fetch(source.remote, Self.refspecs(for: target, remote: source.remote,
                                                                head: resolved.head == nil, base: resolved.base == nil))
            guard isCurrent(token, target) else { return }
            resolved = try await Self.resolve(target, client: source.client, repository: source.repository, remote: source.remote)
            guard isCurrent(token, target) else { return }
            guard let range = resolved.range else {
                phase = .failed(message: Self.stillMissingMessage(target, remote: source.remote, headMissing: resolved.head == nil), detail: nil)
                return
            }
            apply(range, source: source, token: token)
        } catch is CancellationError {
            return
        } catch {
            guard isCurrent(token, target) else { return }
            let text = GitErrorPresentation.alertText(for: error)
            phase = .failed(message: String(localized: "从 \(source.remote) 获取 PR #\(target.number) 的提交失败：\(text.message)"),
                            detail: text.detail)
        }
    }

    /// 两端都在本地了：读提交列表与改动文件（并行）。
    private func apply(_ range: Range, source: Source, token: Int) {
        phase = .ready(range)
        history.load(.init(head: range.head, base: range.base, scope: .unique),
                     repository: source.repository, client: source.client, remoteNames: source.remoteNames)
        isLoadingFiles = true
        filesTask = Task { [weak self] in
            do {
                let files = try await Self.changedFiles(range, client: source.client, repository: source.repository)
                guard let self, self.token == token else { return }
                self.files = files
                self.isLoadingFiles = false
                self.selectFirstFileIfNeeded()
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.token == token else { return }
                self.files = []
                self.filesError = GitErrorPresentation.message(for: error)
                self.isLoadingFiles = false
            }
        }
        statsTask = Task { [weak self] in
            let stats = try? await Self.diffStat(range, client: source.client, repository: source.repository)
            guard let self, self.token == token, !Task.isCancelled else { return }
            self.stats = stats
        }
    }

    // MARK: - git

    nonisolated struct Resolved: Equatable, Sendable {
        var head: String?
        var base: String?
        var range: Range? {
            guard let head, let base else { return nil }
            return Range(base: base, head: head)
        }
    }

    /// 在本地找两端：head 只认 PR 给的 sha；base 先认 sha，不在时退回 `<remote>/<baseRef>`。
    @concurrent
    static func resolve(_ target: Target, client: GitClient, repository: URL, remote: String) async throws -> Resolved {
        // 平台给不出 head 时是空字符串（见 `HostingPullRequestRef.sha`）。
        let head = target.head.isEmpty ? nil : try await client.resolveCommit(target.head, in: repository)
        var base = try await client.resolveCommit(target.base, in: repository)
        if base == nil, !target.baseRef.isEmpty {
            base = try await client.resolveCommit("refs/remotes/\(remote)/\(target.baseRef)", in: repository)
        }
        return Resolved(head: head, base: base)
    }

    /// 缺什么取什么：head 取 `refs/pull/<N>/head`（只进 FETCH_HEAD，不建分支）；base 更新跟踪分支 `<remote>/<baseRef>`。
    static func refspecs(for target: Target, remote: String, head: Bool, base: Bool) -> [String] {
        var specs: [String] = []
        if head { specs.append("refs/pull/\(target.number)/head") }
        if base, !target.baseRef.isEmpty {
            specs.append("+refs/heads/\(target.baseRef):refs/remotes/\(remote)/\(target.baseRef)")
        }
        return specs
    }

    private static func stillMissingMessage(_ target: Target, remote: String, headMissing: Bool) -> String {
        if headMissing {
            return String(localized: "已从 \(remote) 获取 PR #\(target.number)，但仍找不到它的头提交 \(String(target.head.prefix(7)))：PR 可能刚推送过新提交或被强制推送，刷新列表后重试。")
        }
        return String(localized: "找不到目标分支 \(target.baseRef) 的提交 \(String(target.base.prefix(7)))，\(remote) 上也没有这个分支。")
    }

    @concurrent
    private static func changedFiles(_ range: Range, client: GitClient, repository: URL) async throws -> [GitChangedFile] {
        try await client.changedFiles(in: repository, base: range.base, head: range.head, threeDot: true)
    }

    @concurrent
    private static func diffStat(_ range: Range, client: GitClient, repository: URL) async throws -> GitDiffStat {
        try await client.diffStat(in: repository, base: range.base, head: range.head, threeDot: true)
    }
}

extension RepositoryHostingModel {
    /// 详情栏换了 PR / head、base 变了：交给 `pullRequestChanges`，源是本窗口的仓库与托管仓库对应的 remote。
    func showPullRequestChanges(_ pullRequest: HostingPullRequest?) {
        guard let pullRequest, let repository, let context else {
            pullRequestChanges.show(nil, source: nil)
            return
        }
        let remoteURL = context.target.remoteURL
        let source = PullRequestChangesModel.Source(
            repository: repository.root,
            client: repository.client,
            remoteNames: repository.remoteNames,
            remote: context.target.remoteName,
            fetch: { [weak repository] remote, refspecs in
                guard let repository else { throw CancellationError() }
                let client = repository.client, root = repository.root
                // 网络命令的统一入口：askpass → 账号凭据（有账号时跳过用户的 credential helper）。
                try await repository.withCredentials(remoteURLs: [remoteURL]) { options in
                    try await client.fetch(remote: remote, refspecs: refspecs, options: options, in: root)
                }
            }
        )
        pullRequestChanges.show(pullRequest, source: source)
    }
}
