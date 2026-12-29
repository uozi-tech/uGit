import Foundation
import GitKit
import UDesignKit

/// 子模块与 LFS 指针的 classifier（M6）：git 给这两种改动的都是几行普通文本（`Subproject commit <sha>` /
/// `oid sha256:…`），不认出来就会当文本 diff 显示。在 `DiffLoader.classifiers` 里排在图片前面——LFS 管着的
/// 图片在仓库里只是指针文本，交给图片 classifier 会读到指针、解不出图。
///
/// - 子模块要「打开子模块 / 更新到记录的提交」两个按钮，所以有自己的 `DiffContent.submodule`；
/// - LFS 只要一段说明，返回通用的 `.placeholder`。
nonisolated struct DiffSubmoduleClassifier: DiffContentClassifier {
    func content(for file: GitFileDiff, context: DiffClassifierContext) async throws -> DiffContent? {
        Self.content(for: file)
    }

    /// 同步版（不需要读文件）：储藏页等已拿到解析结果的地方也用它。
    static func content(for file: GitFileDiff) -> DiffContent? {
        GitSubmoduleChange.parse(file).map { .submodule($0) }
    }
}

nonisolated struct DiffLFSClassifier: DiffContentClassifier {
    func content(for file: GitFileDiff, context: DiffClassifierContext) async throws -> DiffContent? {
        Self.content(for: file)
    }

    static func content(for file: GitFileDiff) -> DiffContent? {
        guard let pointers = GitLFSPointer.change(in: file) else { return nil }
        return .placeholder(placeholder(path: file.path, old: pointers.old, new: pointers.new))
    }

    static func placeholder(path: String, old: GitLFSPointer?, new: GitLFSPointer?) -> DiffPlaceholder {
        var lines: [String] = []
        if let old { lines.append(line(String(localized: "旧"), old)) }
        if let new { lines.append(line(String(localized: "新"), new)) }
        return DiffPlaceholder(
            systemImage: "externaldrive.badge.icloud",
            title: String(localized: "Git LFS 对象"),
            detail: String(localized: "\(path) 的内容存储在 LFS 服务器上，仓库中只有指向它的指针。"),
            monospacedLines: lines
        )
    }

    private static func line(_ label: String, _ pointer: GitLFSPointer) -> String {
        "\(label)  \(pointer.oid.prefix(16))…  \(UFormat.bytes(pointer.size))"
    }
}
