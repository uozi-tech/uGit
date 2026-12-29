import Foundation
import Observation
import OSLog
import GitKit
import GitGraphKit

/// 交给图谱表格的一份快照。大数组装在 `final class` 里，representable 比较的是引用和 `generation`，
/// 不在每次 `updateNSView` 时逐元素比较 4 万条提交。
final class GraphSnapshot {
    /// 表格里的行（搜索时只含命中的提交），下标即行号。
    let commits: [GitCommit]
    let layout: GraphLayout
    /// sha → 行号，第一次查时才建（同 `CommitList`）：追加一批就换一个快照，不必每批都重建整张表。
    private var index: [String: Int]?
    /// 整表替换（重新加载、换过滤条件）时递增；只是追加一批时不变。
    let generation: Int
    /// 追加批次时，这一行起旧行的绘制可能变了（`GraphLayoutEngine.append` 的返回值），要重画；
    /// 整表替换时为 0。
    let firstAffectedRow: Int

    init(commits: [GitCommit], layout: GraphLayout, generation: Int, firstAffectedRow: Int) {
        self.commits = commits
        self.layout = layout
        self.generation = generation
        self.firstAffectedRow = firstAffectedRow
    }

    func row(of sha: String) -> Int? {
        if index == nil {
            var built = [String: Int](minimumCapacity: commits.count)
            for (row, commit) in commits.enumerated() where built[commit.sha] == nil { built[commit.sha] = row }
            index = built
        }
        return index?[sha]
    }

    static let empty = GraphSnapshot(commits: [], layout: GraphLayout.build([]), generation: 0, firstAffectedRow: 0)

    var rowCount: Int { commits.count }
}

/// Git Graph 页：`git log --all --topo-order` 每批 100 条，布局在 `GitGraphKit`。
///
/// - 布局增量：追加一批时用 `GraphLayoutEngine.append` 续跑，前面的行不变（只重画受影响的尾部）；
/// - 搜索：只在已加载的提交里找（SHA / 标题 / 作者 / 引用名），命中的提交单独布局，父提交不在结果里就画成
///   延伸出屏幕。滚到结果末尾会继续加载下一批；
/// - 按分支过滤：直接让 git 只列该引用及其祖先（`GitLogParser.graphArguments(revision:)`），不受已加载
///   批次的限制；
/// - refs 变化（提交、切分支、fetch）后重读：一次取回已加载的条数，提交序列没变就什么也不做，滚动位置不丢。
@Observable
final class GraphModel {
    static let batchSize = GitLogParser.graphBatchSize
    /// 每批条数（测试可以调小）。
    let batchSize: Int

    init(batchSize: Int = GraphModel.batchSize) {
        self.batchSize = batchSize
    }
    private static let logger = Logger(subsystem: "com.uozi.uGit", category: "perf")

    private(set) var snapshot = GraphSnapshot.empty
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var reachedEnd = false
    private(set) var errorMessage: String?
    /// 已加载的提交数（不受搜索影响）。
    private(set) var loadedCount = 0
    /// 最近一次第一批的耗时（git + 解析 + 布局，探针用）。
    private(set) var firstBatchDuration: Duration?

    /// 搜索框的文字（立即更新）；表格在停止输入 120ms 后才按它重新布局。
    private(set) var searchText = ""
    /// 当前生效的搜索词（归一化后）：`snapshot` 的行与布局都按它算。
    private(set) var appliedSearch = ""
    /// 最近一次要求的搜索词（`applySearch` 一开始就记下）。布局在后台算，期间可能又来了重读或新的搜索：
    /// 重读按它布局、搜索按代号判断自己是不是最新的，保证行（`visible(commits, appliedSearch)`）和布局出自同一个词。
    @ObservationIgnored private var requestedSearch = ""
    @ObservationIgnored private var searchGeneration = 0
    /// 只看这些修订（引用名或 sha）及其祖先；空数组为全部引用。图谱页的分支过滤是一个引用，
    /// 工作树页的图谱是「工作树 HEAD + 基准分支」等多个修订。
    private(set) var revisions: [String] = []
    /// 按分支过滤：完整引用名（`refs/heads/main`）；`nil` 为全部分支（或多个修订，图谱页不会这样设）。
    var branchFilter: String? { revisions.count == 1 ? revisions[0] : nil }

    private(set) var selectedSHA: String?
    let detail = CommitDetailModel()

    @ObservationIgnored private var commits: [GitCommit] = []
    @ObservationIgnored private var engine = GraphLayoutEngine()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private var token = 0
    @ObservationIgnored private var source: Source?

    /// 读提交需要的东西（`RepositoryModel` 在第一次进入图谱页时交进来）。
    struct Source {
        var repository: URL
        var client: GitClient
        var remoteNames: Set<String>
    }

    var selectedCommit: GitCommit? {
        guard let selectedSHA else { return nil }
        return snapshot.row(of: selectedSHA).map { snapshot.commits[$0] } ?? commits.first { $0.sha == selectedSHA }
    }

    var isSearching: Bool { !appliedSearch.isEmpty }

    // MARK: - 加载

    /// 第一批（或 refs 变化后的重读：一次取回已加载的条数）。
    func reload(_ source: Source) {
        self.source = source
        loadTask?.cancel()
        token += 1
        let token = token
        let revisions = revisions
        let limit = max(batchSize, commits.count)
        isLoading = true
        let started = ContinuousClock.now
        loadTask = Task { [weak self] in
            do {
                let page = try await Self.fetch(source, revisions: revisions, limit: limit, skip: 0)
                guard let self, self.token == token else { return }
                self.reachedEnd = page.count < limit
                // 提交没变但有一次搜索交给了这次重读（它算完时重读已经开始）：照样重新布局。
                if page != self.commits || !self.hasLoaded || self.requestedSearch != self.appliedSearch {
                    // 布局期间搜索词又变了就按新词重算：发布出去的布局必须和 `appliedSearch` 对得上
                    // （否则行数和布局行数不一致，`GraphLayout.row` 越界）。
                    var search = self.requestedSearch
                    var engine = await Self.layoutEngine(for: Self.visible(page, search: search))
                    while self.token == token, self.requestedSearch != search {
                        search = self.requestedSearch
                        engine = await Self.layoutEngine(for: Self.visible(page, search: search))
                    }
                    guard self.token == token else { return }
                    self.commits = page
                    self.appliedSearch = search
                    self.engine = engine
                    self.publish(firstAffectedRow: 0, replacing: true)
                }
                let duration = ContinuousClock.now - started
                if !self.hasLoaded {
                    self.firstBatchDuration = duration
                    Self.logger.notice("graph first batch: \(page.count) commits in \(duration.milliseconds) ms")
                }
                self.hasLoaded = true
                self.errorMessage = nil
                self.isLoading = false
                if let sha = self.selectedSHA, !self.commits.contains(where: { $0.sha == sha }) {
                    self.clearSelection()
                } else if let commit = self.selectedCommit {
                    self.detail.show(commit, repository: source.repository, client: source.client)
                }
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

    /// 等正在读的那一批读完（读的过程中被新的重读顶掉时接着等新的）；没有在读就立刻返回。
    func waitForCurrentLoad() async {
        while isLoading, let task = loadTask {
            await task.value
            // 同一个任务结束了还标着在读（被取消、没接新任务）：不再等。
            if loadTask == task { return }
        }
    }

    /// 下一批（表格滚到末尾附近时调用）。
    func loadMore() {
        guard let source, !isLoading, !reachedEnd, hasLoaded else { return }
        let token = token
        let skip = commits.count
        let revisions = revisions
        let batchSize = batchSize
        isLoading = true
        loadTask = Task { [weak self] in
            do {
                let page = try await Self.fetch(source, revisions: revisions, limit: batchSize, skip: skip)
                guard let self, self.token == token, self.commits.count == skip else { return }
                // 保险：两批之间引用变了导致重复时丢掉重复项（下一次 refs 刷新会整表重读）。
                let known = Set(self.commits.suffix(batchSize).map(\.sha))
                let fresh = page.filter { !known.contains($0.sha) }
                // 布局在后台续跑：主干那条线在根提交加载进来之前一直没画完，每批都要从它重算，翻到上万行时一次
                // 要十几毫秒，放主线程上滚动会掉帧。期间搜索生效了（引擎换成按新词布局的）就在新引擎上重来。
                var search: String
                var visible: [GitCommit]
                var extended: (engine: GraphLayoutEngine, firstAffectedRow: Int)
                repeat {
                    search = self.appliedSearch
                    visible = Self.visible(fresh, search: search)
                    extended = await Self.extend(self.engine, with: visible)
                    guard self.token == token else { return }
                } while self.appliedSearch != search
                self.commits.append(contentsOf: fresh)
                self.engine = extended.engine
                self.reachedEnd = page.count < batchSize
                self.isLoading = false
                self.publish(search.isEmpty ? self.commits : self.snapshot.commits + visible, firstAffectedRow: extended.firstAffectedRow, replacing: false)
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.token == token else { return }
                self.errorMessage = GitErrorPresentation.message(for: error)
                self.isLoading = false
            }
        }
    }

    @concurrent
    private static func fetch(_ source: Source, revisions: [String], limit: Int, skip: Int) async throws -> [GitCommit] {
        try await source.client.graphLog(in: source.repository, revisions: revisions, limit: limit, skip: skip, remoteNames: source.remoteNames)
    }

    @concurrent
    private static func layoutEngine(for commits: [GitCommit]) async -> GraphLayoutEngine {
        GraphLayoutEngine(commits: commits.map(input))
    }

    @concurrent
    private static func extend(_ engine: GraphLayoutEngine, with commits: [GitCommit]) async -> (engine: GraphLayoutEngine, firstAffectedRow: Int) {
        var engine = engine
        let firstAffectedRow = engine.append(commits.map(input))
        return (engine, firstAffectedRow)
    }

    /// 整表重来：按生效的搜索词重新筛一遍。
    private func publish(firstAffectedRow: Int, replacing: Bool) {
        publish(Self.visible(commits, search: appliedSearch), firstAffectedRow: firstAffectedRow, replacing: replacing)
    }

    /// `visible` 与 `engine` 的布局必须逐行对应。
    private func publish(_ visible: [GitCommit], firstAffectedRow: Int, replacing: Bool) {
        if replacing { generation += 1 }
        snapshot = GraphSnapshot(commits: visible, layout: engine.layout, generation: generation,
                                 firstAffectedRow: replacing ? 0 : firstAffectedRow)
        loadedCount = commits.count
    }

    // MARK: - 搜索与过滤

    func setSearchText(_ text: String) {
        guard text != searchText else { return }
        searchText = text
        searchTask?.cancel()
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled else { return }
            await self?.applySearch(GraphFilter.normalize(text))
        }
    }

    /// 立即按 `query` 重新布局（测试与回车用）。
    ///
    /// 布局在后台算；算完时若已有更新的搜索就放弃，若期间来了重读就交给重读（它按 `requestedSearch` 布局），
    /// 若只是翻页多了提交就按新的提交重算。
    func applySearch(_ query: String) async {
        requestedSearch = query
        searchGeneration += 1
        let generation = searchGeneration
        while query != appliedSearch {
            let commits = commits
            let token = token
            let engine = await Self.layoutEngine(for: Self.visible(commits, search: query))
            guard searchGeneration == generation, self.token == token else { return }
            // 翻页追加、或重读换了内容（同样条数也可能不同）：按现在的提交重算。
            guard self.commits == commits else { continue }
            appliedSearch = query
            self.engine = engine
            publish(firstAffectedRow: 0, replacing: true)
        }
    }

    /// 只看某个引用及其祖先；`nil` 恢复全部分支。
    func setBranchFilter(_ refName: String?) {
        setRevisions(refName.map { [$0] } ?? [])
    }

    /// 换来源与修订一起读（工作树页换工作树 / 基准 / 范围时）：修订变了先清空再读，没变就是安静的重读。
    func load(_ source: Source, revisions newRevisions: [String]) {
        guard newRevisions != revisions else {
            reload(source)
            return
        }
        self.source = source
        setRevisions(newRevisions)
    }

    /// 只看这些修订及其祖先（空数组为全部引用）。没变就不动；变了清空已加载的提交，有来源时重读。
    /// 选中的提交不在新结果里时由重读清掉。
    func setRevisions(_ newRevisions: [String]) {
        guard newRevisions != revisions else { return }
        revisions = newRevisions
        commits = []
        engine = GraphLayoutEngine()
        hasLoaded = false
        reachedEnd = false
        publish(firstAffectedRow: 0, replacing: true)
        if let source { reload(source) }
    }

    private static func visible(_ commits: [GitCommit], search: String) -> [GitCommit] {
        guard !search.isEmpty else { return commits }
        return commits.filter { GraphFilter.matchesSearch(input($0), query: search) }
    }

    // MARK: - 选中

    func select(sha: String) {
        guard let source, let row = snapshot.row(of: sha) else { return }
        selectedSHA = sha
        detail.show(snapshot.commits[row], repository: source.repository, client: source.client)
    }

    func clearSelection() {
        selectedSHA = nil
        detail.clear()
    }

    func reset() {
        loadTask?.cancel()
        searchTask?.cancel()
        token += 1
        commits = []
        engine = GraphLayoutEngine()
        hasLoaded = false
        isLoading = false
        reachedEnd = false
        errorMessage = nil
        searchText = ""
        appliedSearch = ""
        requestedSearch = ""
        searchGeneration += 1
        revisions = []
        source = nil
        clearSelection()
        publish(firstAffectedRow: 0, replacing: true)
    }

    // MARK: - GitKit → GitGraphKit

    /// 把提交转成布局输入：引用换成图谱的四类（本地 / 远端 / tag / HEAD），`origin/HEAD` 这种符号引用不要。
    nonisolated static func input(_ commit: GitCommit) -> GraphCommitInput {
        var refs: [GraphRef] = []
        var isTip = false
        for ref in commit.refs {
            switch ref {
            case .detachedHead:
                refs.append(GraphRef(kind: .headRef, name: "HEAD", fullName: "HEAD"))
                isTip = true
            case .localBranch(let name, let isHead):
                refs.append(GraphRef(kind: .head, name: name, fullName: "refs/heads/\(name)"))
                if isHead { isTip = true }
            case .remoteBranch(let remote, let branch):
                guard branch != "HEAD" else { continue }
                refs.append(GraphRef(kind: .remote, name: "\(remote)/\(branch)", fullName: "refs/remotes/\(remote)/\(branch)"))
            case .tag(let name):
                refs.append(GraphRef(kind: .tag, name: name, fullName: "refs/tags/\(name)"))
            case .other:
                continue
            }
        }
        return GraphCommitInput(sha: commit.sha, parents: commit.parents, refs: refs, isCurrentBranchTip: isTip,
                                summary: commit.subject, authorName: commit.author.name)
    }
}

extension Duration {
    /// 整毫秒（日志用）。
    var milliseconds: Int64 {
        components.seconds * 1000 + components.attoseconds / 1_000_000_000_000_000
    }
}
