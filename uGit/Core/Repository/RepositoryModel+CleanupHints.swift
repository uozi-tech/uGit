import Foundation
import GitKit

/// 分支页 / 工作树页的「已合并」标记（`CleanupHints`，docs/branch-cleanup.md §4）。
extension RepositoryModel {
    /// 分支页或工作树页出现时调用：第一次开始扫，之后结论超过 `CleanupHints.freshness` 才重扫
    /// （工作树里的改动不会触发 refs 刷新，回到页面时补一次）。
    func ensureCleanupHints() {
        cleanupHintsRequested = true
        refreshCleanupHints(maxAge: CleanupHints.freshness)
    }

    /// refs 或工作树列表变了：指纹变了才重扫。两页都没出现过时不扫。
    func refreshCleanupHints(maxAge: Duration? = nil) {
        guard cleanupHintsRequested, refsLoaded else { return }
        let signature = CleanupHints.signature(branches: branches, worktrees: worktreesPage.worktrees)
        cleanupHints.refresh(root: root, signature: signature, client: client, maxAge: maxAge)
    }
}
