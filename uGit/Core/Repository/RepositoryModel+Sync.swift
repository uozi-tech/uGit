import Foundation
import OSLog
import GitKit

/// 同步按钮的主操作（同 GitHub Desktop：有落后先拉，有领先再推，没有上游先发布；本地改写了已推送的历史时推荐强推）。
enum SyncAction: Equatable {
    case fetch
    /// 落后上游 `behind` 个；同时领先 `ahead` 个（分叉）时按钮上两个数都显示（「拉取 ↓n ↑m」）。
    case pull(behind: Int, ahead: Int)
    case push(ahead: Int)
    /// 分叉且是本地改写造成的（`ForcePushState.recommended`）：`--force-with-lease`，先经确认。
    case forcePush(ahead: Int)
    /// 没有上游：push `--set-upstream` 到默认 remote。
    case publish(remote: String)

    /// 主按钮该做什么（纯函数，可单测）；没有 remote 或分离头指针时为 `nil`。
    static func resolve(
        hasRemotes: Bool,
        branch: String?,
        hasUpstream: Bool,
        defaultRemote: String?,
        aheadBehind: GitBranchStatus.AheadBehind?,
        forcePush: ForcePushState
    ) -> SyncAction? {
        guard hasRemotes, branch != nil else { return nil }
        guard hasUpstream else { return defaultRemote.map { .publish(remote: $0) } }
        let ahead = aheadBehind?.ahead ?? 0
        let behind = aheadBehind?.behind ?? 0
        if forcePush == .recommended, ahead > 0 { return .forcePush(ahead: ahead) }
        if behind > 0 { return .pull(behind: behind, ahead: ahead) }
        if ahead > 0 { return .push(ahead: ahead) }
        return .fetch
    }
}

/// 当前分支能不能 / 该不该强推（照 GitHub Desktop `getCurrentBranchForcePushState`）。
enum ForcePushState: Equatable {
    /// 没有分叉（或没有上游），强推没有意义。
    case notAvailable
    /// 分叉了，但看不出是本地改写造成的（更可能是别人往远端推了新提交）：主按钮仍是「拉取」。
    case available
    /// 分叉是本地改写已推送的历史造成的（变基、amend、reset）：主按钮直接变「强制推送」。
    case recommended

    /// Desktop 记的是「在 Desktop 里变基 / amend 之后的分支 tip」；这里看上游现在的提交是否出现在本地分支的
    /// reflog 里（`rewroteUpstream`）——本地分支曾经指向过它，之后被改写掉了，对 uGit 外做的改写也成立。
    static func resolve(aheadBehind: GitBranchStatus.AheadBehind?, rewroteUpstream: Bool) -> ForcePushState {
        guard let aheadBehind, aheadBehind.ahead > 0, aheadBehind.behind > 0 else { return .notAvailable }
        return rewroteUpstream ? .recommended : .available
    }
}

/// 后台定时 fetch 的设置（`UserDefaults`，设置页可改）。
nonisolated enum BackgroundFetchSettings {
    static let enabledKey = DefaultsKey.backgroundFetchEnabled
    static let intervalKey = DefaultsKey.backgroundFetchMinutes
    static let defaultMinutes = 10
    static let intervalChoices = [5, 10, 30, 60]

    static func isEnabled(_ defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledKey) as? Bool ?? true
    }

    static func interval(_ defaults: UserDefaults = .standard) -> Duration {
        let minutes = defaults.object(forKey: intervalKey) as? Int ?? defaultMinutes
        return .seconds(max(minutes, 1) * 60)
    }
}

extension RepositoryModel {
    private static let syncLog = Logger(subsystem: "com.uozi.uGit", category: "sync")

    /// 当前检出的本地分支（`for-each-ref` 里带上游信息的那条）。
    var headBranch: GitBranch? {
        branches.first { $0.isHead && !$0.isRemote }
    }

    /// 推送 / 发布用的默认 remote：`origin`，没有就第一个。
    var defaultRemote: String? {
        remoteNames.contains("origin") ? "origin" : remotes.first?.name
    }

    /// 上游拆成 (remote, 远端分支名)；没有上游或上游是本地分支时为 `nil`。
    var upstreamTarget: (remote: String, branch: String)? {
        guard let upstream = status?.branch.upstream ?? headBranch?.upstream else { return nil }
        guard let pair = splitRemoteBranch(upstream) else { return nil }
        return (pair.0, pair.1)
    }

    /// 主同步按钮该做什么；没有 remote 或分离头指针时为 `nil`。
    var syncAction: SyncAction? {
        SyncAction.resolve(
            hasRemotes: !remotes.isEmpty,
            branch: currentBranchName,
            hasUpstream: upstreamTarget != nil,
            defaultRemote: defaultRemote,
            aheadBehind: status?.branch.aheadBehind,
            forcePush: forcePushState
        )
    }

    var forcePushState: ForcePushState {
        ForcePushState.resolve(aheadBehind: status?.branch.aheadBehind, rewroteUpstream: upstreamRewrittenLocally)
    }

    /// 刷新后调用：分叉时查一次上游的提交是否在本地分支 reflog 里（`ForcePushState.recommended` 的依据）。
    /// 按「本地 tip + 上游 tip」缓存，两者都没变就不再跑 git。
    func updateUpstreamRewriteState() async {
        guard let tracking = status?.branch.aheadBehind, tracking.ahead > 0, tracking.behind > 0,
              let branch = currentBranchName, let upstream = status?.branch.upstream,
              let upstreamSHA = branches.first(where: { $0.isRemote && $0.displayName == upstream })?.sha else {
            upstreamRewriteKey = nil
            if upstreamRewrittenLocally { upstreamRewrittenLocally = false }
            return
        }
        let key = "\(branch)@\(status?.branch.oid ?? "")>\(upstreamSHA)"
        guard key != upstreamRewriteKey else { return }
        let rewritten = (try? await client.reflogContains(upstreamSHA, ref: "refs/heads/\(branch)", in: root)) ?? false
        // 被取消时 git 进程被杀、读出来是 false：不缓存，下一轮刷新再查（否则同一个 key 会一直错着）。
        guard !Task.isCancelled else { return }
        upstreamRewriteKey = key
        if rewritten != upstreamRewrittenLocally { upstreamRewrittenLocally = rewritten }
    }

    func performSync(_ action: SyncAction) {
        switch action {
        case .fetch: fetch()
        case .pull: pull()
        case .push: push(force: false)
        case .forcePush: confirmForcePush()
        case .publish: push(force: false)
        }
    }

    func fetch() {
        let remote = upstreamTarget?.remote
        perform(String(localized: "正在获取…"), kind: .fetch, cancellable: true, failureTitle: String(localized: "获取失败")) { [weak self, client, root] in
            guard let self else { return }
            try await self.withCredentials(remoteURLs: remote.map { self.remoteURLs(named: $0) }) { options in
                // 有上游时只 fetch 上游所在的 remote；否则全部。
                try await client.fetch(remote: remote, options: options, in: root)
            }
            self.lastFetchedAt = Date()
        }
    }

    func pull() {
        guard let target = upstreamTarget else {
            onNotice?(String(localized: "当前分支没有上游，无法拉取"), .warning)
            return
        }
        perform(String(localized: "正在拉取…"), kind: .pull, cancellable: true, failureTitle: String(localized: "拉取失败")) { [weak self, client, root] in
            guard let self else { return }
            let outcome = try await self.withCredentials(remoteURLs: self.remoteURLs(named: target.remote)) { options in
                try await client.pull(remote: target.remote, branch: target.branch, options: options, in: root)
            }
            self.lastFetchedAt = Date()
            self.report(outcome, success: String(localized: "已拉取 \(target.remote)/\(target.branch)"), conflictHint: String(localized: "拉取后的合并未完成"))
        }
    }

    /// 推送当前分支。没有上游时推到默认 remote 并设上游（`-u`）。
    /// `force` 用 `--force-with-lease`，调用方先经 `confirmForcePush()` 确认。
    /// `followTags`：顺带推送附注 tag（`--follow-tags`）；nil 时按设置（`DefaultsKey.pushFollowTags`）。
    func push(force: Bool, followTags: Bool? = nil) {
        let followTags = followTags ?? pushFollowsTags
        guard let branch = currentBranchName else { return }
        let upstream = upstreamTarget
        guard let remote = upstream?.remote ?? defaultRemote else {
            onNotice?(String(localized: "没有可推送的远端"), .warning)
            return
        }
        let remoteBranch = upstream?.branch ?? branch
        let setUpstream = upstream == nil
        let title = force ? String(localized: "正在强制推送…") : String(localized: "正在推送…")
        perform(title, kind: .push, cancellable: true, failureTitle: force ? String(localized: "强制推送失败") : String(localized: "推送失败")) { [weak self, client, root] in
            guard let self else { return }
            do {
                try await self.withCredentials(remoteURLs: self.remoteURLs(named: remote)) { options in
                    try await client.push(remote: remote, localBranch: branch, remoteBranch: remoteBranch,
                                          setUpstream: setUpstream, force: force, followTags: followTags, options: options, in: root)
                }
            } catch let error as GitError where error.reason == .pushRejected && !force {
                self.alert = RepositoryAlert(
                    title: String(localized: "推送被拒绝"),
                    message: String(localized: "远端有本地还没有的提交。先拉取（合并或变基）后再推送。"),
                    detail: GitErrorPresentation.outputDetail(for: error, message: "")
                )
                return
            }
            self.onNotice?(setUpstream
                ? String(localized: "已发布 \(branch) 到 \(remote)")
                : String(localized: "已推送到 \(remote)/\(remoteBranch)"), .success)
        }
    }

    /// 设置里「推送时带上附注 tag」。
    var pushFollowsTags: Bool {
        (settingsDefaults.object(forKey: DefaultsKey.pushFollowTags) as? Bool) ?? false
    }

    func confirmForcePush() {
        guard let branch = currentBranchName, let target = upstreamTarget else { return }
        confirmation = RepositoryConfirmation(
            title: String(localized: "强制推送 \(branch)？"),
            message: String(localized: "会用本地的 \(branch) 覆盖 \(target.remote)/\(target.branch)，远端上本地没有的提交会丢失，其他人基于它的工作也要重新整理。使用 --force-with-lease：如果远端在你上次获取之后被别人更新过，推送会被拒绝。"),
            confirmTitle: String(localized: "强制推送"),
            action: { [weak self] in self?.push(force: true) }
        )
    }

    // MARK: - 后台定时 fetch

    /// 打开仓库后启动：按设置的间隔悄悄 fetch。不弹凭据窗口（只用 provider / 钥匙串），失败只记日志。
    func startBackgroundFetch() {
        backgroundFetchTask?.cancel()
        backgroundFetchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: BackgroundFetchSettings.interval())
                guard !Task.isCancelled, let self else { return }
                await self.backgroundFetchOnce()
            }
        }
    }

    func backgroundFetchOnce() async {
        guard BackgroundFetchSettings.isEnabled(), !isBusy, !remotes.isEmpty, !isBackgroundFetching else { return }
        isBackgroundFetching = true
        defer { isBackgroundFetching = false }
        let before = status?.branch
        do {
            try await withCredentials(interactive: false) { [client, root] options in
                var quiet = options
                quiet.progress = nil
                try await client.fetch(remote: nil, options: quiet, in: root)
            }
            lastFetchedAt = Date()
            refreshAfterWrite()
            await notifyNewRemoteCommits(before: before)
        } catch {
            Self.syncLog.info("background fetch failed: \(String(describing: error), privacy: .public)")
        }
    }

    /// 后台获取之后：当前分支的上游多了新提交就发通知（M6）。只比同一个分支、同一个上游。
    func notifyNewRemoteCommits(before: GitBranchStatus?) async {
        guard let notifier, notifier.isEnabled(.remoteCommits),
              let before, let upstream = before.upstream,
              let after = try? await client.status(in: root).branch,
              after.upstream == upstream, after.branchName == before.branchName else { return }
        let added = (after.aheadBehind?.behind ?? 0) - (before.aheadBehind?.behind ?? 0)
        guard added > 0 else { return }
        notifier.post(UGitNotification(
            kind: .remoteCommits,
            title: name,
            body: String(localized: "\(upstream) 有 \(added) 个新提交，当前分支落后 \(after.aheadBehind?.behind ?? added) 个"),
            repositoryPath: root.path,
            pullRequestNumber: nil,
            identifier: "remote:\(root.path):\(upstream)"
        ))
    }

    /// 写操作结束：长操作、窗口不在前台时发通知（M6）。
    func notifyLongOperationFinished(title: String, outcome: OperationCompletion, duration: Duration) {
        notifier?.operationFinished(repositoryPath: root.path, repositoryName: name, title: title, outcome: outcome, duration: duration)
    }
}

extension GitError {
    var commandFailure: GitCommandFailure? {
        if case .commandFailed(let failure) = self { return failure }
        return nil
    }
}
