import Foundation
import GitKit
import Observation

/// ⌘K 在当前仓库里搜的「大」数据：跟踪的文件（`git ls-files`）与当前分支最近的提交（轻量 `git log`）。
///
/// - 每个仓库一份（挂在 `RepositoryModel` 上），⌘K 打开时按需读：只有它依赖的东西变了（`Stamp`：HEAD、暂存区的
///   路径集合）才重读，否则直接用缓存；FSEvents 触发的普通刷新（改了文件内容）不重读。HEAD 没变时只重读文件、
///   沿用提交；读取期间沿用上一份，不闪空；
/// - 两条命令和候选的构造（几万条的小写字节键）都在后台线程做，主线程只接一个不可变的快照；
/// - 提交最多读 `commitLimit` 条：39k 提交的仓库也只是一次 `git log`（无正文、无装饰），之后每次按键在后台过滤。
@Observable
final class CommandPaletteIndex {
    nonisolated static let commitLimit = 20_000
    nonisolated static let fileLimit = 100_000

    /// 读到的候选（不可变，跨线程共享）。
    nonisolated final class Snapshot: Sendable {
        let files: [CommandPaletteEntry]
        let commits: [CommandPaletteEntry]
        /// sha → 在历史页顺序里的位置（定位提交时一次读到那么多条）。
        let commitPositions: [String: Int]

        init(files: [CommandPaletteEntry], commits: [CommandPaletteEntry], commitPositions: [String: Int]) {
            self.files = files
            self.commits = commits
            self.commitPositions = commitPositions
        }
    }

    /// 索引依赖的仓库状态，从 status 取（不另跑命令）：相同就不重读。
    nonisolated struct Stamp: Equatable, Sendable {
        /// HEAD 指向的提交：提交列表（`git log HEAD`）只随它变。
        var head: String?
        /// 暂存区里新增、删除、改名、冲突的路径：`ls-files` 列的是暂存区，HEAD 不变时只有这些会改变它
        /// （只改了内容的文件不影响路径集合）。
        var indexPaths: [String]

        init(status: GitStatus?) {
            head = status?.branch.oid
            indexPaths = (status?.entries ?? []).flatMap { entry -> [String] in
                switch entry.kind {
                case .unmerged: return [entry.path]
                case .untracked, .ignored: return []
                case .ordinary, .renamed, .copied:
                    // 工作区一侧的 A 是 `git add -N`（intent-to-add）：也进了暂存区。
                    guard [GitStatusCode.added, .deleted, .renamed, .copied].contains(entry.index)
                            || entry.worktree == .added else { return [] }
                    return [entry.path] + (entry.originalPath.map { [$0] } ?? [])
                }
            }
        }
    }

    private(set) var snapshot: Snapshot?
    private(set) var isLoading = false

    @ObservationIgnored private var loadedStamp: Stamp?
    @ObservationIgnored private var requestedStamp: Stamp?
    @ObservationIgnored private var task: Task<Void, Never>?

    /// 需要时在后台重读（`stamp` 和上次读取时相同就不重读；HEAD 没变时沿用读过的提交）。
    func refresh(repository root: URL, client: GitClient, stamp: Stamp) {
        if snapshot != nil, stamp == loadedStamp { return }
        if task != nil, stamp == requestedStamp { return }
        task?.cancel()
        requestedStamp = stamp
        isLoading = true
        let reusable = loadedStamp?.head == stamp.head ? snapshot : nil
        task = Task { [weak self] in
            let built = await Self.build(root: root, client: client, reusingCommitsOf: reusable)
            guard let self, !Task.isCancelled, self.requestedStamp == stamp else { return }
            self.snapshot = built
            self.loadedStamp = stamp
            self.isLoading = false
            self.task = nil
        }
    }

    /// 等这一轮读取结束（测试、以及 ↩ 时索引还在读）。
    func waitUntilLoaded() async {
        await task?.value
    }

    func cancel() {
        task?.cancel()
        task = nil
        isLoading = false
    }

    /// `previous` 不为 nil 时提交沿用它的（HEAD 没变），只读文件。
    @concurrent
    private static func build(root: URL, client: GitClient, reusingCommitsOf previous: Snapshot?) async -> Snapshot {
        async let filesResult = try? client.trackedFiles(in: root)
        async let summariesResult = readCommits(root: root, client: client, needed: previous == nil)
        let files = (await filesResult ?? []).prefix(fileLimit).map(fileEntry)
        guard let summaries = await summariesResult else {
            return Snapshot(files: files, commits: previous?.commits ?? [], commitPositions: previous?.commitPositions ?? [:])
        }
        var positions: [String: Int] = [:]
        positions.reserveCapacity(summaries.count)
        for (index, summary) in summaries.enumerated() { positions[summary.sha] = index }
        return Snapshot(files: files, commits: summaries.map(commitEntry), commitPositions: positions)
    }

    /// 不需要时为 nil（沿用上一份）；读失败当成没有提交。
    @concurrent
    private static func readCommits(root: URL, client: GitClient, needed: Bool) async -> [GitCommitSummary]? {
        guard needed else { return nil }
        return (try? await client.commitSummaries(in: root, limit: commitLimit)) ?? []
    }

    nonisolated static func fileEntry(_ path: String) -> CommandPaletteEntry {
        let name = (path as NSString).lastPathComponent
        let directory = (path as NSString).deletingLastPathComponent
        return CommandPaletteEntry(
            group: .files, key: path, title: name, subtitle: directory.isEmpty ? nil : directory,
            symbol: "doc", action: .showFile(path: path),
            keys: [CommandPaletteKey(name, weight: 3), CommandPaletteKey(path, weight: 2)],
            tieBreak: path.utf8.count
        )
    }

    nonisolated static func commitEntry(_ commit: GitCommitSummary) -> CommandPaletteEntry {
        CommandPaletteEntry(
            group: .commits, key: commit.sha, title: commit.subject.isEmpty ? commit.shortSHA : commit.subject,
            subtitle: "\(commit.shortSHA) · \(commit.authorName)", symbol: "smallcircle.circle", date: commit.date,
            action: .showCommit(sha: commit.sha),
            keys: [
                CommandPaletteKey(commit.subject, weight: 3),
                CommandPaletteKey(commit.sha, weight: 3, mode: .prefixOnly),
                CommandPaletteKey(commit.authorName, weight: 1),
            ]
        )
    }
}
