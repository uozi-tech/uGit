import Foundation
import GitKit

/// 子模块与 LFS（M6）：识别、更新 / 初始化（带进度与 askpass）、打开子模块为仓库、LFS 没装时的提示。
extension RepositoryModel {
    /// 需要用户处理的子模块（未初始化 / 与父仓库记录的提交不一致 / 冲突）。
    var submodulesNeedingUpdate: [GitSubmodule] {
        submodules.filter { $0.state != .current }
    }

    /// 仓库用了 LFS（根 `.gitattributes` 有 `filter=lfs`）但本机没装 git-lfs：大文件在工作区里只是指针。
    var lfsMissing: Bool { usesLFS && lfsInstalled == false }

    /// 读子模块与 LFS 状态（refs 刷新时顺带；没有 `.gitmodules` / `.gitattributes` 时不跑 git）。
    @concurrent
    static func readSubmoduleState(client: GitClient, root: URL) async -> (submodules: [GitSubmodule], usesLFS: Bool) {
        let submodules = (try? await client.submodules(in: root)) ?? []
        let usesLFS = !client.lfsTrackedPatterns(in: root).isEmpty
        return (submodules, usesLFS)
    }

    func applySubmoduleState(_ state: (submodules: [GitSubmodule], usesLFS: Bool)) {
        if state.submodules != submodules { submodules = state.submodules }
        if state.usesLFS != usesLFS { usesLFS = state.usesLFS }
        if usesLFS, lfsInstalled == nil {
            Task { [weak self, client] in
                let installed = await client.isLFSInstalled()
                self?.lfsInstalled = installed
            }
        }
    }

    /// `git submodule update --init --recursive`：初始化并检出父仓库记录的提交（会联网，带进度，凭据走 askpass）。
    func updateSubmodules(paths: [String] = []) {
        let label = paths.count == 1 ? paths[0] : String(localized: "子模块")
        perform(String(localized: "正在更新\(label)…"), kind: .fetch, cancellable: true,
                failureTitle: String(localized: "更新子模块失败")) { [weak self, client, root] in
            guard let self else { return }
            let urls = self.submodules.compactMap(\.url).filter { $0.contains("://") || $0.contains("@") }
            try await self.withCredentials(remoteURLs: urls.isEmpty ? nil : urls) { options in
                try await client.updateSubmodules(paths: paths, options: options, in: root)
            }
            self.onNotice?(paths.isEmpty ? String(localized: "子模块已更新到记录的提交") : String(localized: "\(label) 已更新到记录的提交"), .success)
        }
    }

    /// 把子模块当成一个仓库打开（加进仓库列表、在当前窗口打开）。还没初始化时提示先更新。
    func openSubmodule(path: String) {
        let url = root.appendingPathComponent(path, isDirectory: true)
        if let submodule = submodules.first(where: { $0.path == path }), submodule.state == .uninitialized {
            onNotice?(String(localized: "\(path) 尚未初始化，请先「更新子模块」"), .warning)
            return
        }
        guard FileManager.default.fileExists(atPath: url.appendingPathComponent(".git").path) else {
            onNotice?(String(localized: "\(path) 尚未初始化，请先「更新子模块」"), .warning)
            return
        }
        onOpenRepository?(url)
    }

    /// 切本地分支时用的检出：仓库用了 LFS（且装了 git-lfs）就走网络入口，LFS 下载进度并进状态栏，凭据走 askpass。
    func switchLocalBranch(_ name: String) async throws {
        if usesLFS, lfsInstalled == true {
            try await withCredentials { [client, root] options in
                try await client.switchBranch(name, network: options, in: root)
            }
        } else {
            try await client.switchBranch(name, in: root)
        }
    }
}
