import Foundation
import Observation
import GitKit
import os

/// History 页：分页加载提交列表，选中提交后加载改动文件与 diff。
///
/// - 每页 200 条（`pageSize`），列表滚到末尾附近时 `loadMore()` 取下一页（`--skip`）；
/// - `reload()` 取第一页，并取消还在进行中的翻页（后来者优先）；新数据到达前旧列表保留，不闪空；
/// - `generation` 在整表替换时递增，列表视图据此判断是追加行还是整表重载。
@Observable
final class HistoryModel {
    static let pageSize = 200
    private static let logger = Logger(subsystem: "com.uozi.uGit", category: "perf")

    struct Detail: Equatable {
        var commit: GitCommit
        var files: [GitChangedFile]
        /// 增删行数合计（读不到时为 nil）。
        var stats: GitDiffStat?
    }

    private(set) var commits: [GitCommit] = [] { didSet { list = CommitList(commits: commits, generation: generation) } }
    private(set) var generation = 0 { didSet { list = CommitList(commits: commits, generation: generation) } }
    /// 交给提交表格的数据（引用类型，`commits` / `generation` 变了才换一个新的，U5）。
    private(set) var list = CommitList(commits: [], generation: 0)
    private(set) var isLoadingPage = false
    private(set) var reachedEnd = false
    private(set) var errorMessage: String?
    /// 最近一次第一页的耗时（状态栏 / 性能观察用）。
    private(set) var firstPageDuration: Duration?
    private(set) var hasLoaded = false
    /// 当前分支还没推送的提交（列表行尾画「未推送」标识，同 GitHub Desktop）。随第一页一起读，读不到时为空。
    private(set) var unpushedSHAs: Set<String> = []

    private(set) var selectedSHA: String?
    /// 表格里选中的全部提交（列表顺序：新 → 旧）。只选一个时等于 `[selectedSHA]`；多选时 `selectedSHA` 为 nil，
    /// 详情栏改成「比较」（`comparison`）。
    private(set) var selectedSHAs: [String] = []
    /// 多选时的比较（两点 / 三点 / 区间），结果用同一个 diff 区显示。
    private(set) var comparison: Comparison?
    /// 比较方式（多选时详情栏顶部的分段控件，换了就重算）。
    private(set) var compareMode: CompareMode = .range
    private(set) var detail: Detail?
    private(set) var isLoadingDetail = false
    /// 读选中提交的改动文件失败（与列表的 `errorMessage` 分开：详情失败不该当成整张列表读不到）。
    private(set) var detailErrorMessage: String?
    private(set) var selectedFilePath: String?
    let diff = DiffSlot()

    /// 多选比较的方式。新 = 列表里靠上的那个，旧 = 靠下的那个。
    enum CompareMode: String, CaseIterable, Identifiable {
        /// 所选提交带来的全部改动：`旧^..新`（同 GitHub Desktop 多选；最旧的是根提交时从空树算起）。
        case range
        /// 两点：`git diff 旧 新`（不含旧提交自己的改动）。
        case twoDot
        /// 三点：`git diff 旧...新`（从两者的合并基础到新）。
        case threeDot

        var id: String { rawValue }

        var title: String {
            switch self {
            case .range: String(localized: "所选改动")
            case .twoDot: String(localized: "两点")
            case .threeDot: String(localized: "三点")
            }
        }
    }

    struct Comparison: Equatable {
        /// 参与比较的提交（列表顺序，新 → 旧）。
        var shas: [String]
        var mode: CompareMode
        var base: String
        var head: String
        var files: [GitChangedFile]?
        var errorMessage: String?

        var target: (base: String, head: String, threeDot: Bool) { (base, head, mode == .threeDot) }
    }

    @ObservationIgnored private var pageTask: Task<Void, Never>?
    @ObservationIgnored private var pageToken = 0
    @ObservationIgnored private var detailTask: Task<Void, Never>?

    var selectedCommit: GitCommit? {
        guard let selectedSHA else { return nil }
        return detail?.commit.sha == selectedSHA ? detail?.commit : commits.first { $0.sha == selectedSHA }
    }

    // MARK: - 分页

    func reload(repository: URL, client: GitClient, remoteNames: Set<String>) {
        pageTask?.cancel()
        pageToken += 1
        let token = pageToken
        isLoadingPage = true
        let started = ContinuousClock.now
        // 立即发出去，不等主线程手上的活（刚打开时是第一帧）干完。
        pageTask = Task.immediate { [weak self] in
            do {
                async let unpushed = try? client.unpushedCommitSHAs(in: repository)
                let page = try await Self.fetch(client: client, repository: repository, skip: 0, limit: Self.pageSize, remoteNames: remoteNames)
                let unpushedSHAs = await unpushed ?? []
                guard let self, self.pageToken == token else { return }
                if unpushedSHAs != self.unpushedSHAs { self.unpushedSHAs = unpushedSHAs }
                let duration = ContinuousClock.now - started
                self.firstPageDuration = duration
                Self.logger.notice("history first page: \(page.count) commits in \(duration.components.attoseconds / 1_000_000_000_000_000 + duration.components.seconds * 1000) ms")
                // 顶部没变（只是文件监听触发的重读）时保留已经翻出来的后续页。
                let unchanged = !page.isEmpty && self.commits.count >= page.count && Array(self.commits.prefix(page.count)) == page
                if !unchanged {
                    self.commits = page
                    self.generation += 1
                    self.reachedEnd = page.count < Self.pageSize
                }
                self.errorMessage = nil
                self.hasLoaded = true
                self.isLoadingPage = false
                // 选中的提交不在新列表里（比如被 amend 掉了）时清掉详情。
                let known = Set(self.commits.map(\.sha))
                if let sha = self.selectedSHA, !known.contains(sha) {
                    self.clearSelection()
                } else if self.comparison != nil, !self.selectedSHAs.allSatisfy(known.contains) {
                    self.clearSelection()
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.pageToken == token else { return }
                self.errorMessage = GitErrorPresentation.message(for: error)
                self.isLoadingPage = false
                self.hasLoaded = true
            }
        }
    }

    func loadMore(repository: URL, client: GitClient, remoteNames: Set<String>) {
        _ = startLoadingMore(limit: Self.pageSize, repository: repository, client: client, remoteNames: remoteNames)
    }

    /// 等正在读的那一页（第一页或翻页）读完；读的过程中被新的重读顶掉时接着等新的。没有在读就立刻返回
    /// （从没开始读的不会等：调用方先 `ensureHistoryLoaded`）。
    func waitForCurrentPage() async {
        while isLoadingPage, let task = pageTask {
            await task.value
            // 同一个任务结束了还标着在读（被 `reset` 之类取消、没接新任务）：不再等。
            if pageTask == task { return }
        }
    }

    /// 一次把列表读到至少 `count` 条（⌘K 定位较早的提交：直接读到那里，不一页页翻）。正在翻页时先等它结束；
    /// 已经够了或读到底了就不读。
    func loadThrough(count: Int, repository: URL, client: GitClient, remoteNames: Set<String>) async {
        await waitForCurrentPage()
        guard commits.count < count else { return }
        let missing = count - commits.count
        let limit = (missing + Self.pageSize - 1) / Self.pageSize * Self.pageSize
        await startLoadingMore(limit: limit, repository: repository, client: client, remoteNames: remoteNames)?.value
    }

    private func startLoadingMore(limit: Int, repository: URL, client: GitClient, remoteNames: Set<String>) -> Task<Void, Never>? {
        guard !isLoadingPage, !reachedEnd, hasLoaded else { return nil }
        let token = pageToken
        let skip = commits.count
        isLoadingPage = true
        let task = Task { [weak self] in
            do {
                let page = try await Self.fetch(client: client, repository: repository, skip: skip, limit: limit, remoteNames: remoteNames)
                guard let self, self.pageToken == token, self.commits.count == skip else { return }
                // 保险：首页重载后 skip 对不上时丢弃这一页。
                let known = Set(self.commits.suffix(Self.pageSize).map(\.sha))
                self.commits.append(contentsOf: page.filter { !known.contains($0.sha) })
                Self.logger.notice("history page at skip \(skip): \(page.count) commits")
                self.reachedEnd = page.count < limit
                self.isLoadingPage = false
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.pageToken == token else { return }
                self.errorMessage = GitErrorPresentation.message(for: error)
                self.isLoadingPage = false
            }
        }
        pageTask = task
        return task
    }

    @concurrent
    private static func fetch(client: GitClient, repository: URL, skip: Int, limit: Int,
                              remoteNames: Set<String>) async throws -> [GitCommit] {
        try await client.log(in: repository, limit: limit, skip: skip, remoteNames: remoteNames)
    }

    // MARK: - 详情

    /// 表格的选择变了（⌘ / shift 多选）：一个 → 详情；多个 → 比较。
    func select(shas: [String], repository: URL, client: GitClient) {
        let ordered = orderedByList(shas)
        switch ordered.count {
        case 0:
            clearSelection()
        case 1:
            select(sha: ordered[0], repository: repository, client: client)
        default:
            guard ordered != selectedSHAs || comparison == nil else { return }
            compare(ordered, repository: repository, client: client)
        }
    }

    /// 选中的提交对象（列表顺序）。
    var selectedCommits: [GitCommit] {
        let wanted = Set(selectedSHAs)
        return commits.filter { wanted.contains($0.sha) }
    }

    func setCompareMode(_ mode: CompareMode, repository: URL, client: GitClient) {
        guard mode != compareMode else { return }
        compareMode = mode
        if comparison != nil { compare(selectedSHAs, repository: repository, client: client) }
    }

    private func orderedByList(_ shas: [String]) -> [String] {
        let wanted = Set(shas)
        let inList = commits.lazy.map(\.sha).filter(wanted.contains)
        let known = Set(inList)
        return Array(inList) + shas.filter { !known.contains($0) }
    }

    private func compare(_ shas: [String], repository: URL, client: GitClient) {
        detailTask?.cancel()
        selectedSHA = nil
        selectedSHAs = shas
        detail = nil
        selectedFilePath = nil
        diff.clear()
        guard let newest = shas.first, let oldest = shas.last else { return }
        let mode = compareMode
        let oldestCommit = commits.first { $0.sha == oldest }
        isLoadingDetail = true
        comparison = Comparison(shas: shas, mode: mode, base: oldest, head: newest, files: nil)
        detailTask = Task { [weak self] in
            do {
                var base = oldest
                if mode == .range {
                    if let parent = oldestCommit?.parents.first {
                        base = parent
                    } else {
                        base = try await client.emptyTreeSHA(in: repository)
                    }
                }
                let files = try await client.changedFiles(in: repository, base: base, head: newest, threeDot: mode == .threeDot)
                guard let self, self.selectedSHAs == shas, self.compareMode == mode else { return }
                self.comparison = Comparison(shas: shas, mode: mode, base: base, head: newest, files: files)
                self.isLoadingDetail = false
                if let first = files.first { self.selectFile(first, repository: repository, client: client) }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.selectedSHAs == shas else { return }
                self.comparison?.files = []
                self.comparison?.errorMessage = GitErrorPresentation.message(for: error)
                self.isLoadingDetail = false
            }
        }
    }

    func select(sha: String, repository: URL, client: GitClient) {
        guard selectedSHA != sha || comparison != nil else { return }
        comparison = nil
        selectedSHAs = [sha]
        selectedSHA = sha
        selectedFilePath = nil
        detailErrorMessage = nil
        diff.clear()
        detailTask?.cancel()
        isLoadingDetail = true
        let commit = commits.first { $0.sha == sha }
        detailTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await CommitChanges.load(sha, repository: repository, client: client) { files in
                    guard self.selectedSHA == sha, let commit else { return }
                    self.detail = Detail(commit: commit, files: files)
                    self.isLoadingDetail = false
                    if let first = files.first {
                        self.selectFile(first, repository: repository, client: client)
                    }
                } onStats: { stats in
                    guard self.selectedSHA == sha, self.detail?.commit.sha == sha else { return }
                    self.detail?.stats = stats
                }
            } catch is CancellationError {
                return
            } catch {
                guard self.selectedSHA == sha else { return }
                self.detail = commit.map { Detail(commit: $0, files: []) }
                self.detailErrorMessage = GitErrorPresentation.message(for: error)
                self.isLoadingDetail = false
            }
        }
    }

    func selectFile(_ file: GitChangedFile, repository: URL, client: GitClient) {
        let target: GitDiffTarget
        if let comparison, let files = comparison.files, files.contains(file) {
            target = .compare(base: comparison.base, head: comparison.head, threeDot: comparison.mode == .threeDot)
        } else if let sha = selectedSHA {
            target = .commit(sha)
        } else {
            return
        }
        selectedFilePath = file.path
        let paths = [file.oldPath, file.path].compactMap { $0 }
        diff.load(DiffLoader.Request(repository: repository, target: target, paths: paths), client: client)
    }

    func clearSelection() {
        detailTask?.cancel()
        selectedSHA = nil
        selectedSHAs = []
        comparison = nil
        detail = nil
        detailErrorMessage = nil
        selectedFilePath = nil
        isLoadingDetail = false
        diff.clear()
    }

    func reset() {
        pageTask?.cancel()
        pageToken += 1
        commits = []
        unpushedSHAs = []
        generation += 1
        reachedEnd = false
        hasLoaded = false
        isLoadingPage = false
        errorMessage = nil
        clearSelection()
    }
}

/// 交给提交表格（`CommitTableView`）的提交列表：装在引用类型里，SwiftUI 比较 representable 时只比一个指针，
/// 不再逐字段反射比较几万个 `GitCommit`（ux-lessons U5 / A5）。sha → 行号的索引第一次查选中时才建，每个
/// 实例建一次。
final class CommitList {
    let commits: [GitCommit]
    /// 整表替换时递增（见 `HistoryModel.generation`）。
    let generation: Int
    private var index: [String: Int]?

    init(commits: [GitCommit], generation: Int) {
        self.commits = commits
        self.generation = generation
    }

    var count: Int { commits.count }
    var lastSHA: String? { commits.last?.sha }

    func row(of sha: String) -> Int? {
        if index == nil {
            var built = [String: Int](minimumCapacity: commits.count)
            for (row, commit) in commits.enumerated() where built[commit.sha] == nil { built[commit.sha] = row }
            index = built
        }
        return index?[sha]
    }
}
