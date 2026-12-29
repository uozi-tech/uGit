import AppKit
import Foundation
import GitKit
import UDesignKit

/// 更改页的批量操作（多选）、「撤销上一次提交」与提交前检查。单文件的暂存 / 丢弃在 `+Operations`。
extension RepositoryModel {
    // MARK: - 多选批量操作

    /// 空格：一行时同勾选框；多行时只要有一行没全暂存就全部暂存，否则全部取消暂存。冲突行不动。
    func toggleStaging(_ items: [ChangeItem]) {
        let targets = items.filter { $0.section != .conflicted }
        if targets.count == 1 {
            toggleStaging(targets[0])
        } else if targets.contains(where: { ChangesModel.stagingState(of: $0.entry) != .on }) {
            stage(targets)
        } else {
            unstage(targets)
        }
    }

    /// 复制路径（多个时一行一个，相对仓库根）。
    func copyPaths(_ items: [ChangeItem]) {
        var seen = Set<String>()
        let paths = items.map(\.path).filter { seen.insert($0).inserted }
        guard !paths.isEmpty else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(paths.joined(separator: "\n"), forType: .string)
    }

    // MARK: - 撤销上一次提交

    /// 更改页底部能撤销的那个提交（条件见 `ChangesModel.undoableCommit`）。
    var undoableCommit: GitCommit? {
        ChangesModel.undoableCommit(head: changes.headCommit, branch: status?.branch, operation: operationState,
                                    amending: changes.draft.amend)
    }

    /// 「撤销」：`reset --soft HEAD~1`，提交里的改动回到暂存区；编辑区为空就填回这个提交的说明（同 Desktop），
    /// 已经写了内容就不覆盖。10 秒内可在状态栏撤销（回到原来的 HEAD）。
    func undoLastCommit() {
        guard let commit = undoableCommit, let parent = commit.parents.first else { return }
        let branch = currentBranchName
        perform(String(localized: "正在撤销上一次提交…"), failureTitle: String(localized: "撤销提交失败")) { [weak self, client, root] in
            // 按下之后 HEAD 又动了（外部提交 / 拉取）：不撤，免得撤掉别的提交。
            guard try await client.headSHA(in: root) == commit.sha else {
                self?.onNotice?(String(localized: "HEAD 已变化，未撤销"), .warning)
                return
            }
            try await client.reset(to: parent, mode: .soft, in: root)
            guard let self else { return }
            let draft = self.changes.draft
            let restored = draft.isEmpty
            if restored {
                let parts = GitCommitMessage.split(Self.fullMessage(of: commit))
                draft.summary = parts.summary
                draft.body = parts.description
                draft.coAuthors = parts.coAuthors
                draft.showsCoAuthors = !parts.coAuthors.isEmpty
            }
            let text = restored
                ? String(localized: "已撤销提交 \(commit.shortSHA)，提交说明已填回编辑区")
                : String(localized: "已撤销提交 \(commit.shortSHA)，改动保留在暂存区（编辑区已有内容，未覆盖）")
            self.offerUndo(HistoryUndo(title: String(localized: "撤销提交"), branch: branch, originalHEAD: commit.sha,
                                       resultHEAD: parent, mode: .soft,
                                       restoredSummary: restored ? draft.summary : nil),
                           text: text)
        }
    }

    nonisolated static func fullMessage(of commit: GitCommit) -> String {
        commit.body.isEmpty ? commit.subject : commit.subject + "\n\n" + commit.body
    }

    // MARK: - 提交前检查

    /// 「添加 Signed-off-by」（`git commit --signoff`；缺键 = 关，App 级偏好）。
    var commitSignoff: Bool {
        get { settingsDefaults.bool(forKey: DefaultsKey.commitSignoff) }
        set { settingsDefaults.set(newValue, forKey: DefaultsKey.commitSignoff) }
    }

    /// 超过它的已暂存文件提交前先提醒（GitHub 拒收单个超过 100 MB 的文件）。
    nonisolated static let largeFileThreshold: Int64 = 100 * 1024 * 1024
    /// 标题超过它给软提示（不拦提交）。
    nonisolated static let summarySoftLimit = 72

    /// 提交按钮 / ⌘↩：已暂存的文件里有超过 100 MB 的就先确认，否则直接提交。
    func requestCommit() {
        guard canCommit else { return }
        let paths = changes.sections.first { $0.kind == .staged }?.items
            .filter { $0.entry.index != .deleted }.map(\.path) ?? []
        Task { [weak self, root] in
            let large = await Self.largeFiles(paths, root: root)
            guard let self else { return }
            guard !large.isEmpty else {
                self.commit()
                return
            }
            let list = large.prefix(8).map { "\($0.path)（\(UFormat.bytes($0.size))）" }.joined(separator: "\n")
            let more = large.count > 8 ? "\n" + String(localized: "……另有 \(large.count - 8) 个") : ""
            self.confirmation = RepositoryConfirmation(
                title: String(localized: "有 \(large.count) 个已暂存的文件超过 100 MB"),
                message: list + more + "\n\n"
                    + String(localized: "GitHub 等托管平台会拒收超过 100 MB 的文件，推送会失败；大文件可以改用 Git LFS。仍要提交吗？"),
                confirmTitle: String(localized: "仍要提交"),
                action: { [weak self] in self?.commit() }
            )
        }
    }

    /// 工作区里这些文件中超过阈值的（按大小降序）。读不到大小的跳过。
    @concurrent
    nonisolated static func largeFiles(_ paths: [String], root: URL,
                                       threshold: Int64 = largeFileThreshold) async -> [(path: String, size: Int64)] {
        paths.compactMap { path -> (path: String, size: Int64)? in
            let url = root.appendingPathComponent(path)
            guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true, let size = values.fileSize, Int64(size) > threshold else { return nil }
            return (path, Int64(size))
        }
        .sorted { $0.size > $1.size }
    }
}
