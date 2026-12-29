import Foundation
import Observation
import GitKit

/// 储藏页：选中的 stash、它改动的文件、选中文件的 diff。
@Observable
final class StashModel {
    private(set) var selectedSHA: String?
    private(set) var files: [GitFileDiff] = []
    private(set) var selectedPath: String?
    private(set) var isLoading = false
    private(set) var errorMessage: String?
    let diff = DiffSlot()

    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// 选中 stash 时的仓库与客户端（逐文件跑 classifier 时读文件用）。
    @ObservationIgnored private var source: (repository: URL, client: GitClient)?

    var selectedFile: GitFileDiff? {
        files.first { $0.path == selectedPath }
    }

    func select(_ entry: GitStashEntry, repository: URL, client: GitClient) {
        guard selectedSHA != entry.sha else { return }
        selectedSHA = entry.sha
        source = (repository, client)
        load(sha: entry.sha, repository: repository, client: client)
    }

    func selectFile(_ path: String) {
        selectedPath = path
        showSelectedFile()
    }

    /// stash 列表刷新后：选中的那个不在了就清掉。
    func update(stashes: [GitStashEntry], repository: URL, client: GitClient) {
        guard let selectedSHA else { return }
        if !stashes.contains(where: { $0.sha == selectedSHA }) {
            reset()
        }
    }

    func reset() {
        loadTask?.cancel()
        selectedSHA = nil
        source = nil
        files = []
        selectedPath = nil
        isLoading = false
        errorMessage = nil
        diff.clear()
    }

    private func load(sha: String, repository: URL, client: GitClient) {
        loadTask?.cancel()
        isLoading = true
        errorMessage = nil
        files = []
        selectedPath = nil
        diff.clear()
        loadTask = Task { [weak self] in
            do {
                let files = try await client.stashDiff(sha: sha, in: repository)
                guard !Task.isCancelled, let self, self.selectedSHA == sha else { return }
                self.files = files
                self.isLoading = false
                self.selectedPath = files.first?.path
                self.showSelectedFile()
            } catch is CancellationError {
                return
            } catch {
                guard let self, self.selectedSHA == sha else { return }
                self.isLoading = false
                self.errorMessage = GitErrorPresentation.message(for: error)
            }
        }
    }

    /// 显示选中文件：和别的页一样先认子模块 / LFS 指针 / 图片（`DiffLoader.classifiers`）。
    /// 两侧按 `stash^1`（储藏时的 HEAD）→ stash 提交读；`-u` 存进第三个父提交的未跟踪文件在 stash 提交里读不到，
    /// 图片照旧显示为二进制占位。
    private func showSelectedFile() {
        guard let file = selectedFile, let sha = selectedSHA, let source else {
            diff.clear()
            return
        }
        let request = DiffLoader.Request(
            repository: source.repository,
            target: .compare(base: "\(sha)^1", head: sha, threeDot: false),
            paths: [file.oldPath, file.newPath].compactMap { $0 }
        )
        diff.show(file, classifyingWith: DiffClassifierContext(request: request, client: source.client))
    }
}
