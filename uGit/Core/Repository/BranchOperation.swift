import Foundation
import GitKit

/// 「选分支」对话框做的事：把选中的分支合并 / 压缩合并进当前分支，或把当前分支变基到选中的分支上
/// （照 GitHub Desktop `multi-commit-operation/choose-branch`）。
enum BranchOperation: String, Equatable, CaseIterable {
    case merge
    case squashMerge
    case rebase

    /// 对话框标题（当前分支名代入）。
    func title(current: String) -> String {
        switch self {
        case .merge: String(localized: "合并到 \(current)")
        case .squashMerge: String(localized: "压缩合并到 \(current)")
        case .rebase: String(localized: "变基 \(current)")
        }
    }

    /// 确认按钮（选中分支名代入）。
    func confirmTitle(target: String) -> String {
        switch self {
        case .merge: String(localized: "把 \(target) 合并进来")
        case .squashMerge: String(localized: "把 \(target) 压缩合并进来")
        case .rebase: String(localized: "变基到 \(target)")
        }
    }

    /// 合并类操作才预判冲突（Desktop 的变基预览也只给计数）。
    var checksConflicts: Bool { self != .rebase }
}

/// 预览行：文案、语气，以及能不能开始（已是最新、没有共同历史时不能）。纯函数，可单测。
struct BranchOperationSummary: Equatable {
    enum Tone: Equatable {
        case neutral, success, warning
    }

    var text: String
    var tone: Tone
    var canStart: Bool

    static func describe(_ operation: BranchOperation, preview: GitBranchPreview, current: String, target: String) -> BranchOperationSummary {
        let incoming = preview.behind
        guard incoming > 0 else {
            return BranchOperationSummary(text: String(localized: "已是最新：\(current) 已包含 \(target) 的全部提交"), tone: .neutral, canStart: false)
        }
        if operation == .rebase {
            if preview.ahead == 0 {
                return BranchOperationSummary(text: String(localized: "将把 \(current) 快进 \(incoming) 个提交，与 \(target) 一致"), tone: .success, canStart: true)
            }
            return BranchOperationSummary(
                text: String(localized: "将把 \(current) 的 \(preview.ahead) 个提交放到 \(target) 之上（\(target) 有 \(incoming) 个新提交）"),
                tone: .neutral, canStart: true
            )
        }
        let base = operation == .merge
            ? String(localized: "将把 \(incoming) 个提交合并进 \(current)")
            : String(localized: "将把 \(incoming) 个提交压缩合并进 \(current)")
        switch preview.mergeability {
        case .clean?:
            if operation == .merge, preview.ahead == 0 {
                return BranchOperationSummary(text: String(localized: "\(base)（快进）"), tone: .success, canStart: true)
            }
            return BranchOperationSummary(text: String(localized: "\(base)，不会有冲突"), tone: .success, canStart: true)
        case .conflicts(let files)?:
            let detail = files.count == 1
                ? String(localized: "会有冲突：\(files[0])")
                : String(localized: "会有冲突：\(files.count) 个文件")
            return BranchOperationSummary(text: "\(base)，\(detail)", tone: .warning, canStart: true)
        case .unrelatedHistories?:
            return BranchOperationSummary(text: String(localized: "\(current) 与 \(target) 没有共同历史，git 会拒绝合并"), tone: .warning, canStart: false)
        case .unknown?, nil:
            return BranchOperationSummary(text: base, tone: .neutral, canStart: true)
        }
    }
}

extension RepositoryModel {
    /// 选分支对话框的预览：`HEAD` 对选中分支的提交数，合并类再预判冲突（`git merge-tree`）。
    func branchPreview(_ operation: BranchOperation, target: GitBranch) async throws -> GitBranchPreview {
        try await client.branchPreview(ours: "HEAD", theirs: target.refName, checkConflicts: operation.checksConflicts, in: root)
    }

    /// 对话框确认后执行。
    func start(_ operation: BranchOperation, with branch: GitBranch) {
        switch operation {
        case .merge: merge(branch)
        case .squashMerge: squashMerge(branch)
        case .rebase: rebase(onto: branch)
        }
    }

    /// 打开选分支对话框；`preselected` 为从分支行发起时的目标。分离头指针时不能用。
    func chooseBranch(for operation: BranchOperation, preselected: GitBranch? = nil) {
        guard currentBranchName != nil, !isBusy else { return }
        branchDialog = .chooseBranch(operation, preselected: preselected)
    }

    /// 默认分支（同标题栏分支下拉：`origin/HEAD` → 托管平台 → main / master；有同名本地分支用本地的）。
    func defaultBranch(hostingDefault: String?) -> GitBranch? {
        guard let name = BranchPickerFilter.defaultBranchName(remoteDefault: remoteDefaultBranch, hostingDefault: hostingDefault, branches: branches) else {
            return nil
        }
        return branches.first { !$0.isRemote && $0.name == name } ?? branches.first { $0.isRemote && $0.name == name }
    }

    /// 「从默认分支更新」（⇧⌘U，同 Desktop）：把默认分支直接合并进当前分支。当前就是默认分支时不可用。
    func updateFromDefaultBranch(hostingDefault: String?) {
        guard let branch = defaultBranch(hostingDefault: hostingDefault), isDistinctFromCurrent(branch) else { return }
        merge(branch)
    }

    /// `branch` 不是当前分支（且当前在某个分支上）：「从默认分支更新」、删当前分支前切过去都要求这一点。
    func isDistinctFromCurrent(_ branch: GitBranch) -> Bool {
        guard let current = currentBranchName else { return false }
        return !(branch.isHead || (!branch.isRemote && branch.name == current))
    }
}
