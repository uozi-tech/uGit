import AppKit
import Foundation
import OSLog
import GitKit

// MARK: - 执行框架

extension RepositoryModel {
    static let operationLog = Logger(subsystem: "com.uozi.uGit", category: "operation")

    var isBusy: Bool { activity != nil }

    /// 执行一个写操作：同一时间只允许一个；结束后立即刷新；失败时弹提示框。
    ///
    /// - Parameters:
    ///   - title: 进行中时状态栏显示的文案（「正在提交…」）。
    ///   - failureTitle: 失败提示框的标题。
    ///   - body: 实际工作。在主线程上跑，git 调用本身在 GitKit 里离开主线程。
    func perform(
        _ title: String,
        kind: RepositoryActivity.Kind = .other,
        cancellable: Bool = false,
        failureTitle: String,
        _ body: @escaping () async throws -> Void
    ) {
        guard activity == nil else {
            onNotice?(String(localized: "请等待当前操作完成"), .info)
            return
        }
        activity = RepositoryActivity(kind: kind, title: title, cancellable: cancellable)
        Self.operationLog.info("begin: \(title, privacy: .public)")
        // U31：可取消的网络操作先记下开始时的样子，取消后对照着如实报告做到了哪一步。
        let before = cancellable ? SyncSnapshot(status: status, operation: operationState) : nil
        let started = ContinuousClock.now
        activityTask = Task { [weak self] in
            var outcome: OperationCompletion = .succeeded
            do {
                try await body()
                Self.operationLog.info("done: \(title, privacy: .public)")
            } catch is CancellationError {
                Self.operationLog.info("cancelled: \(title, privacy: .public)")
                outcome = .cancelled
                if let self {
                    let report = await self.cancellationReport(kind: kind, before: before)
                    self.onNotice?(report.text, report.kind)
                }
            } catch {
                Self.operationLog.error("failed: \(title, privacy: .public): \(String(describing: error), privacy: .public)")
                outcome = .failed
                self?.presentFailure(error, title: failureTitle)
            }
            guard let self else { return }
            self.activity = nil
            self.activityTask = nil
            self.refreshAfterWrite()
            self.notifyLongOperationFinished(title: title, outcome: outcome, duration: ContinuousClock.now - started)
        }
    }

    /// 取消的写操作停在了哪一步（U31 / K4）：按 `GitOperationState` 与 ahead / behind 的变化给出实情。
    func cancellationReport(kind: RepositoryActivity.Kind, before: SyncSnapshot?) async -> (text: String, kind: WindowModel.Notice.Kind) {
        guard let before else { return (String(localized: "已取消"), .info) }
        let after = SyncSnapshot(
            status: try? await client.status(in: root),
            operation: await Task.detached { [layout] in layout.flatMap { GitOperationState.detect(gitDirectory: $0.gitDirectory) } }.value
        )
        return Self.describeCancellation(kind: kind, before: before, after: after)
    }

    static func describeCancellation(kind: RepositoryActivity.Kind, before: SyncSnapshot, after: SyncSnapshot) -> (text: String, kind: WindowModel.Notice.Kind) {
        if after.operation != nil, before.operation == nil, let operation = after.operation {
            return (String(localized: "已取消，但远端提交已获取，\(operation.displayName)未完成：可在状态条中继续或中止"), .warning)
        }
        let headMoved = after.head != nil && after.head != before.head
        let newBehind = (after.behind ?? 0) - (before.behind ?? 0)
        switch kind {
        case .pull:
            if headMoved { return (String(localized: "取消时拉取已经完成，当前分支已更新"), .info) }
            if newBehind > 0 { return (String(localized: "已取消：远端的 \(newBehind) 个新提交已获取，尚未合并到当前分支"), .info) }
            return (String(localized: "已取消：没有获取到新内容，当前分支没有改动"), .info)
        case .fetch:
            if newBehind > 0 || after.upstreamChanged(from: before) {
                return (String(localized: "已取消，但远端分支已更新\(newBehind > 0 ? String(localized: "（落后 \(after.behind ?? 0) 个提交）") : "")"), .info)
            }
            return (String(localized: "已取消：远端分支没有更新（可能已下载了部分对象，下次获取会复用）"), .info)
        case .push:
            if let ahead = before.ahead, ahead > 0, after.ahead == 0 {
                return (String(localized: "取消时推送已经完成，远端已是最新"), .info)
            }
            return (String(localized: "已取消：远端没有更新，下次推送会重新上传"), .info)
        case .other:
            return (String(localized: "已取消"), .info)
        }
    }

    /// 外部发起的写操作（内置助手的写工具、命令行审阅确认后的提交）：和 `perform` 一样占用 `activity`
    /// ——状态栏显示进度、与界面里的操作互斥、⌘Q 时 `QuitGuard` 算它「正在跑」并可中断——但结果与错误
    /// 交回调用方（由助手 / 审阅面板自己呈现），不弹失败框。结束后刷新。
    ///
    /// 已有操作在跑时抛 `ExternalWriteBusy`，调用方提示「稍后再试」，不排队。
    func performExternal<T: Sendable>(_ title: String, _ body: @escaping @MainActor () async throws -> T) async throws -> T {
        guard activity == nil else { throw ExternalWriteBusy(activity: activity?.title ?? "") }
        activity = RepositoryActivity(kind: .other, title: title, cancellable: false)
        Self.operationLog.info("begin (external): \(title, privacy: .public)")
        let work = Task { @MainActor in try await body() }
        // `cancelForQuit()` 取消的是 `activityTask`：转给真正干活的任务。
        activityTask = Task { @MainActor in
            await withTaskCancellationHandler { _ = await work.result } onCancel: { work.cancel() }
        }
        defer {
            activity = nil
            activityTask = nil
            refreshAfterWrite()
        }
        do {
            let value = try await withTaskCancellationHandler { try await work.value } onCancel: { work.cancel() }
            Self.operationLog.info("done (external): \(title, privacy: .public)")
            return value
        } catch {
            Self.operationLog.error("failed (external): \(title, privacy: .public): \(String(describing: error), privacy: .public)")
            throw error
        }
    }

    /// 取消正在执行的可取消操作（终止 git 进程组）。
    func cancelActivity() {
        guard activity?.cancellable == true else { return }
        activityTask?.cancel()
    }

    /// 用户确认退出：不管能不能取消都中断当前操作（App 马上要退出，进程组反正会被带走）。
    func cancelForQuit() {
        activityTask?.cancel()
        backgroundFetchTask?.cancel()
    }

    func presentFailure(_ error: any Error, title: String) {
        let (message, detail) = GitErrorPresentation.alertText(for: error)
        var recovery: RepositoryAlert.Recovery?
        if let gitError = error as? GitError, case .commandFailed(let failure) = gitError {
            switch failure.reason {
            case .lockFileExists:
                recovery = GitErrorPresentation.lockFilePath(in: failure.stderr).map(RepositoryAlert.Recovery.removeLockFile)
            case .authenticationFailed:
                recovery = .openAccountSettings
            case .identityUnknown:
                // 不弹原始的「Please tell me who you are」：直接给设置身份的弹窗，设置后用户自己重试。
                if let request = onRequestIdentity {
                    identityConfirmed = false
                    request(nil)
                    return
                }
            default:
                break
            }
        }
        alert = RepositoryAlert(title: title, message: message, detail: detail, recovery: recovery)
    }

    /// 删除残留的锁文件（提示框里的「删除锁文件」）。只删以 `.lock` 结尾、位于本仓库 git 目录里的文件。
    func removeLockFile(_ path: String) {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let gitDirectories = [layout?.gitDirectory, layout?.commonDirectory].compactMap { $0?.standardizedFileURL.path }
        guard url.pathExtension == "lock", gitDirectories.contains(where: { url.path.hasPrefix($0 + "/") }) else {
            onNotice?(String(localized: "锁文件不在此仓库的 git 目录中，未删除：\(path)"), .warning)
            return
        }
        do {
            try FileManager.default.removeItem(at: url)
            onNotice?(String(localized: "已删除锁文件，可以重试刚才的操作"), .success)
        } catch CocoaError.fileNoSuchFile {
            onNotice?(String(localized: "锁文件已不存在，可直接重试"), .info)
        } catch {
            onNotice?(String(localized: "删除锁文件失败：\(error.localizedDescription)"), .warning)
        }
        refreshAfterWrite()
    }

    /// 需要凭据的操作：开会话 → 跑 → 按结果结束会话（成功则保存勾选的凭据，认证失败则通知 provider）。
    ///
    /// 网络命令都从这里拿 `GitNetworkOptions`（askpass 环境 + 是否跳过用户的 credential helper）。
    /// - Parameter remoteURLs: 这次会连的 remote 地址；`nil` 表示全部 remote（`fetch --all`）。
    ///   用来判断「账号优先」：都匹配到 uGit 账号时跳过用户的 credential helper。
    func withCredentials<T>(interactive: Bool = true, remoteURLs: [String]? = nil, _ body: (GitNetworkOptions) async throws -> T) async throws -> T {
        let session = credentials.beginSession(
            repository: root,
            remoteURLs: remoteURLs ?? remotes.map(\.url),
            ownerWindowID: windowID,
            allowsInteraction: interactive
        )
        var options = session.networkOptions
        options.progress = { [weak self] progress in
            Task { @MainActor in
                // 操作已经结束（进度回调晚到）就不再写；同样的进度不重复通知。
                guard let self, self.activity != nil, self.activityProgress != progress else { return }
                self.activityProgress = progress
            }
        }
        do {
            let result = try await body(options)
            credentials.endSession(session, outcome: .succeeded)
            return result
        } catch {
            let authFailed = (error as? GitError)?.reason == .authenticationFailed
            credentials.endSession(session, outcome: authFailed ? .authenticationFailed : .failed)
            throw error
        }
    }

    /// merge / rebase / stash 等可能因冲突停下的结果：冲突时提示并切到更改页可见的冲突区。
    func report(_ outcome: GitMergeOutcome, success: String, conflictHint: String) {
        switch outcome {
        case .completed:
            onNotice?(success, .success)
        case .conflicts(let paths):
            onNotice?(String(localized: "\(conflictHint)：\(paths.count) 个文件有冲突，请在「更改」页解决"), .warning)
        }
    }
}

// MARK: - 暂存 / 丢弃 / 忽略

extension RepositoryModel {
    /// 文件勾选框：全部暂存 → 取消暂存；部分或未暂存 → 暂存整个文件。
    func toggleStaging(_ item: ChangeItem) {
        let paths = [item.entry.originalPath, item.path].compactMap { $0 }
        switch ChangesModel.stagingState(of: item.entry) {
        case .on:
            perform(String(localized: "正在取消暂存…"), failureTitle: String(localized: "取消暂存失败")) { [client, root] in
                try await client.unstage(paths: paths, in: root)
            }
        case .part, .off:
            perform(String(localized: "正在暂存…"), failureTitle: String(localized: "暂存失败")) { [client, root] in
                try await client.stage(paths: [item.path], in: root)
            }
        }
    }

    func stage(_ items: [ChangeItem]) {
        let paths = items.map(\.path)
        guard !paths.isEmpty else { return }
        perform(String(localized: "正在暂存…"), failureTitle: String(localized: "暂存失败")) { [client, root] in
            try await client.stage(paths: paths, in: root)
        }
    }

    func unstage(_ items: [ChangeItem]) {
        let paths = items.flatMap { [$0.entry.originalPath, $0.path].compactMap { $0 } }
        guard !paths.isEmpty else { return }
        perform(String(localized: "正在取消暂存…"), failureTitle: String(localized: "取消暂存失败")) { [client, root] in
            try await client.unstage(paths: paths, in: root)
        }
    }

    func stageAll() {
        perform(String(localized: "正在暂存全部…"), failureTitle: String(localized: "暂存失败")) { [client, root] in
            try await client.stageAll(in: root)
        }
    }

    func unstageAll() {
        perform(String(localized: "正在取消暂存全部…"), failureTitle: String(localized: "取消暂存失败")) { [client, root] in
            try await client.unstageAll(in: root)
        }
    }

    /// 按行暂存 / 取消暂存 / 丢弃：用当前 diff 区显示的那份 diff 生成补丁。
    func applyLines(_ lines: Set<GitDiffLineID>, action: LineAction) {
        guard let item = changes.selectedItem,
              case .loaded(.text(let layout)) = changes.diff.state
        else { return }
        // 忽略空白的 diff 生成的补丁对不上真实内容（界面已禁用，这里再兜一层）。
        if let block = layout.lineStagingBlock {
            alert = RepositoryAlert(title: String(localized: "无法按行操作"), message: block.message, detail: nil)
            return
        }
        let direction: GitPatchDirection
        let toIndex: Bool
        switch (action, item.section) {
        case (.stage, .unstaged), (.stage, .untracked):
            direction = .forward; toIndex = true
        case (.unstage, .staged):
            direction = .reverse; toIndex = true
        case (.discard, .unstaged), (.discard, .untracked):
            direction = .reverse; toIndex = false
        default:
            return
        }
        let patch: String
        do {
            guard let built = try GitPatchBuilder.patch(for: layout.file, selecting: lines, direction: direction) else { return }
            patch = built
        } catch {
            alert = RepositoryAlert(title: String(localized: "无法按行操作"), message: Self.patchErrorMessage(error), detail: nil)
            return
        }
        let run = { [weak self] in
            guard let self else { return }
            let (title, failure) = Self.lineActionTitles(action)
            self.perform(title, failureTitle: failure) { [client = self.client, root = self.root] in
                try await client.applyPatch(patch, toIndex: toIndex, reverse: direction == .reverse, in: root)
            }
        }
        if action == .discard {
            let count = lines.count
            let path = item.path
            confirmation = RepositoryConfirmation(
                title: String(localized: "丢弃选中的 \(count) 行改动？"),
                message: String(localized: "工作区里 \(path) 的这些改动会被还原。丢弃前整份文件会备份到废纸篓，10 秒内可在状态栏撤销。"),
                confirmTitle: String(localized: "丢弃"),
                action: { [weak self] in
                    guard let self else { return }
                    let (title, failure) = Self.lineActionTitles(action)
                    self.perform(title, failureTitle: failure) { [weak self, client = self.client, root = self.root] in
                        let backup = try self?.backupBeforeDiscard([path])
                        try await client.applyPatch(patch, toIndex: toIndex, reverse: direction == .reverse, in: root)
                        if let backup { self?.announceDiscard(backup, count: 1) }
                    }
                }
            )
        } else {
            run()
        }
    }

    private static func lineActionTitles(_ action: LineAction) -> (String, String) {
        switch action {
        case .stage: (String(localized: "正在暂存选中的行…"), String(localized: "按行暂存失败"))
        case .unstage: (String(localized: "正在取消暂存选中的行…"), String(localized: "按行取消暂存失败"))
        case .discard: (String(localized: "正在丢弃选中的行…"), String(localized: "按行丢弃失败"))
        }
    }

    private static func patchErrorMessage(_ error: any Error) -> String {
        switch error as? GitPatchError {
        case .binaryFile: String(localized: "二进制文件不能按行操作。")
        case .undecodableText(let path): String(localized: "\(path) 含有非 UTF-8 内容，不能按行操作，请整文件处理。")
        case nil: GitErrorPresentation.message(for: error)
        }
    }

    /// 丢弃文件的改动（先确认）。已跟踪文件还原成暂存区里的样子；未跟踪文件移到废纸篓。
    func confirmDiscard(_ items: [ChangeItem]) {
        let targets = items.filter { $0.section == .unstaged || $0.section == .untracked }
        guard !targets.isEmpty else { return }
        let title = targets.count == 1
            ? String(localized: "丢弃「\(targets[0].path)」的改动？")
            : String(localized: "丢弃 \(targets.count) 个文件的改动？")
        let hasUntracked = targets.contains { $0.section == .untracked }
        confirmation = RepositoryConfirmation(
            title: title,
            message: hasUntracked
                ? String(localized: "未暂存的改动会被还原、未跟踪的文件会被删除；丢弃前这些文件会备份到废纸篓，10 秒内可在状态栏撤销。已暂存的部分不受影响。")
                : String(localized: "未暂存的改动会被还原；丢弃前这些文件会备份到废纸篓，10 秒内可在状态栏撤销。已暂存的部分不受影响。"),
            confirmTitle: String(localized: "丢弃"),
            action: { [weak self] in self?.discard(targets) }
        )
    }

    /// 丢弃全部未暂存与未跟踪的改动（先确认）。
    func confirmDiscardAll() {
        let items = changes.sections.filter { $0.kind == .unstaged || $0.kind == .untracked }.flatMap(\.items)
        confirmDiscard(items)
    }

    private func discard(_ items: [ChangeItem]) {
        let tracked = items.filter { $0.section == .unstaged }.map(\.path)
        let untrackedPaths = items.filter { $0.section == .untracked }.map(\.path)
        perform(String(localized: "正在丢弃改动…"), failureTitle: String(localized: "丢弃失败")) { [weak self, client, root] in
            // 先备份（U10）：备份失败就不丢弃，错误照常弹出。
            let backup = try self?.backupBeforeDiscard(tracked + untrackedPaths)
            try await client.discardWorkingTreeChanges(paths: tracked, in: root)
            for path in untrackedPaths {
                try FileManager.default.removeItem(at: root.appendingPathComponent(path))
            }
            if let backup { self?.announceDiscard(backup, count: items.count) }
        }
    }

    /// 丢弃前把工作区里这些文件备份到废纸篓（U10）。
    func backupBeforeDiscard(_ paths: [String]) throws -> DiscardBackup? {
        try DiscardBackup.make(root: root, paths: paths, trash: trashItem)
    }

    private func announceDiscard(_ backup: DiscardBackup, count: Int) {
        lastDiscardBackup = backup
        let text = count == 1
            ? String(localized: "已丢弃改动，备份在废纸篓「\(backup.folder.lastPathComponent)」")
            : String(localized: "已丢弃 \(count) 个文件的改动，备份在废纸篓「\(backup.folder.lastPathComponent)」")
        onActionNotice?(text, .undoDiscard(backup.id))
    }

    /// 撤销最近一次丢弃：把备份的文件拷回工作区。
    func undoDiscard(_ id: UUID) {
        guard let backup = lastDiscardBackup, backup.id == id else {
            onNotice?(String(localized: "此次丢弃已无法撤销，备份在废纸篓中"), .warning)
            return
        }
        perform(String(localized: "正在撤销丢弃…"), failureTitle: String(localized: "撤销丢弃失败")) { [weak self] in
            try backup.restore()
            self?.lastDiscardBackup = nil
            self?.onNotice?(String(localized: "已恢复 \(backup.files.count) 个文件"), .success)
        }
    }

    /// 把规则追加到仓库根的 `.gitignore`。
    func ignore(pattern: String) {
        ignore(patterns: [pattern])
    }

    /// 把多条规则追加到仓库根的 `.gitignore`（多选「忽略」）。
    func ignore(patterns: [String]) {
        guard !patterns.isEmpty else { return }
        let url = root.appendingPathComponent(".gitignore")
        do {
            let existing = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
            let updated = patterns.reduce(existing) { GitIgnoreRule.appending($1, to: $0) }
            if updated != existing {
                try updated.write(to: url, atomically: true, encoding: .utf8)
            }
            onNotice?(patterns.count == 1
                      ? String(localized: "已把 \(patterns[0]) 加入 .gitignore")
                      : String(localized: "已把 \(patterns.count) 条规则加入 .gitignore"), .success)
            refreshAfterWrite()
        } catch {
            presentFailure(error, title: String(localized: "无法写入 .gitignore"))
        }
    }

    // MARK: 打开文件

    func reveal(path: String) {
        revealInFinder([fileURL(path)])
    }

    /// 用默认应用打开（冲突文件即「用编辑器打开」）。
    func openFile(path: String) {
        NSWorkspace.shared.open(root.appendingPathComponent(path))
    }
}

// MARK: - 提交

/// 一次提交的 `git commit` 参数（纯值，可单测）。
struct CommitParameters: Equatable {
    var message: String
    var amend: Bool
    var signoff: Bool
    var allowEmpty: Bool
    var noVerify: Bool
}

extension RepositoryModel {
    var canCommit: Bool {
        let draft = changes.draft
        guard !isBusy, !draft.summary.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        // 冲突文件里还有标记（或要手动处理）时不能提交；标记都清掉的文件提交前自动暂存（同 Desktop）。
        let conflicts = changes.conflictSummary
        if !conflicts.allReady { return false }
        if draft.amend { return status?.branch.oid != nil && conflicts.files == 0 }
        // 「允许空提交」打开时没有暂存的改动也能提交（`--allow-empty`）。
        return changes.sections.contains { $0.kind == .staged } || !conflicts.readyPaths.isEmpty
            || operationState?.kind == .merge || draft.allowEmpty
    }

    /// 这次提交交给 `git commit` 的参数：说明来自草稿；amend / 跳过钩子 / 允许空提交是草稿上的本次选项，
    /// Signed-off-by 是 App 级偏好（`commitSignoff`）。
    var commitParameters: CommitParameters {
        let draft = changes.draft
        return CommitParameters(
            message: GitCommitMessage.compose(summary: draft.summary, description: draft.body, coAuthors: draft.coAuthors),
            amend: draft.amend,
            signoff: commitSignoff,
            allowEmpty: draft.allowEmpty,
            noVerify: draft.skipHooks
        )
    }

    func commit() {
        let parameters = commitParameters
        let amend = parameters.amend
        // 冲突标记已清空、还没暂存的文件：先暂存为已解决，再提交（合并进行中从提交框提交时）。
        let resolved = changes.conflictSummary.readyPaths
        perform(amend ? String(localized: "正在修改上一次提交…") : String(localized: "正在提交…"),
                failureTitle: String(localized: "提交失败")) { [weak self, client, root] in
            // 提交前确认身份：git 没配置时会拿系统用户名和主机名拼一个署名照样提交，事后才发现不对。
            if self?.identityConfirmed == false {
                let hasIdentity = (try? await client.hasExplicitIdentity(in: root)) ?? true
                guard let self else { return }
                guard hasIdentity else {
                    guard let request = self.onRequestIdentity else { throw GitIdentityMissing() }
                    request { [weak self] in self?.commit() }
                    return
                }
                self.identityConfirmed = true
            }
            try await client.markResolved(paths: resolved, in: root)
            let sha = try await client.commit(message: parameters.message, amend: parameters.amend, allowEmpty: parameters.allowEmpty,
                                              signoff: parameters.signoff, noVerify: parameters.noVerify, in: root)
            guard let self else { return }
            self.changes.draft.reset()
            self.onNotice?(String(localized: "已提交 \(String(sha.prefix(7)))"), .success)
        }
    }

    /// 勾选 / 取消「修改上一次提交」：打开时编辑区为空则填入 HEAD 的说明。
    func setAmend(_ amend: Bool) {
        let draft = changes.draft
        draft.amend = amend
        guard amend else {
            if draft.loadedFromHead { draft.reset(keepingCommitOptions: true) }
            return
        }
        guard draft.isEmpty else { return }
        Task { [weak self, client, root] in
            guard let message = try? await client.headMessage(in: root), let self else { return }
            let draft = self.changes.draft
            guard draft.amend, draft.isEmpty else { return }
            let parts = GitCommitMessage.split(message)
            draft.loadedFromHead = true
            draft.summary = parts.summary
            draft.body = parts.description
            draft.coAuthors = parts.coAuthors
        }
    }
}

// MARK: - 分支

extension RepositoryModel {
    var currentBranchName: String? { status?.branch.branchName }

    /// 工作区是否有任何改动（含未跟踪、冲突）。
    var hasLocalChanges: Bool {
        status?.hasLocalChanges ?? false
    }

    func createBranch(_ name: String, startPoint: String?, checkout: Bool) {
        perform(String(localized: "正在创建分支…"), failureTitle: String(localized: "创建分支失败")) { [weak self, client, root] in
            try await client.createBranch(name, startPoint: startPoint, checkout: checkout, in: root)
            self?.onNotice?(checkout ? String(localized: "已创建并切换到 \(name)") : String(localized: "已创建分支 \(name)"), .success)
        }
    }

    func renameBranch(_ branch: GitBranch, to newName: String) {
        perform(String(localized: "正在重命名分支…"), failureTitle: String(localized: "重命名分支失败")) { [client, root] in
            try await client.renameBranch(branch.name, to: newName, in: root)
        }
    }

    /// 删除本地分支；`alsoRemote` 时一并删除它的上游远端分支。
    /// 删的是当前分支时（「分支 ▸ 删除…」，同 Desktop）先切到 `switchingTo`（默认分支），改动随 `git switch` 带过去。
    func deleteBranch(_ branch: GitBranch, force: Bool, alsoRemote: Bool, switchingTo fallback: GitBranch? = nil) {
        let remoteTarget = alsoRemote ? branch.upstream.flatMap(splitRemoteBranch) : nil
        perform(String(localized: "正在删除分支…"), kind: remoteTarget == nil ? .other : .push, failureTitle: String(localized: "删除分支失败")) { [weak self, client, root] in
            if branch.isHead, let fallback {
                switch fallback.kind {
                case .local:
                    if let self { try await self.switchLocalBranch(fallback.name) } else { try await client.switchBranch(fallback.name, in: root) }
                case .remote(let remote):
                    try await client.switchToRemoteBranch(remote: remote, branch: fallback.name, in: root)
                }
            }
            try await client.deleteBranch(branch.name, force: force, in: root)
            if let target = remoteTarget, let self {
                try await self.withCredentials(remoteURLs: self.remoteURLs(named: target.0)) { options in
                    try await client.deleteRemoteBranch(remote: target.0, branch: target.1, options: options, in: root)
                }
            }
            self?.onNotice?(String(localized: "已删除分支 \(branch.name)"), .success)
        }
    }

    func deleteRemoteBranch(_ branch: GitBranch) {
        guard case .remote(let remote) = branch.kind else { return }
        perform(String(localized: "正在删除远端分支…"), kind: .push, cancellable: true, failureTitle: String(localized: "删除远端分支失败")) { [weak self, client, root] in
            guard let self else { return }
            try await self.withCredentials(remoteURLs: self.remoteURLs(named: remote)) { options in
                try await client.deleteRemoteBranch(remote: remote, branch: branch.name, options: options, in: root)
            }
            self.onNotice?(String(localized: "已删除远端分支 \(branch.displayName)"), .success)
        }
    }

    /// 分支页选中的分支，按列表里的顺序。
    var selectedBranches: [GitBranch] {
        let refs = branchesPage.selectedRefs
        return branchesPage.sections(branches: branches, filter: "").flatMap(\.branches).filter { refs.contains($0.refName) }
    }

    /// 多选里能删的：当前分支和在别的工作树里检出的 git 不让删，先排除。
    func deletableBranches(_ branches: [GitBranch]) -> [GitBranch] {
        branches.filter { !$0.isHead && worktreeCheckingOut($0) == nil }
    }

    /// 一起删多个分支：一个失败不影响其余，最后列出没删成的和原因。远端分支每个 remote 一次推送，
    /// 只删仍指向列表里那个提交的（`--force-with-lease`），被拒的再逐个推一次拿原因。
    func deleteBranches(_ branches: [GitBranch], force: Bool) {
        let targets = deletableBranches(branches)
        guard !targets.isEmpty else { return }
        let local = targets.filter { !$0.isRemote }
        let remotes = Dictionary(grouping: targets.filter(\.isRemote)) { branch -> String in
            if case .remote(let remote) = branch.kind { remote } else { "" }
        }
        let failureTitle = String(localized: "部分分支没有删除")
        perform(String(localized: "正在删除 \(targets.count) 个分支…"), kind: remotes.isEmpty ? .other : .push, failureTitle: failureTitle) { [weak self, client, root] in
            var failures: [(name: String, error: any Error)] = []
            for branch in local {
                do {
                    try await client.deleteBranch(branch.name, force: force, in: root)
                } catch let error where !(error is CancellationError) {
                    failures.append((branch.displayName, error))
                }
            }
            for (remote, group) in remotes.sorted(by: { $0.key < $1.key }) {
                guard let self else { return }
                let urls = self.remoteURLs(named: remote)
                do {
                    let retry = try await self.withCredentials(remoteURLs: urls) { options in
                        try await client.deleteRemoteBranchesForCleanup(
                            remote: remote, branches: group.map { ($0.name, $0.sha) }, options: options, in: root).retry
                    }
                    for branch in group where retry.contains(branch.name) {
                        do {
                            try await self.withCredentials(remoteURLs: urls) { options in
                                try await client.deleteRemoteBranchForCleanup(remote: remote, branch: branch.name, expecting: branch.sha,
                                                                              options: options, in: root)
                            }
                        } catch let error where !(error is CancellationError) {
                            failures.append((branch.displayName, error))
                        }
                    }
                } catch let error where !(error is CancellationError) {
                    // 连不上 / 认证失败：这个 remote 上的都没删。
                    failures += group.map { ($0.displayName, error) }
                }
            }
            guard let self else { return }
            let deleted = targets.count - failures.count
            if failures.isEmpty {
                self.onNotice?(String(localized: "已删除 \(deleted) 个分支"), .success)
            } else {
                self.alert = RepositoryAlert(
                    title: failureTitle,
                    message: String(localized: "已删除 \(deleted) 个，\(failures.count) 个没有删除。"),
                    detail: failures.map { "\($0.name)\n\(GitErrorPresentation.message(for: $0.error))" }.joined(separator: "\n\n"))
            }
        }
    }

    /// 某个 remote 的地址（给 `withCredentials` 判断账号优先）；没有这个 remote 时为空。
    func remoteURLs(named name: String) -> [String] {
        remotes.filter { $0.name == name }.map(\.url)
    }

    /// `origin/feature/x` → (`origin`, `feature/x`)，按已知 remote 名取最长匹配。
    func splitRemoteBranch(_ upstream: String) -> (String, String)? {
        let remote = remoteNames.filter { upstream.hasPrefix($0 + "/") }.max { $0.count < $1.count }
        guard let remote else { return nil }
        return (remote, String(upstream.dropFirst(remote.count + 1)))
    }

    /// 切换分支。工作区有改动时先问用户带走还是留下。
    func requestSwitch(to target: BranchSwitchTarget) {
        if case .local(let name) = target, name == currentBranchName { return }
        if hasLocalChanges {
            branchDialog = .switchWithChanges(target: target)
        } else {
            switchBranch(to: target, changes: nil)
        }
    }

    func switchBranch(to target: BranchSwitchTarget, changes policy: BranchSwitchChangesPolicy?) {
        let from = currentBranchName ?? String(localized: "分离头指针")
        perform(String(localized: "正在切换到 \(target.displayName)…"), failureTitle: String(localized: "切换分支失败")) { [weak self, client, root] in
            var stash: String?
            if let policy {
                let message = policy == .bring
                    ? "uGit: 带到 \(target.localName) 的改动"
                    : "uGit: 留在 \(from) 的改动"
                stash = try await client.stashPush(message: message, in: root)
            }
            do {
                switch target {
                case .local(let name):
                    if let self { try await self.switchLocalBranch(name) } else { try await client.switchBranch(name, in: root) }
                case .remote(let remote, let branch): try await client.switchToRemoteBranch(remote: remote, branch: branch, in: root)
                }
            } catch {
                // 切换失败：把刚储藏的改动放回来。
                if let stash { _ = try? await client.stashPop(sha: stash, in: root) }
                throw error
            }
            guard let self else { return }
            switch (policy, stash) {
            case (.bring, let sha?):
                let outcome = try await client.stashPop(sha: sha, in: root)
                if case .conflicts = outcome {
                    self.report(outcome, success: "", conflictHint: String(localized: "已切换到 \(target.localName)，但带入的改动与该分支冲突（改动仍保存在储藏中）"))
                } else {
                    self.onNotice?(String(localized: "已切换到 \(target.localName)，改动已一并带入"), .success)
                }
            case (.leave, .some):
                self.onNotice?(String(localized: "已切换到 \(target.localName)，原来的改动已储藏（可在「储藏」页恢复）"), .success)
            default:
                self.onNotice?(String(localized: "已切换到 \(target.localName)"), .success)
            }
        }
    }

    func merge(_ branch: GitBranch) {
        let name = branch.displayName
        perform(String(localized: "正在合并 \(name)…"), failureTitle: String(localized: "合并失败")) { [weak self, client, root] in
            let outcome = try await client.merge(name, in: root)
            self?.report(outcome, success: String(localized: "已把 \(name) 合并到当前分支"), conflictHint: String(localized: "合并 \(name) 未完成"))
        }
    }

    func squashMerge(_ branch: GitBranch) {
        let name = branch.displayName
        perform(String(localized: "正在压缩合并 \(name)…"), failureTitle: String(localized: "压缩合并失败")) { [weak self, client, root] in
            let outcome = try await client.squashMerge(name, in: root)
            guard let self else { return }
            if case .completed = outcome {
                let draft = self.changes.draft
                if draft.isEmpty {
                    draft.summary = "Squash merge \(name)"
                }
                self.onNotice?(String(localized: "已把 \(name) 的改动压缩进暂存区，填写提交说明后提交"), .success)
            } else {
                self.report(outcome, success: "", conflictHint: String(localized: "压缩合并 \(name) 未完成"))
            }
        }
    }

    func rebase(onto branch: GitBranch) {
        let name = branch.displayName
        perform(String(localized: "正在变基到 \(name)…"), failureTitle: String(localized: "变基失败")) { [weak self, client, root] in
            let outcome = try await client.rebase(onto: name, in: root)
            self?.report(outcome, success: String(localized: "已把当前分支变基到 \(name)"), conflictHint: String(localized: "变基未完成"))
        }
    }
}

// MARK: - 冲突与进行中的操作

extension RepositoryModel {
    func resolveConflict(_ item: ChangeItem, side: GitConflictSide) {
        guard case .unmerged(let kind) = item.entry.kind else { return }
        perform(String(localized: "正在解决冲突…"), failureTitle: String(localized: "解决冲突失败")) { [client, root] in
            try await client.resolveConflict(path: item.path, side: side, kind: kind, in: root)
        }
    }

    /// 标记为已解决（按工作区现在的内容暂存）。文件里还有冲突标记时先确认（`confirmed` 是确认后的那一次）。
    func markResolved(_ items: [ChangeItem], confirmed: Bool = false) {
        let remaining = items.reduce(0) { $0 + changes.conflictProgress(for: $1.path).remainingMarkers }
        if remaining > 0, !confirmed {
            let markedFiles = items.filter { changes.conflictProgress(for: $0.path).remainingMarkers > 0 }.count
            confirmation = RepositoryConfirmation(
                title: markedFiles == 1
                    ? String(localized: "文件里还有 \(remaining) 处冲突标记，仍标记为已解决？")
                    : String(localized: "\(markedFiles) 个文件里还有 \(remaining) 处冲突标记，仍标记为已解决？"),
                message: String(localized: "文件会按现在的内容（连同冲突标记）加入暂存区。"),
                confirmTitle: String(localized: "标记为已解决"),
                action: { [weak self] in self?.markResolved(items, confirmed: true) }
            )
            return
        }
        let paths = items.map(\.path)
        perform(String(localized: "正在标记为已解决…"), failureTitle: String(localized: "标记失败")) { [client, root] in
            try await client.markResolved(paths: paths, in: root)
        }
    }

    /// 用 `git mergetool` 打开（只有配置了 `merge.tool` 才有意义）。工具关闭前操作一直进行中。
    func openInMergeTool(_ item: ChangeItem) {
        perform(String(localized: "正在等待合并工具…"), cancellable: true, failureTitle: String(localized: "合并工具运行失败")) { [client, root] in
            try await client.runner.run(["mergetool", "--no-prompt", "--", item.path], in: root)
        }
    }

    /// 状态条的「继续」/「提交合并」能不能按：每个冲突文件都没有标记了（或已经没有冲突）。
    var canContinueOperation: Bool {
        operationState != nil && !isBusy && changes.conflictSummary.allReady
    }

    /// 继续进行中的操作：先把冲突标记已清空的文件暂存为已解决（同 Desktop），再 `--continue` / 提交合并。
    func continueOperation() {
        guard let state = operationState else { return }
        let conflicts = changes.conflictSummary
        if let reason = conflicts.blockReason {
            onNotice?(reason, .warning)
            return
        }
        let resolved = conflicts.readyPaths
        perform(String(localized: "正在继续…"), failureTitle: String(localized: "无法继续")) { [weak self, client, root] in
            try await client.markResolved(paths: resolved, in: root)
            let outcome = try await client.continueOperation(state.kind, in: root)
            if state.kind == .merge { self?.changes.draft.reset() }
            self?.report(outcome, success: String(localized: "已完成"), conflictHint: String(localized: "下一步又遇到冲突"))
        }
    }

    func skipRebaseStep() {
        perform(String(localized: "正在跳过当前提交…"), failureTitle: String(localized: "跳过失败")) { [weak self, client, root] in
            let outcome = try await client.skipRebaseCommit(in: root)
            self?.report(outcome, success: String(localized: "已跳过"), conflictHint: String(localized: "下一步又遇到冲突"))
        }
    }

    func confirmAbortOperation() {
        guard let state = operationState else { return }
        confirmation = RepositoryConfirmation(
            title: String(localized: "中止\(state.displayName)？"),
            message: String(localized: "仓库会回到开始\(state.displayName)之前的状态，已解决的冲突会丢失。"),
            confirmTitle: String(localized: "中止"),
            action: { [weak self] in
                self?.perform(String(localized: "正在中止…"), failureTitle: String(localized: "中止失败")) { [weak self, client = self?.client, root = self?.root] in
                    guard let client, let root else { return }
                    try await client.abortOperation(state.kind, in: root)
                    self?.changes.draft.reset()
                    self?.onNotice?(String(localized: "已中止\(state.displayName)"), .info)
                }
            }
        )
    }
}

extension GitOperationState {
    /// 「合并」「变基」……
    var displayName: String {
        switch kind {
        case .merge: String(localized: "合并")
        case .rebase: String(localized: "变基")
        case .cherryPick: String(localized: "拣选")
        case .revert: String(localized: "还原提交")
        }
    }
}

// MARK: - Stash（应用 / 恢复 / 删除；新建储藏的入口在 `+Stash`）

extension RepositoryModel {
    func applyStash(_ entry: GitStashEntry, pop: Bool) {
        perform(pop ? String(localized: "正在恢复并删除储藏…") : String(localized: "正在应用储藏…"), failureTitle: String(localized: "应用储藏失败")) { [weak self, client, root] in
            let outcome = pop ? try await client.stashPop(sha: entry.sha, in: root) : try await client.stashApply(sha: entry.sha, in: root)
            self?.report(outcome, success: pop ? String(localized: "已恢复并删除储藏") : String(localized: "已应用储藏"),
                         conflictHint: String(localized: "应用储藏时有冲突（储藏仍然保留）"))
        }
    }

    func confirmDropStash(_ entry: GitStashEntry) {
        confirmation = RepositoryConfirmation(
            title: String(localized: "删除此储藏？"),
            message: String(localized: "「\(entry.displayMessage)」里的改动会永久丢失。"),
            confirmTitle: String(localized: "删除"),
            action: { [weak self] in
                self?.perform(String(localized: "正在删除储藏…"), failureTitle: String(localized: "删除储藏失败")) { [client = self?.client, root = self?.root] in
                    guard let client, let root else { return }
                    try await client.stashDrop(sha: entry.sha, in: root)
                }
            }
        )
    }
}

/// 写操作开始 / 取消时的仓库样子（U31：取消后对照着报告做到哪一步）。
nonisolated struct SyncSnapshot: Equatable {
    var head: String?
    var upstream: String?
    var ahead: Int?
    var behind: Int?
    var operation: GitOperationState?

    init(head: String? = nil, upstream: String? = nil, ahead: Int? = nil, behind: Int? = nil, operation: GitOperationState? = nil) {
        self.head = head
        self.upstream = upstream
        self.ahead = ahead
        self.behind = behind
        self.operation = operation
    }

    init(status: GitStatus?, operation: GitOperationState?) {
        self.init(head: status?.branch.oid, upstream: status?.branch.upstream,
                  ahead: status?.branch.aheadBehind?.ahead, behind: status?.branch.aheadBehind?.behind, operation: operation)
    }

    func upstreamChanged(from before: SyncSnapshot) -> Bool {
        (ahead, behind) != (before.ahead, before.behind)
    }
}

/// 写操作怎么结束的（长操作完成通知用）。
enum OperationCompletion: Equatable {
    case succeeded, failed, cancelled
}

/// 仓库里已有写操作在跑，外部写操作不排队。
nonisolated struct ExternalWriteBusy: Error, CustomStringConvertible {
    var activity: String
    var description: String {
        activity.isEmpty
            ? String(localized: "uGit 中此仓库正在执行其他操作，请稍后再试")
            : String(localized: "uGit 中此仓库正在执行「\(activity)」，完成后再试")
    }
}
