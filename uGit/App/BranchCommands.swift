import GitKit
import SwiftUI

/// 主菜单「分支」（照 GitHub Desktop `build-default-menu.ts` 的 branchSubmenu）：新建 / 重命名 / 删除、
/// 丢弃全部改动 / 储藏改动（开弹窗）/ 恢复最近的储藏、从默认分支更新、合并 / 压缩合并 / 变基（先进选分支对话框预览）、创建 PR。
///
/// 写操作进行中、分离头指针、合并 / 变基进行中等不适用时置灰。快捷键与 Desktop 一致，创建 PR 是 ⌥⌘R
/// （⌘R 留给刷新，见 docs/desktop-parity.md §1.14）。
struct BranchCommands: Commands {
    let hosting: HostingServices
    @FocusedValue(\.windowModel) private var window

    private var repository: RepositoryModel? { window?.repository }

    /// 有仓库、没有写操作在跑。
    private var idle: Bool { repository.map { !$0.isBusy } ?? false }

    /// 在某个分支上（不是分离头指针）、可以改动当前分支。
    private var onBranch: Bool { idle && repository?.currentBranchName != nil }

    /// 当前分支可以开始合并 / 变基：在分支上，且没有进行中的 merge / rebase / cherry-pick / revert。
    private var canStartBranchOperation: Bool { onBranch && repository?.operationState == nil }

    private var hostingModel: RepositoryHostingModel? {
        repository.map { hosting.model(for: $0) }
    }

    private var hostingDefault: String? {
        guard let hostingModel, hostingModel.context != nil else { return nil }
        return hostingModel.defaultBranch
    }

    private var defaultBranch: GitBranch? {
        repository?.defaultBranch(hostingDefault: hostingDefault)
    }

    private var hasDiscardableChanges: Bool {
        repository?.changes.sections.contains { ($0.kind == .unstaged || $0.kind == .untracked) && !$0.items.isEmpty } ?? false
    }

    /// 有能储藏的改动、且没有未解决的冲突。
    private var canStash: Bool {
        guard let repository else { return false }
        return repository.hasLocalChanges && !repository.hasUnresolvedConflicts
    }

    var body: some Commands {
        CommandMenu(String(localized: "分支")) {
            Button(String(localized: "新建分支…")) {
                guard let repository else { return }
                window?.selectSection(.branches)
                repository.branchDialog = .create(startPoint: nil)
            }
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .disabled(!idle)
            Button(String(localized: "重命名…")) {
                if let repository, let branch = repository.headBranch { repository.branchDialog = .rename(branch) }
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            .disabled(!onBranch || repository?.headBranch == nil)
            Button(String(localized: "删除…")) {
                if let repository, let branch = repository.headBranch { repository.branchDialog = .delete(branch) }
            }
            .keyboardShortcut("d", modifiers: [.command, .shift])
            .disabled(!onBranch || repository?.headBranch == nil || !(defaultBranch.map { repository?.isDistinctFromCurrent($0) ?? false } ?? false))
            Divider()
            Button(String(localized: "丢弃全部改动…")) { repository?.confirmDiscardAll() }
                .keyboardShortcut(.delete, modifiers: [.command, .shift])
                .disabled(!idle || !hasDiscardableChanges)
            // 开「储藏改动」弹窗（说明框拿焦点，回车即储藏全部）；有未解决的冲突时 git 不让储藏。
            Button(String(localized: "储藏改动…")) { repository?.presentStashComposer() }
                .keyboardShortcut("s", modifiers: [.command, .shift])
                .disabled(!idle || !canStash)
            Button(String(localized: "恢复最近的储藏")) { repository?.restoreLatestStash() }
                .disabled(!idle || (repository?.currentBranchStashes.isEmpty ?? true))
            Divider()
            Button(defaultBranch.map { String(localized: "从 \($0.displayName) 更新") } ?? String(localized: "从默认分支更新")) {
                repository?.updateFromDefaultBranch(hostingDefault: hostingDefault)
            }
            .keyboardShortcut("u", modifiers: [.command, .shift])
            .disabled(!canStartBranchOperation || !(defaultBranch.map { repository?.isDistinctFromCurrent($0) ?? false } ?? false))
            Button(String(localized: "合并到当前分支…")) { repository?.chooseBranch(for: .merge) }
                .keyboardShortcut("m", modifiers: [.command, .shift])
                .disabled(!canStartBranchOperation)
            Button(String(localized: "压缩合并到当前分支…")) { repository?.chooseBranch(for: .squashMerge) }
                .keyboardShortcut("h", modifiers: [.command, .shift])
                .disabled(!canStartBranchOperation)
            Button(String(localized: "变基当前分支…")) { repository?.chooseBranch(for: .rebase) }
                .keyboardShortcut("e", modifiers: [.command, .shift])
                .disabled(!canStartBranchOperation)
            Divider()
            Button(String(localized: "新建 PR…")) {
                guard let window, window.repository != nil else { return }
                window.selectSection(.pullRequests)
                if let hostingModel, hostingModel.context != nil { hostingModel.requestCreatePullRequest() }
            }
            .keyboardShortcut("r", modifiers: [.command, .option])
            .disabled(repository?.currentBranchName == nil || (repository?.remotes.isEmpty ?? true))
        }
    }
}
