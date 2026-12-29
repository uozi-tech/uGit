import Foundation
import GitKit

/// 正在执行的写操作。
struct RepositoryActivity: Equatable {
    enum Kind: Equatable {
        case fetch, pull, push, other
    }

    var kind: Kind
    var title: String
    /// 能否取消（网络操作可以；取消会终止 git 进程组）。
    var cancellable: Bool
}

/// 写操作失败后的提示框：标题 + 归类后的说明 + git 的原始输出（hook 输出、拒绝原因等）。
struct RepositoryAlert: Identifiable, Equatable {
    /// 提示框里额外给的「下一步」按钮（U23：错误文案要可行动）。
    enum Recovery: Equatable {
        /// 删除残留的锁文件（`index.lock` 等），删完刷新。
        case removeLockFile(String)
        /// 打开「设置 › 账号」检查令牌。
        case openAccountSettings
    }

    let id = UUID()
    var title: String
    var message: String
    var detail: String?
    var recovery: Recovery?
}

/// 危险操作的二次确认（`UDConfirmModal`）。
struct RepositoryConfirmation: Identifiable {
    let id = UUID()
    var title: String
    var message: String
    var confirmTitle: String
    var action: () -> Void
}

/// 分支页的对话框。
enum BranchDialog: Identifiable, Equatable {
    /// 新建分支，基于 `startPoint`（`nil` 为当前 HEAD）。
    case create(startPoint: GitBranch?)
    case rename(GitBranch)
    case delete(GitBranch)
    /// 分支页多选后一起删（本地、远端都可以有）。
    case deleteMany([GitBranch])
    /// 切分支时工作区有改动：带走还是留下。
    case switchWithChanges(target: BranchSwitchTarget)
    /// 合并 / 压缩合并 / 变基前选分支并预览（`preselected`：从分支行发起时的目标）。
    case chooseBranch(BranchOperation, preselected: GitBranch?)

    var id: String {
        switch self {
        case .create(let start): "create:\(start?.refName ?? "HEAD")"
        case .rename(let branch): "rename:\(branch.refName)"
        case .delete(let branch): "delete:\(branch.refName)"
        case .deleteMany(let branches): "deleteMany:\(branches.map(\.refName).joined(separator: ","))"
        case .switchWithChanges(let target): "switch:\(target.displayName)"
        case .chooseBranch(let operation, let branch): "choose:\(operation.rawValue):\(branch?.refName ?? "")"
        }
    }
}

/// 切换的目标。
enum BranchSwitchTarget: Equatable {
    case local(String)
    case remote(remote: String, branch: String)

    var displayName: String {
        switch self {
        case .local(let name): name
        case .remote(let remote, let branch): "\(remote)/\(branch)"
        }
    }

    /// 切过去之后的本地分支名。
    var localName: String {
        switch self {
        case .local(let name): name
        case .remote(_, let branch): branch
        }
    }
}

/// 切分支时如何处理工作区里的改动。
enum BranchSwitchChangesPolicy {
    /// 储藏 → 切换 → 在新分支上恢复（冲突时 stash 保留）。
    case bring
    /// 储藏后切换，改动留在 stash 里（储藏页可恢复）。
    case leave
}

/// 冲突 / 改动行的批量操作。
enum LineAction {
    /// 暂存选中的行（来自未暂存 / 未跟踪的 diff）。
    case stage
    /// 取消暂存选中的行（来自已暂存的 diff）。
    case unstage
    /// 丢弃工作区里选中的行（来自未暂存 / 未跟踪的 diff）。
    case discard
}
