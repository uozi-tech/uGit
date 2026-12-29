import Foundation
import GitKit

/// 「储藏改动」弹窗里能勾选的一个文件。按路径去重：同一个文件既有已暂存又有未暂存的改动时只占一行
/// （`git stash push -- <路径>` 本来就把两部分一起收走）。
struct StashCandidate: Identifiable, Equatable {
    var path: String
    /// 暂存区里记的重命名原路径：储藏时要一起带上，git 才会把两边一起收走。
    var originalPath: String?
    /// 列表里显示的状态字母（取这个文件在更改页里最靠前的那个分区的）。
    var code: Character
    var isUntracked: Bool
    /// 有已暂存的改动（「保留已暂存的改动」只在有这种文件时才有意义）。
    var isStaged: Bool

    var id: String { path }
}

/// 一次储藏交给 git 的参数（纯值）。
struct StashRequest: Equatable {
    var message: String?
    /// 只储藏这些路径；空 = 全部改动（不带 pathspec）。
    var paths: [String]
    var includeUntracked: Bool
    /// `--keep-index`。只在储藏全部改动时为 true（带路径时 git 这个组合不可靠，见 `GitClient.stashPush`）。
    var keepIndex: Bool
    /// 弹窗里勾选了几个文件（提示文案用）。
    var fileCount: Int

    var isEverything: Bool { paths.isEmpty }
}

/// 「储藏改动」弹窗的草稿：说明、勾选了哪些文件、两个选项。纯值，可单测。
///
/// 文件列表是打开弹窗那一刻的快照（冲突文件不在里面：有未合并的路径时 git 根本不让储藏）。
/// 全部勾选时不带路径交给 git（储藏那一刻的全部改动），否则只储藏勾选的路径。
struct StashDraft: Identifiable, Equatable {
    let id: UUID
    var message = ""
    /// 候选文件：已暂存 → 未暂存 → 未跟踪，分区内按更改页的顺序。
    private(set) var files: [StashCandidate]
    /// 勾选的路径（可能含当前因「不含未跟踪」而看不见的，重新打开选项后恢复勾选）。
    private(set) var checked: Set<String>
    /// 未跟踪的文件也能储藏（`--include-untracked`）；关掉后它们不在列表里。
    var includeUntracked = true
    /// 储藏后已暂存的改动留在暂存区和工作区（`--keep-index`）。
    var keepIndex = false

    /// - Parameter preselected: 从更改页的选中 / 某一行进来时只勾这些；`nil` = 全部勾选。
    init(sections: [ChangesModel.Section], preselected: [ChangeItem]? = nil, id: UUID = UUID()) {
        self.id = id
        files = Self.candidates(in: sections)
        if let preselected {
            let wanted = Set(preselected.filter { $0.section != .conflicted }.map(\.path))
            checked = Set(files.map(\.path)).intersection(wanted)
        } else {
            checked = Set(files.map(\.path))
        }
    }

    /// 更改页的分区 → 候选文件（跳过冲突分区，同一路径只留一行）。
    static func candidates(in sections: [ChangesModel.Section]) -> [StashCandidate] {
        var result: [StashCandidate] = []
        var indexByPath: [String: Int] = [:]
        for section in sections where section.kind != .conflicted {
            for item in section.items {
                if let index = indexByPath[item.path] {
                    result[index].isStaged = result[index].isStaged || section.kind == .staged
                    if result[index].originalPath == nil { result[index].originalPath = item.entry.originalPath }
                } else {
                    indexByPath[item.path] = result.count
                    result.append(StashCandidate(path: item.path, originalPath: item.entry.originalPath, code: item.code,
                                                 isUntracked: section.kind == .untracked, isStaged: section.kind == .staged))
                }
            }
        }
        return result
    }

    // MARK: - 列表

    /// 列表里显示的文件（关掉「包含未跟踪的文件」时不含未跟踪的）。
    var visibleFiles: [StashCandidate] {
        includeUntracked ? files : files.filter { !$0.isUntracked }
    }

    var selectedFiles: [StashCandidate] {
        visibleFiles.filter { checked.contains($0.path) }
    }

    var untrackedCount: Int { files.filter(\.isUntracked).count }

    func isChecked(_ path: String) -> Bool { checked.contains(path) }

    /// 看得见的文件全都勾上了：按「储藏全部改动」处理（不带路径）。
    var selectsEverything: Bool {
        let visible = visibleFiles
        return !visible.isEmpty && visible.allSatisfy { checked.contains($0.path) }
    }

    enum Coverage { case none, some, all }

    /// 表头勾选框的三态。
    var coverage: Coverage {
        if selectsEverything { return .all }
        return selectedFiles.isEmpty ? .none : .some
    }

    mutating func toggle(_ path: String) {
        if checked.contains(path) {
            checked.remove(path)
        } else {
            checked.insert(path)
        }
    }

    /// 表头勾选框：已全选 → 全部取消；否则全选看得见的。
    mutating func toggleAll() {
        let visible = visibleFiles.map(\.path)
        if selectsEverything {
            checked.subtract(visible)
        } else {
            checked.formUnion(visible)
        }
    }

    // MARK: - 选项与请求

    /// 「保留已暂存的改动」可用：储藏全部改动、且确实有已暂存的改动。
    var canKeepIndex: Bool {
        selectsEverything && files.contains(where: \.isStaged)
    }

    /// 按当前勾选拼出的请求；一个文件都没勾时为 nil。
    var request: StashRequest? {
        let selected = selectedFiles
        guard !selected.isEmpty else { return nil }
        let text = message.trimmingCharacters(in: .whitespacesAndNewlines)
        let message = text.isEmpty ? nil : text
        if selectsEverything {
            return StashRequest(message: message, paths: [], includeUntracked: includeUntracked,
                                keepIndex: keepIndex && canKeepIndex, fileCount: selected.count)
        }
        var seen = Set<String>()
        let paths = selected.flatMap { [$0.originalPath, $0.path].compactMap { $0 } }.filter { seen.insert($0).inserted }
        return StashRequest(message: message, paths: paths, includeUntracked: selected.contains(where: \.isUntracked),
                            keepIndex: false, fileCount: selected.count)
    }
}
