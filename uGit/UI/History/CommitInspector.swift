import GitKit
import SwiftUI
import UDesignKit

/// 单个提交的详情（图谱页右栏、分支页点「最近提交」）：头部（标题、说明、署名，限高）在上；下面分两列——
/// 改动文件（可拖宽）| 选中文件的 diff。栏宽放不下两列（窗口窄、开着助手面板）时退回上下排。
/// 头部、文件列表、diff 与历史页是同一套组件。
struct CommitInspector: View {
    let repository: RepositoryModel
    let detail: CommitDetailModel
    let commit: GitCommit

    /// 两列的最小宽：文件列压到 `PaneWidth.compressedMinimum`，diff 至少 `minDiffWidth`。
    nonisolated static let minDiffWidth: CGFloat = 300
    nonisolated static var twoColumnMinWidth: CGFloat { PaneWidth.compressedMinimum + minDiffWidth }

    /// 这个宽度放不放得下两列（0 = 还没排版，按两列）。
    nonisolated static func fitsTwoColumns(_ width: CGFloat) -> Bool {
        width == 0 || width >= twoColumnMinWidth
    }

    /// 分到的宽度放得下两列（还没量到时按两列排）。只存这个判断、不存原始宽度：拖栏宽 / 缩放窗口时
    /// 每一像素都写一次 `@State` 会让整块（提交头、文件列表、diff）跟着重算。
    @State private var twoColumns = true

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CommitSummaryHeader(repository: repository, commit: commit, stats: detail.stats, expandedMaxHeight: 200)
            UDPaneDivider(.horizontal)
            if twoColumns {
                HStack(spacing: 0) {
                    fileList
                        .frame(maxHeight: .infinity, alignment: .top)
                        .resizablePane(.commitFiles)
                    diff
                        .frame(minWidth: Self.minDiffWidth, maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                fileList.frame(height: 150)
                UDPaneDivider(.horizontal)
                diff
            }
        }
        // 量的是分到的宽度：`minWidth: 0` 的外框不会被里面两列的最小宽（文件列 + diff ≈ 480）撑开。直接量内容的话，
        // 一开始按两列排、内容把自己撑到 480，量出来永远够宽，窄栏里也退不回上下排，溢出的部分盖到左边的栏上。
        .frame(minWidth: 0, maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onGeometryChange(for: Bool.self) { CommitInspector.fitsTwoColumns($0.size.width) } action: { twoColumns = $0 }
    }

    private var fileList: some View {
        CommitFileList(
            repository: repository,
            files: detail.files,
            isLoading: detail.isLoading,
            errorMessage: detail.errorMessage,
            selectedPath: detail.selectedFilePath
        ) { file in
            detail.selectFile(file, repository: repository.root, client: repository.client)
        }
    }

    private var diff: some View {
        DiffContentView(
            slot: detail.diff,
            onForceLoad: { detail.diff.forceLoad(client: repository.client) },
            emptyHint: String(localized: "选择一个文件查看改动"),
            submoduleActions: .repository(repository),
            header: .init(path: detail.selectedFilePath, placeholder: String(localized: "未选择文件"))
        )
        .padding(UD.Space.md)
    }
}
