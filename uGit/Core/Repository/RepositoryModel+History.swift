import AppKit
import Foundation
import GitKit

/// 改写历史 / reset / 拣选之后的撤销记录（状态栏 10 秒「撤销」，照 M4 丢弃撤销的做法）。
///
/// 撤销 = 回到操作前的 HEAD：reset 按原模式反着来（soft → soft、mixed → mixed、hard → keep），
/// 改写历史与拣选用 `reset --keep`（工作区里和它冲突的本地改动会让 git 拒绝，不会悄悄覆盖）。
struct HistoryUndo: Equatable {
    let id = UUID()
    /// 「已撤销 squash」里的动作名。
    var title: String
    /// 操作时所在的分支（nil = 分离头指针）；撤销时分支变了就不做。
    var branch: String?
    var originalHEAD: String
    /// 操作完成后的 HEAD；撤销时 HEAD 已经又动过（又提交了 / 拉取了）就不做，免得把新工作一起撤掉。
    var resultHEAD: String
    var mode: GitResetMode
    /// 「撤销上一次提交」填回编辑区的标题：再撤销（回到原提交）时编辑区还是它就清掉，免得同一份说明留着。
    var restoredSummary: String?
}

/// 历史页右键 / 拖拽里「改写历史」的种类（已推送检查与提示文案用）。
enum HistoryRewriteKind: Equatable {
    case reorder, squash, reword

    var title: String {
        switch self {
        case .reorder: String(localized: "重排提交")
        case .squash: String(localized: "压缩提交")
        case .reword: String(localized: "修改提交说明")
        }
    }
}

extension RepositoryModel {
    /// 能不能对历史动手：没有操作在跑、也没有停在中途的 merge / rebase。
    var canRewriteHistory: Bool { !isBusy && operationState == nil }

    // MARK: - reset

    /// 「重置到此提交」：soft / mixed 一次确认；hard 两次确认，写清丢什么、什么能找回。
    func requestReset(to commit: GitCommit, mode: GitResetMode) {
        let branch = currentBranchName ?? String(localized: "分离头指针")
        switch mode {
        case .soft, .keep:
            confirmation = RepositoryConfirmation(
                title: String(localized: "把 \(branch) 软重置到 \(commit.shortSHA)？"),
                message: String(localized: "之后的提交会从分支上撤下，它们的改动保留在暂存区，工作区不变。10 秒内可在状态栏撤销，之后也能从 reflog 找回。"),
                confirmTitle: String(localized: "软重置"),
                action: { [weak self] in self?.reset(to: commit, mode: .soft) }
            )
        case .mixed:
            confirmation = RepositoryConfirmation(
                title: String(localized: "把 \(branch) 重置到 \(commit.shortSHA)？"),
                message: String(localized: "之后的提交会从分支上撤下，它们的改动以未暂存状态留在工作区。10 秒内可在状态栏撤销，之后也能从 reflog 找回。"),
                confirmTitle: String(localized: "重置"),
                action: { [weak self] in self?.reset(to: commit, mode: .mixed) }
            )
        case .hard:
            let dirty = hasTrackedChanges
            confirmation = RepositoryConfirmation(
                title: String(localized: "把 \(branch) 硬重置到 \(commit.shortSHA)？"),
                message: (dirty
                    ? String(localized: "工作区和暂存区会恢复为该提交的状态。未提交的改动会先存入储藏（可在「储藏」页找回）；")
                    : String(localized: "工作区和暂存区会恢复为该提交的状态；"))
                    + String(localized: "之后的提交从分支上撤下（10 秒内可撤销，之后只能从 reflog 找回）。未跟踪的文件不受影响。"),
                confirmTitle: String(localized: "继续…"),
                action: { [weak self] in self?.confirmHardResetAgain(commit, dirty: dirty) }
            )
        }
    }

    private func confirmHardResetAgain(_ commit: GitCommit, dirty: Bool) {
        confirmation = RepositoryConfirmation(
            title: String(localized: "再确认一次：硬重置到 \(commit.shortSHA)"),
            message: (dirty
                ? String(localized: "未提交的改动会先存入储藏「uGit: 硬重置到 \(commit.shortSHA) 之前的改动」，需要到「储藏」页手动恢复。")
                : String(localized: "工作区目前没有未提交的改动。"))
                + String(localized: "被撤下的提交 10 秒内可在状态栏撤销，之后只能用 git reflog 找回；reflog 默认只保留 90 天，过期并被 gc 清理后无法恢复。"),
            confirmTitle: String(localized: "硬重置"),
            action: { [weak self] in self?.reset(to: commit, mode: .hard) }
        )
    }

    /// 已跟踪文件有改动（不算未跟踪，`reset --hard` 不碰它们）。
    var hasTrackedChanges: Bool {
        status?.entries.contains { entry in
            switch entry.kind {
            case .untracked, .ignored: false
            default: true
            }
        } ?? false
    }

    func reset(to commit: GitCommit, mode: GitResetMode) {
        let branch = currentBranchName
        perform(String(localized: "正在重置到 \(commit.shortSHA)…"), failureTitle: String(localized: "重置失败")) { [weak self, client, root] in
            guard let original = try await client.headSHA(in: root) else { return }
            var stashed: String?
            if mode == .hard {
                stashed = try await client.snapshotWorkingTree(message: "uGit: 硬重置到 \(commit.shortSHA) 之前的改动", in: root)
            }
            try await client.reset(to: commit.sha, mode: mode, in: root)
            let undoMode: GitResetMode = switch mode {
            case .soft: .soft
            case .mixed: .mixed
            case .hard, .keep: .keep
            }
            let text = stashed == nil
                ? String(localized: "已重置到 \(commit.shortSHA)")
                : String(localized: "已重置到 \(commit.shortSHA)，原来的改动已存进储藏")
            self?.offerUndo(HistoryUndo(title: String(localized: "重置"), branch: branch, originalHEAD: original, resultHEAD: commit.sha, mode: undoMode),
                            text: text)
        }
    }

    // MARK: - amend / 定位

    /// 「修改最新提交」：切到更改页并勾上 amend（编辑区为空时填入 HEAD 的说明）。
    func amendLatestCommit() {
        onRequestSection?(.changes)
        setAmend(true)
    }

    /// 「在历史中查看」：切到历史页并选中这个提交（「没有本地改动」页的「最近提交」用；提交来自历史列表本身）。
    func showInHistory(_ commit: GitCommit) {
        ensureHistoryLoaded()
        history.select(sha: commit.sha, repository: root, client: client)
        onRequestSection?(.history)
    }

    /// ⌘K 选中一个提交：切到历史页，列表还没翻到它时按 ⌘K 索引里的位置一次读到那里，再选中（表格滚动跟随）。
    /// 不在当前分支的历史里（tag 指向别的分支等）时提示，返回前不改选中。
    func showCommitInHistory(sha: String) {
        onRequestSection?(.history)
        ensureHistoryLoaded()
        let position = paletteIndex.snapshot?.commitPositions[sha]
        Task { [weak self] in
            guard let self else { return }
            await self.history.waitForCurrentPage()
            if !self.history.commits.contains(where: { $0.sha == sha }), let position {
                await self.history.loadThrough(count: position + 1, repository: self.root, client: self.client,
                                               remoteNames: self.remoteNames)
            }
            if self.history.commits.contains(where: { $0.sha == sha }) {
                self.history.select(sha: sha, repository: self.root, client: self.client)
            } else {
                self.onNotice?(String(localized: "\(String(sha.prefix(7))) 不在当前分支的历史里"), .info)
            }
        }
    }

    /// 「在图谱中定位」：切到图谱页并选中这个提交（图谱还没加载到它时提示）。
    func revealInGraph(_ commit: GitCommit) {
        onRequestSection?(.graph)
        ensureGraphLoaded()
        Task { [weak self] in
            guard let self else { return }
            await self.graph.waitForCurrentLoad()
            guard self.graph.hasLoaded else { return }
            if self.graph.snapshot.row(of: commit.sha) != nil {
                self.graph.select(sha: commit.sha)
            } else {
                self.onNotice?(String(localized: "图谱里还没加载 \(commit.shortSHA)，向下滚动加载更多后重试"), .info)
            }
        }
    }

    // MARK: - 是否已推送

    /// 提交是否已经在某个远端跟踪分支上（只看本地记录的远端分支，不联网）。读不出来时按已推送算
    /// （宁可照常去查 CI，也不把真有 CI 的提交藏起来）。
    func isPublished(_ sha: String) async -> Bool {
        (try? await client.isPublished(sha, in: root)) ?? true
    }

    /// 远端跟踪分支的指向变了（推送、fetch 之后）就变；用来让「是否已推送」重新判断。
    var remoteTipsSignature: Int {
        var hasher = Hasher()
        for branch in branches where branch.isRemote {
            hasher.combine(branch.refName)
            hasher.combine(branch.sha)
        }
        return hasher.finalize()
    }

    // MARK: - 改写历史（reorder / squash / reword）

    /// 改写前的检查：工作区停在中途的操作、范围里最旧的提交是否已推送。已推送时先警告（强推才能同步），
    /// 用户确认改写已推送历史才继续。`proceed` 在主线程上调用。
    func guardRewrite(_ kind: HistoryRewriteKind, oldest: GitCommit, proceed: @escaping () -> Void) {
        guard canRewriteHistory else {
            onNotice?(operationState != nil
                ? String(localized: "先完成或中止进行中的\(operationState?.displayName ?? "")")
                : String(localized: "请等待当前操作完成"), .warning)
            return
        }
        Task { [weak self, client, root] in
            let published = (try? await client.isPublished(oldest.sha, in: root)) ?? false
            guard let self else { return }
            guard published else { return proceed() }
            self.confirmation = RepositoryConfirmation(
                title: String(localized: "\(kind.title)会改写已推送的历史"),
                message: String(localized: "\(oldest.shortSHA) 及之后的提交已经在远端分支上。改写后本地和远端会分叉，只能强制推送；他人基于这些提交的工作也需要重新整理。"),
                confirmTitle: String(localized: "仍然改写"),
                action: proceed
            )
        }
    }

    /// 拖动重排（或菜单里的上移 / 下移）：把 `moving` 挪到 `before` 的更旧一侧；`before == nil` 变成最新。
    func requestReorder(_ moving: [String], before: String?) {
        let commits = history.commits
        let index = Dictionary(uniqueKeysWithValues: commits.enumerated().map { ($1.sha, $0) })
        let touched = moving + (before.map { [$0] } ?? [])
        guard let oldest = touched.compactMap({ sha in index[sha].map { (sha, $0) } }).max(by: { $0.1 < $1.1 }),
              let oldestCommit = commits.first(where: { $0.sha == oldest.0 }) else { return }
        guard Self.reorderChangesOrder(moving, before: before, in: commits) else { return }
        guardRewrite(.reorder, oldest: oldestCommit) { [weak self] in
            self?.rewrite(.reorder, success: String(localized: "已重排 \(moving.count) 个提交")) { client, root in
                try await client.reorderCommits(moving, before: before, in: root)
            }
        }
    }

    /// 重排之后顺序真的变了吗（拖回原位不算）。`commits` 是列表顺序（新 → 旧）。
    nonisolated static func reorderChangesOrder(_ moving: [String], before: String?, in commits: [GitCommit]) -> Bool {
        let movingSet = Set(moving)
        guard !movingSet.isEmpty, before.map({ !movingSet.contains($0) }) ?? true else { return false }
        let oldestFirst = commits.reversed().map(\.sha)
        var result = oldestFirst.filter { !movingSet.contains($0) }
        let moved = oldestFirst.filter { movingSet.contains($0) }
        if let before, let position = result.firstIndex(of: before) {
            result.insert(contentsOf: moved, at: position)
        } else {
            result += moved
        }
        return result != oldestFirst
    }

    /// 拖到第 `row` 行上方能不能重排：只能在当前分支未推送前的范围里动（已推送的照样可以，执行前会警告）。
    func canReorder(_ moving: [String], before: String?) -> Bool {
        canRewriteHistory && currentBranchName != nil && Self.reorderChangesOrder(moving, before: before, in: history.commits)
            && !history.commits.contains { movingOrAnchor(moving, before).contains($0.sha) && $0.isMerge }
    }

    private func movingOrAnchor(_ moving: [String], _ before: String?) -> Set<String> {
        Set(moving + (before.map { [$0] } ?? []))
    }

    /// 「压缩成一个提交」：说明默认是各提交说明按从旧到新拼起来，弹窗里可改。
    func requestSquash(_ commits: [GitCommit]) {
        let ordered = history.commits.filter { commit in commits.contains { $0.sha == commit.sha } }
        guard ordered.count >= 2, let oldest = ordered.last else { return }
        if ordered.contains(where: \.isMerge) {
            onNotice?(String(localized: "选中的提交里有合并提交，不能压缩"), .warning)
            return
        }
        guardRewrite(.squash, oldest: oldest) { [weak self] in
            self?.dialog = .squash(ordered, message: Self.squashMessage(ordered))
        }
    }

    /// 从旧到新拼说明：第一条的标题作标题，其余整条说明列在后面。
    nonisolated static func squashMessage(_ newestFirst: [GitCommit]) -> String {
        newestFirst.reversed()
            .map { GitCommitMessage.compose(summary: $0.subject, description: $0.body).trimmingCharacters(in: .whitespacesAndNewlines) }
            .joined(separator: "\n\n")
    }

    func squash(_ newestFirst: [GitCommit], message: String) {
        guard let onto = newestFirst.last else { return }
        let squashing = newestFirst.dropLast().map(\.sha)
        rewrite(.squash, success: String(localized: "已把 \(newestFirst.count) 个提交压缩成一个")) { client, root in
            try await client.squashCommits(squashing, onto: onto.sha, message: message, in: root)
        }
    }

    /// 「编辑提交说明」：弹窗里预填原说明。
    func requestReword(_ commit: GitCommit) {
        if commit.isMerge {
            onNotice?(String(localized: "合并提交的说明不能在这里改"), .warning)
            return
        }
        guardRewrite(.reword, oldest: commit) { [weak self] in
            self?.dialog = .reword(commit)
        }
    }

    func reword(_ commit: GitCommit, message: String) {
        rewrite(.reword, success: String(localized: "已修改 \(commit.shortSHA) 的说明")) { client, root in
            try await client.rewordCommit(commit.sha, message: message, in: root)
        }
    }

    /// 跑一次改写：记下原 HEAD → 执行 → 完成则给 10 秒撤销；冲突停下时状态条接手（中止就是撤销）。
    private func rewrite(_ kind: HistoryRewriteKind, success: String,
                         _ body: @escaping @Sendable (GitClient, URL) async throws -> GitMergeOutcome) {
        let branch = currentBranchName
        perform(String(localized: "正在\(kind.title)…"), failureTitle: String(localized: "\(kind.title)失败")) { [weak self, client, root] in
            guard let original = try await client.headSHA(in: root) else { return }
            let outcome: GitMergeOutcome
            do {
                outcome = try await body(client, root)
            } catch let error as GitHistoryRewriteError {
                self?.alert = RepositoryAlert(title: String(localized: "\(kind.title)失败"), message: Self.rewriteErrorMessage(error), detail: nil)
                return
            }
            guard let self else { return }
            switch outcome {
            case .completed:
                let result = try await client.headSHA(in: root) ?? original
                self.offerUndo(HistoryUndo(title: kind.title, branch: branch, originalHEAD: original, resultHEAD: result, mode: .keep), text: success)
            case .conflicts:
                self.report(outcome, success: success, conflictHint: String(localized: "\(kind.title)未完成（可在状态条中继续，或中止以恢复原状）"))
            }
        }
    }

    nonisolated static func rewriteErrorMessage(_ error: GitHistoryRewriteError) -> String {
        switch error {
        case .nothingToRewrite: String(localized: "没有要改写的提交。")
        case .notInCurrentHistory(let sha): String(localized: "\(String(sha.prefix(7))) 不在当前分支的历史上。")
        case .containsMergeCommits(let sha): String(localized: "要改写的范围里有合并提交 \(String(sha.prefix(7)))，非交互改写会把它拍平，没有执行。")
        case .anchorNotInRange(let sha): String(localized: "目标位置 \(String(sha.prefix(7))) 不在可改写的范围里。")
        }
    }

    // MARK: - 拣选到其他分支（菜单 / 拖到分支上）

    /// 把提交拣选到 `branch`：不是当前分支时先切过去（工作区要干净），拣选后留在那个分支上（同 GitHub Desktop）。
    func requestCherryPick(_ commits: [GitCommit], onto branch: String) {
        guard !commits.isEmpty else { return }
        if commits.count > 1, commits.contains(where: \.isMerge) {
            onNotice?(String(localized: "批量拣选不能包含合并提交，请单独拣选合并提交"), .warning)
            return
        }
        guard canRewriteHistory else {
            onNotice?(String(localized: "请等待当前操作完成"), .warning)
            return
        }
        let switching = branch != currentBranchName
        if switching, hasTrackedChanges {
            onNotice?(String(localized: "拣选前需要切换到 \(branch)，但工作区有未提交的改动，请先提交或储藏"), .warning)
            return
        }
        let label = commits.count == 1 ? commits[0].shortSHA : String(localized: "\(commits.count) 个提交")
        confirmation = RepositoryConfirmation(
            title: String(localized: "把 \(label) 拣选到 \(branch)？"),
            message: (switching ? String(localized: "会先切换到 \(branch)，拣选完成后留在 \(branch) 上。") : "")
                + String(localized: "改动作为新提交按从旧到新的顺序应用；有冲突时停在拣选中，可在状态条里继续或中止。10 秒内可撤销。"),
            confirmTitle: String(localized: "拣选"),
            action: { [weak self] in self?.cherryPick(commits, onto: branch, switching: switching) }
        )
    }

    private func cherryPick(_ commits: [GitCommit], onto branch: String, switching: Bool) {
        // 列表是新 → 旧，拣选按旧 → 新。
        let ordered = orderedOldestFirst(commits)
        let label = commits.count == 1 ? commits[0].shortSHA : String(localized: "\(commits.count) 个提交")
        perform(String(localized: "正在拣选到 \(branch)…"), failureTitle: String(localized: "拣选失败")) { [weak self, client, root] in
            if switching { try await client.switchBranch(branch, in: root) }
            guard let original = try await client.headSHA(in: root) else { return }
            for commit in ordered {
                guard try await client.isAncestor(commit.sha, of: original, in: root) else { continue }
                self?.onNotice?(String(localized: "\(commit.shortSHA) 已在 \(branch) 上，无需拣选"), .info)
                return
            }
            let outcome: GitMergeOutcome = ordered.count == 1
                ? try await client.cherryPick(ordered[0].sha, isMerge: ordered[0].isMerge, in: root)
                : try await client.cherryPick(ordered.map(\.sha), in: root)
            guard let self else { return }
            switch outcome {
            case .completed:
                let result = try await client.headSHA(in: root) ?? original
                self.offerUndo(HistoryUndo(title: String(localized: "拣选"), branch: branch, originalHEAD: original, resultHEAD: result, mode: .keep),
                               text: String(localized: "已把 \(label) 拣选到 \(branch)"))
            case .conflicts:
                self.report(outcome, success: "", conflictHint: String(localized: "拣选到 \(branch) 未完成"))
            }
        }
    }

    private func orderedOldestFirst(_ commits: [GitCommit]) -> [GitCommit] {
        let wanted = Set(commits.map(\.sha))
        let inList = history.commits.filter { wanted.contains($0.sha) }
        let known = Set(inList.map(\.sha))
        // 不在历史列表里（从图谱拖来的其他分支提交）：按传入顺序（调用方给新 → 旧）倒过来。
        return Array(inList.reversed()) + commits.filter { !known.contains($0.sha) }.reversed()
    }

    /// 拖到分支上时的入口：从拖拽会话取提交。
    func dropCommits(onto branch: String) -> Bool {
        guard let dragged = CommitDragSession.shared.commits, !dragged.isEmpty,
              CommitDragSession.shared.repository.map({ $0.standardizedFileURL == root.standardizedFileURL }) ?? true else { return false }
        requestCherryPick(dragged, onto: branch)
        return true
    }

    // MARK: - 撤销

    func offerUndo(_ undo: HistoryUndo, text: String) {
        lastHistoryUndo = undo
        onActionNotice?(text, .undoHistory(undo.id))
    }

    /// 回到操作前的 HEAD。HEAD 或分支已经变了（之后又提交 / 切了分支）就不做，提示去 reflog。
    func undoHistoryChange(_ id: UUID) {
        guard let undo = lastHistoryUndo, undo.id == id else {
            onNotice?(String(localized: "该操作已无法撤销，可用 git reflog 找回原来的提交"), .warning)
            return
        }
        perform(String(localized: "正在撤销\(undo.title)…"), failureTitle: String(localized: "撤销失败")) { [weak self, client, root] in
            let head = try await client.headSHA(in: root)
            let branch = try await client.currentBranch(in: root)
            guard head == undo.resultHEAD, branch == undo.branch else {
                self?.lastHistoryUndo = nil
                self?.onNotice?(String(localized: "仓库之后又有新的变化，未撤销；原来的 HEAD 是 \(String(undo.originalHEAD.prefix(7)))，可用 git reflog 找回"), .warning)
                return
            }
            try await client.reset(to: undo.originalHEAD, mode: undo.mode, in: root)
            if let summary = undo.restoredSummary, let draft = self?.changes.draft, draft.summary == summary {
                draft.reset()
            }
            self?.lastHistoryUndo = nil
            self?.onNotice?(String(localized: "已撤销\(undo.title)"), .success)
        }
    }
}
