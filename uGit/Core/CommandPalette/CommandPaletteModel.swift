import Foundation
import Observation

/// 一次打开的 ⌘K：查询、结果、高亮行。
///
/// - 候选分两块：在内存的（仓库、分支、tag、储藏、命令等，打开时构造一次）与仓库索引（文件、提交，`CommandPaletteIndex`
///   在后台读，读完再搜一遍当前查询）；
/// - 候选总数小（没打开仓库，或仓库很小）时每次按键同步过滤；多了就去抖 40 ms、在后台线程过滤，新结果回来前保留
///   旧结果（不闪空），新的按键会取消还没跑完的那次；
/// - ↩ 时后台搜索还没回来就先等它，免得打开的是上一次查询的第一项。
@Observable
final class CommandPaletteModel {
    /// 不超过这么多候选时直接在主线程过滤（一次不到 1 ms）。
    static let defaultSynchronousLimit = 3_000
    static let debounce = Duration.milliseconds(40)

    private(set) var query = ""
    private(set) var results: CommandPaletteResults = .empty
    private(set) var highlight = SwitcherHighlight()
    /// 后台搜索还没回来（↩ 要先等它，见 `confirm()`）。
    private(set) var isSearching = false

    @ObservationIgnored let window: WindowModel
    @ObservationIgnored let hosting: RepositoryHostingModel?
    @ObservationIgnored private var repositories: [CommandPaletteEntry] = []
    @ObservationIgnored private var content: [CommandPaletteEntry] = []
    @ObservationIgnored private var snapshot: CommandPaletteIndex.Snapshot?
    @ObservationIgnored private var searchTask: Task<Void, Never>?
    @ObservationIgnored private let synchronousLimit: Int

    /// - Parameter synchronousLimit: 候选总数不超过它时同步过滤（测试设 0 走后台路径）。
    init(window: WindowModel, hosting: RepositoryHostingModel?, synchronousLimit: Int = defaultSynchronousLimit) {
        self.window = window
        self.hosting = hosting
        self.synchronousLimit = synchronousLimit
        rebuildCandidates()
        if let repository = window.repository {
            repository.paletteIndex.refresh(repository: repository.root, client: repository.client,
                                            stamp: CommandPaletteIndex.Stamp(status: repository.status))
        }
        search()
    }

    var hasRepository: Bool { window.repository != nil }
    var isIndexLoading: Bool { window.repository?.paletteIndex.isLoading ?? false }

    func update(query: String) {
        guard query != self.query else { return }
        self.query = query
        search()
    }

    /// 仓库索引读完（快照换了）：换上新快照、重搜当前查询（高亮不动，免得用户正在 ↓ 时跳回第一行）。
    /// 在内存的候选（分支、命令等）打开时已经建好，和索引无关，不重建。
    func indexDidChange() {
        snapshot = window.repository?.paletteIndex.snapshot
        search(keepHighlight: true)
    }

    func hover(_ index: Int) { highlight.hover(index) }
    func move(_ delta: Int) { highlight.move(delta, count: results.flat.count) }

    /// 高亮的那一项（↩ 打开它）。
    var highlightedEntry: CommandPaletteEntry? {
        let flat = results.flat
        return flat.indices.contains(highlight.index) ? flat[highlight.index] : nil
    }

    /// ↩：后台搜索还没回来时先等它，再取高亮项。
    func confirm() async -> CommandPaletteEntry? {
        await searchTask?.value
        return highlightedEntry
    }

    // MARK: -

    private func rebuildCandidates() {
        let repository = window.repository
        repositories = CommandPaletteSource.repositoryEntries(window.library.items, currentPath: repository?.root.path)
        if let repository {
            content = CommandPaletteSource.repositoryContent(repository, hosting: hosting)
            snapshot = repository.paletteIndex.snapshot
        } else {
            content = []
            snapshot = nil
        }
    }

    private func search(keepHighlight: Bool = false) {
        searchTask?.cancel()
        searchTask = nil
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else {
            apply(CommandPaletteSource.defaultResults(repositories: repositories, repository: window.repository), keepHighlight: keepHighlight)
            return
        }
        let corpora = [repositories, content, snapshot?.files ?? [], snapshot?.commits ?? []]
        let unlimited: Set<CommandPaletteGroup> = window.repository == nil ? [.repositories] : []
        let total = corpora.reduce(0) { $0 + $1.count }
        if total <= synchronousLimit {
            apply(CommandPaletteSearch.search(needle, in: corpora, unlimited: unlimited) ?? .empty, keepHighlight: keepHighlight)
            return
        }
        isSearching = true
        searchTask = Task { [weak self] in
            try? await Task.sleep(for: Self.debounce)
            guard !Task.isCancelled else { return }
            let found = await Self.searchInBackground(needle, corpora: corpora, unlimited: unlimited)
            guard let self, !Task.isCancelled, let found else { return }
            self.apply(found, keepHighlight: keepHighlight)
        }
    }

    private func apply(_ results: CommandPaletteResults, keepHighlight: Bool) {
        self.results = results
        isSearching = false
        if keepHighlight {
            highlight.clamp(count: results.flat.count)
        } else {
            highlight.reset()
        }
    }

    @concurrent
    private static func searchInBackground(_ query: String, corpora: [[CommandPaletteEntry]],
                                           unlimited: Set<CommandPaletteGroup>) async -> CommandPaletteResults? {
        CommandPaletteSearch.search(query, in: corpora, unlimited: unlimited)
    }
}
