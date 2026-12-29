import Foundation
import Observation
import GitKit

/// 工作树页：列表（主 / linked / 分离 / 锁定 / 可清理）。写操作（新建 / 删除 / prune）在
/// `RepositoryModel+Worktree.swift`，经 `perform` 走统一的进行中状态与失败提示。
@Observable
final class WorktreesModel {
    private(set) var worktrees: [GitWorktree] = []
    /// 各工作树根目录里的 uService 工作区配置（`*.uservice`），按工作树路径存；没有的不在里面。
    private(set) var serviceConfigs: [String: [URL]] = [:]
    private(set) var hasLoaded = false
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    var selectedPath: String?
    /// 详情栏当前的标签。
    var detailTab: WorktreeDetailTab = .overview
    /// 用户在下拉里选的基准分支（完整引用名）；`nil` 为仓库的默认分支（`RepositoryModel.worktreeBaseRef`）。
    var baseOverride: String?
    /// 「提交」标签的范围。
    var commitScope: WorktreeHistoryModel.Scope = .unique
    /// 「图谱」标签的范围。
    var graphScope: WorktreeGraphScope = .selected
    /// 详情栏「改动」（选中工作树的只读预览）。
    let changes = WorktreeChangesModel()
    /// 详情栏「提交」。
    let history = WorktreeHistoryModel()
    /// 详情栏「图谱」：独立于图谱页的一份，换范围不影响图谱页。
    let graph = GraphModel()
    /// 列表行与「概览」的状态汇总。
    let summaries = WorktreeSummaryStore()
    /// 图谱上挂工作树芯片用：别的工作树的 HEAD（列表变了才换实例，表格据此重配可见行）。
    private(set) var graphTips = GraphWorktreeTips.empty
    /// 列表排序与「只看有改动的」（跟着仓库模型，不持久化）。
    var listOrder: WorktreeListOrder = .git
    var onlyWithChanges = false
    /// 工作树页出现过：列表重读后才刷新状态汇总（`RepositoryModel.ensureWorktreeSummaries`）。
    @ObservationIgnored var summariesRequested = false

    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private var token = 0

    var mainWorktree: GitWorktree? { worktrees.first { $0.isMain } }
    var selected: GitWorktree? { worktrees.first { $0.path == selectedPath } }
    var hasPrunable: Bool { worktrees.contains(where: \.isPrunable) }

    /// 重读列表；读成功后调 `onLoaded`（`RepositoryModel.reloadWorktreeList` 接着刷新状态汇总与详情）。
    func reload(repository: URL, client: GitClient, onLoaded: @escaping () -> Void = {}) {
        task?.cancel()
        token += 1
        let token = token
        isLoading = true
        task = Task { [weak self] in
            do {
                let (list, serviceConfigs) = try await Self.fetch(client: client, repository: repository)
                guard let self, self.token == token else { return }
                if list != self.worktrees || !self.hasLoaded {
                    self.worktrees = list
                    self.graphTips = GraphWorktreeTips.build(list, excluding: repository)
                }
                if serviceConfigs != self.serviceConfigs { self.serviceConfigs = serviceConfigs }
                if let path = self.selectedPath, !list.contains(where: { $0.path == path }) { self.selectedPath = nil }
                self.errorMessage = nil
                self.hasLoaded = true
                self.isLoading = false
                onLoaded()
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

    @concurrent
    private static func fetch(client: GitClient, repository: URL) async throws -> (list: [GitWorktree], serviceConfigs: [String: [URL]]) {
        let list = try await client.worktrees(in: repository)
        let configs = list.map { ($0.path, $0.isBare || $0.isPrunable ? [] : findServiceConfigs(in: $0.url)) }
        return (list, Dictionary(configs.filter { !$0.1.isEmpty }, uniquingKeysWith: { first, _ in first }))
    }

    /// 目录里（不递归）的 uService 配置，按名字排。`.<名字>.uservice` 是 uService 的运行时目录，不算。
    nonisolated static func findServiceConfigs(in directory: URL) -> [URL] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        return names.filter { $0.hasSuffix(".uservice") && !$0.hasPrefix(".") }.sorted()
            .map { directory.appendingPathComponent($0, isDirectory: false) }
    }

    func reset() {
        task?.cancel()
        token += 1
        worktrees = []
        serviceConfigs = [:]
        hasLoaded = false
        isLoading = false
        errorMessage = nil
        selectedPath = nil
        graphTips = .empty
        summariesRequested = false
        baseOverride = nil
        changes.reset()
        history.reset()
        graph.reset()
        summaries.reset()
    }

    /// 列表里显示的工作树：主工作树总在最前；其余按 `order` 排，`onlyWithChanges` 时只留有未提交改动的
    /// （读不到改动的不算有）。纯函数，便于测试。
    static func visible(_ worktrees: [GitWorktree], order: WorktreeListOrder, onlyWithChanges: Bool,
                        lastCommit: (GitWorktree) -> Date?, hasChanges: (GitWorktree) -> Bool?) -> [GitWorktree] {
        let main = worktrees.filter(\.isMain)
        var rest = worktrees.filter { !$0.isMain }
        if onlyWithChanges { rest = rest.filter { hasChanges($0) == true } }
        switch order {
        case .git:
            break
        case .name:
            rest.sort { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
        case .recentCommit:
            // 读不到时间的排最后，彼此保持 git 的顺序。
            let indexed = rest.enumerated().map { ($0.offset, $0.element, lastCommit($0.element)) }
            rest = indexed.sorted { lhs, rhs in
                switch (lhs.2, rhs.2) {
                case let (l?, r?) where l != r: return l > r
                case (_?, nil): return true
                case (nil, _?): return false
                default: return lhs.0 < rhs.0
                }
            }.map(\.1)
        }
        let showMain = !onlyWithChanges || main.contains { hasChanges($0) == true }
        return (showMain ? main : []) + rest
    }

    /// 某个工作树是不是当前窗口打开的这一个。
    static func isSame(_ worktree: GitWorktree, as root: URL) -> Bool {
        canonicalPath(worktree.path) == canonicalPath(root.path)
    }

    /// 可比较的路径：git 给的是 realpath（`/private/var/…`），App 里存的是 `resolvingSymlinksInPath`
    /// 的结果（会去掉 `/private`）。目录可能已经删了（解析不了），所以解析父目录再接上最后一段。
    static func canonicalPath(_ path: String) -> String {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        return url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
    }
}

extension GitWorktree {
    /// 列表与提示里的名字：目录名。
    nonisolated var displayName: String { (path as NSString).lastPathComponent }

    /// 新目录的默认值：同一父目录下、原名加 `-moved`（移动弹窗预填）。
    var suggestedMovePath: String {
        let url = URL(fileURLWithPath: path)
        return url.deletingLastPathComponent().appendingPathComponent(url.lastPathComponent + "-moved").path
    }
}

/// 工作树列表的排序。
enum WorktreeListOrder: Hashable, CaseIterable {
    /// `git worktree list` 的顺序（新建的在后）。
    case git
    case name
    /// 最近一次提交的时间，新的在前。
    case recentCommit

    var title: String {
        switch self {
        case .git: String(localized: "创建顺序")
        case .name: String(localized: "名称")
        case .recentCommit: String(localized: "最近提交")
        }
    }
}

/// 工作树详情栏的标签。
enum WorktreeDetailTab: Hashable, CaseIterable {
    case overview, changes, commits, graph
}

/// 工作树详情「图谱」的范围。
enum WorktreeGraphScope: Hashable {
    /// 选中的工作树 HEAD + 基准分支。
    case selected
    /// 全部工作树的 HEAD + 基准分支。
    case all

    /// 交给 `GraphModel.setRevisions` 的修订：HEAD（sha）在前，基准在后，去重；一个也没有时为 `nil`（没得画）。
    static func revisions(heads: [String], base: String?) -> [String]? {
        var seen = Set<String>()
        let revisions = (heads + [base].compactMap { $0 }).filter { seen.insert($0).inserted }
        return revisions.isEmpty ? nil : revisions
    }
}

/// 新建工作树弹窗的输入。
struct WorktreeDraft: Equatable {
    enum Mode: Hashable {
        /// 基于某个起点新建分支（默认当前 HEAD）。
        case newBranch
        /// 检出已有的本地分支。
        case existingBranch
        /// 分离检出（不建分支）。
        case detached
    }

    var mode: Mode = .newBranch
    var branch = ""
    /// 新分支 / 分离检出的起点；空串为当前 HEAD。
    var startPoint = ""
    var path = ""
    /// 用户手动改过路径后，改分支名不再自动更新路径。
    var pathEdited = false
    /// 新建后在当前窗口打开它。
    var openAfterCreate = true
}
