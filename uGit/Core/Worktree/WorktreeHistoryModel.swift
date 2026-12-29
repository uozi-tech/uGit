import Foundation
import Observation
import GitKit

/// 工作树页详情「提交」标签：选中工作树的提交（分页）+ 选中提交的详情。
///
/// 所有工作树共用对象库与 refs，只有 HEAD 各自独立，所以提交在本窗口的仓库里读，修订用 `git worktree list`
/// 给的 HEAD（sha）：工作树目录已经不在（可清理）也照样能看。范围两档（`Scope`）：
///
/// - `unique`：`<基准>..<HEAD>`，只列这个工作树独有、还没进基准分支的提交——开工作树干活时最想看的；
/// - `all`：`<HEAD>` 的完整历史，滚到底再读下一页。
///
/// 只读：右键只给引用类操作（`HistoryMenus.referenceEntries`），改写历史去历史页。换了请求（工作树 / 基准 /
/// 范围）取消前一次读取并清空；同一请求重读（refs 变化后）保留已翻出的页，顶部没变就不动。
@Observable
final class WorktreeHistoryModel {
    enum Scope: Hashable {
        case unique, all
    }

    /// 读哪些提交。
    struct Request: Equatable {
        /// 工作树 HEAD 的 sha。
        var head: String
        /// 基准分支（完整引用名）；`nil` 时没有「仅本分支」，按完整历史读。
        var base: String?
        var scope: Scope

        /// 交给 `git log` 的修订：仅本分支是 `<基准>..<HEAD>`，否则 `<HEAD>`。
        var range: String {
            if scope == .unique, let base { return "\(base)..\(head)" }
            return head
        }
    }

    static let pageSize = 100
    let pageSize: Int

    init(pageSize: Int = WorktreeHistoryModel.pageSize) {
        self.pageSize = pageSize
    }

    private(set) var request: Request?
    private(set) var list = CommitList(commits: [], generation: 0)
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var reachedEnd = false
    private(set) var errorMessage: String?
    private(set) var selectedSHA: String?
    let detail = CommitDetailModel()

    @ObservationIgnored private var commits: [GitCommit] = []
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var token = 0
    @ObservationIgnored private var source: (repository: URL, client: GitClient, remoteNames: Set<String>)?

    var selectedCommit: GitCommit? {
        guard let selectedSHA else { return nil }
        return list.row(of: selectedSHA).map { list.commits[$0] }
    }

    /// 读 `request`。和当前请求相同时是安静的重读（refs 变了）：顶部没变就不动列表、选中留着。
    func load(_ request: Request, repository: URL, client: GitClient, remoteNames: Set<String>) {
        source = (repository, client, remoteNames)
        task?.cancel()
        token += 1
        let token = token
        if request != self.request {
            self.request = request
            replace(with: [])
            hasLoaded = false
            reachedEnd = false
            errorMessage = nil
            clearSelection()
        }
        isLoading = true
        let limit = max(pageSize, commits.count)
        task = Task { [weak self] in
            do {
                let page = try await Self.fetch(client: client, repository: repository, range: request.range,
                                                skip: 0, limit: limit, remoteNames: remoteNames)
                guard let self, self.token == token else { return }
                if page != self.commits || !self.hasLoaded { self.replace(with: page) }
                self.reachedEnd = page.count < limit
                self.hasLoaded = true
                self.isLoading = false
                self.errorMessage = nil
                if let sha = self.selectedSHA, self.list.row(of: sha) == nil { self.clearSelection() }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.token == token else { return }
                self.errorMessage = GitErrorPresentation.message(for: error)
                self.hasLoaded = true
                self.isLoading = false
            }
        }
    }

    /// 下一页（表格滚到末尾附近时调用）。
    func loadMore() {
        guard let request, let source, hasLoaded, !isLoading, !reachedEnd else { return }
        let token = token
        let skip = commits.count
        let pageSize = pageSize
        isLoading = true
        task = Task { [weak self] in
            do {
                let page = try await Self.fetch(client: source.client, repository: source.repository, range: request.range,
                                                skip: skip, limit: pageSize, remoteNames: source.remoteNames)
                guard let self, self.token == token, self.commits.count == skip else { return }
                // 保险：两页之间引用变了导致重复时丢掉重复项（下一次重读会整表换掉）。
                let known = Set(self.commits.suffix(pageSize).map(\.sha))
                self.replace(with: self.commits + page.filter { !known.contains($0.sha) }, sameGeneration: true)
                self.reachedEnd = page.count < pageSize
                self.isLoading = false
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.token == token else { return }
                self.errorMessage = GitErrorPresentation.message(for: error)
                self.isLoading = false
            }
        }
    }

    /// 等正在读的那一页读完（测试用）。
    func waitForCurrentLoad() async {
        while isLoading, let task {
            await task.value
            if self.task == task { return }
        }
    }

    func select(sha: String) {
        guard let source, let row = list.row(of: sha) else { return }
        selectedSHA = sha
        detail.show(list.commits[row], repository: source.repository, client: source.client)
    }

    func clearSelection() {
        selectedSHA = nil
        detail.clear()
    }

    func reset() {
        task?.cancel()
        token += 1
        request = nil
        source = nil
        replace(with: [])
        hasLoaded = false
        isLoading = false
        reachedEnd = false
        errorMessage = nil
        clearSelection()
    }

    /// 换上新列表。追加一页时 `generation` 不变（表格只补行，不整表重载）。
    private func replace(with newCommits: [GitCommit], sameGeneration: Bool = false) {
        commits = newCommits
        if !sameGeneration { generation += 1 }
        list = CommitList(commits: newCommits, generation: generation)
    }

    @concurrent
    private static func fetch(client: GitClient, repository: URL, range: String, skip: Int, limit: Int,
                              remoteNames: Set<String>) async throws -> [GitCommit] {
        try await client.log(in: repository, range: range, limit: limit, skip: skip, remoteNames: remoteNames)
    }
}
