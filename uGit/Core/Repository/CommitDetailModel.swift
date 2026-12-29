import Foundation
import Observation
import GitKit

/// 选中一个提交后的详情：改动文件列表、增删行数 + 选中文件的 diff。Git Graph 页与分支页「最近提交」用（History 页的同类逻辑在
/// `HistoryModel` 里，那边还管着分页和多选比较；两边读改动用同一个 `CommitChanges.load`）。
///
/// 后来者优先：连续切换提交时只有最后一次的结果会落地。
@Observable
final class CommitDetailModel {
    private(set) var commit: GitCommit?
    private(set) var files: [GitChangedFile] = []
    /// 增删行数合计（读不到时为 nil，不影响文件列表）。
    private(set) var stats: GitDiffStat?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    private(set) var selectedFilePath: String?
    let diff = DiffSlot()

    @ObservationIgnored private var task: Task<Void, Never>?

    var selectedSHA: String? { commit?.sha }

    func show(_ commit: GitCommit, repository: URL, client: GitClient) {
        guard self.commit?.sha != commit.sha else {
            self.commit = commit
            return
        }
        task?.cancel()
        self.commit = commit
        files = []
        stats = nil
        selectedFilePath = nil
        errorMessage = nil
        diff.clear()
        isLoading = true
        let sha = commit.sha
        task = Task { [weak self] in
            do {
                try await CommitChanges.load(sha, repository: repository, client: client) { files in
                    guard let self, self.commit?.sha == sha else { return }
                    self.files = files
                    self.isLoading = false
                    if let first = files.first {
                        self.selectFile(first, repository: repository, client: client)
                    }
                } onStats: { stats in
                    guard let self, self.commit?.sha == sha else { return }
                    self.stats = stats
                }
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.commit?.sha == sha else { return }
                self.errorMessage = GitErrorPresentation.message(for: error)
                self.isLoading = false
            }
        }
    }

    func selectFile(_ file: GitChangedFile, repository: URL, client: GitClient) {
        guard let sha = commit?.sha else { return }
        selectedFilePath = file.path
        let paths = [file.oldPath, file.path].compactMap { $0 }
        diff.load(DiffLoader.Request(repository: repository, target: .commit(sha), paths: paths), client: client)
    }

    func clear() {
        task?.cancel()
        commit = nil
        files = []
        stats = nil
        selectedFilePath = nil
        errorMessage = nil
        isLoading = false
        diff.clear()
    }
}

/// 读一个提交的改动（历史页、图谱页共用）：文件列表一到就交出去（`onFiles`）；增删行数并行另跑一条
/// `diff-tree --numstat`（要逐文件比内容，大提交明显慢于 name-status），到了再 `onStats`，读失败给 nil、不影响文件列表。
enum CommitChanges {
    static func load(_ sha: String, repository: URL, client: GitClient,
                     onFiles: ([GitChangedFile]) -> Void, onStats: (GitDiffStat?) -> Void) async throws {
        async let stats = try? client.diffStat(in: repository, commit: sha)
        let files = try await client.changedFiles(in: repository, commit: sha)
        onFiles(files)
        let result = await stats
        if !Task.isCancelled { onStats(result) }
    }
}
