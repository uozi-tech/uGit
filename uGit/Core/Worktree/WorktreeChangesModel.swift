import Foundation
import Observation
import GitKit

/// 工作树页详情里「未提交的改动」：选中工作树的 status（只读预览）+ 选中文件的 diff。
///
/// 选中的工作树可能不是本窗口打开的仓库：status 与 diff 都在那个目录里跑（`in:` / `Request.repository`
/// 传工作树路径）。分区与 diff 目标沿用更改页（`ChangesModel.sections(for:)`、`ChangeItem.diffTarget`：
/// 未暂存 = 工作区对 index，已暂存 = index 对 HEAD，未跟踪当新增）。是本窗口的仓库时由
/// `RepositoryModel.refreshWorktreeChanges` 直接喂已读到的 status，不再跑一遍 git。
///
/// 换工作树时取消前一次读取并清掉旧内容；同一工作树重读时保留旧列表与 diff，读完再换（不闪）。
@Observable
final class WorktreeChangesModel {
    enum Phase: Equatable {
        /// 没有选中工作树。
        case idle
        case loading
        case loaded
        /// 读不了：目录已经不在（可清理）或裸仓库没有工作区。
        case unavailable(String)
        case failed(String)
    }

    private(set) var phase: Phase = .idle
    /// 当前预览的工作树路径。
    private(set) var worktreePath: String?
    private(set) var sections: [ChangesModel.Section] = []
    private(set) var selectedID: String?
    let diff = DiffSlot()

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var token = 0
    @ObservationIgnored private var client: GitClient?

    var itemCount: Int { sections.reduce(0) { $0 + $1.items.count } }
    var selectedItem: ChangeItem? { selectedID.flatMap { ChangesModel.item(id: $0, in: sections) } }

    /// 读不了这个工作树的原因（nil = 可以读）。
    static func unavailableReason(for worktree: GitWorktree) -> String? {
        if worktree.isBare { return String(localized: "裸仓库没有工作区，无可预览的改动。") }
        if !canRead(worktree) {
            return String(localized: "工作树的目录已不存在，无法读取其改动。")
        }
        return nil
    }

    /// 能不能到这个工作树的目录里跑 git（`unavailableReason` 的判定，后台可调）。
    nonisolated static func canRead(_ worktree: GitWorktree) -> Bool {
        !worktree.isBare && !worktree.isPrunable && FileManager.default.fileExists(atPath: worktree.path)
    }

    /// 到工作树目录里读 status（后台）。
    func load(_ worktree: GitWorktree, client: GitClient) {
        begin(worktree, client: client)
        if let reason = Self.unavailableReason(for: worktree) {
            clearContent()
            phase = .unavailable(reason)
            return
        }
        if phase != .loaded { phase = .loading }
        let token = token
        let url = worktree.url
        task = Task { [weak self] in
            do {
                let status = try await Self.fetch(client: client, in: url)
                guard let self, self.token == token else { return }
                self.apply(ChangesModel.sections(for: status.entries))
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.token == token else { return }
                self.clearContent()
                self.phase = .failed(GitErrorPresentation.message(for: error))
            }
        }
    }

    /// 本窗口打开的就是这个工作树：直接用更改页已经分好的区（不再跑 git、不再排序）。
    func show(_ worktree: GitWorktree, sections: [ChangesModel.Section], client: GitClient) {
        begin(worktree, client: client)
        apply(sections)
    }

    func select(_ item: ChangeItem) {
        guard item.id != selectedID else { return }
        selectedID = item.id
        loadDiff(for: item)
    }

    func reset() {
        task?.cancel()
        token += 1
        phase = .idle
        worktreePath = nil
        clearContent()
    }

    /// 开始一次读取：取消前一次；换了工作树就清掉旧内容。
    private func begin(_ worktree: GitWorktree, client: GitClient) {
        task?.cancel()
        token += 1
        self.client = client
        guard worktree.path != worktreePath else { return }
        worktreePath = worktree.path
        clearContent()
        phase = .loading
    }

    private func clearContent() {
        sections = []
        selectedID = nil
        diff.clear()
    }

    /// 换上新分区；选中的还在就重载它的 diff（同一目标，DiffSlot 保留旧内容），不在了就清掉选中。
    private func apply(_ newSections: [ChangesModel.Section]) {
        if newSections != sections { sections = newSections }
        phase = .loaded
        if let item = selectedItem {
            loadDiff(for: item)
        } else if selectedID != nil {
            selectedID = nil
            diff.clear()
        }
    }

    private func loadDiff(for item: ChangeItem) {
        guard let worktreePath, let client else { return }
        diff.load(item.diffRequest(repository: URL(fileURLWithPath: worktreePath, isDirectory: true)), client: client)
    }

    @concurrent
    private static func fetch(client: GitClient, in directory: URL) async throws -> GitStatus {
        try await client.status(in: directory)
    }
}
