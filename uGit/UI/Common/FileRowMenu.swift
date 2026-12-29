import Foundation

/// 文件行右键菜单的公共部分（更改页、历史 / 储藏 / 图谱的文件列表共用）：
/// 在 Finder 中显示 / 用默认应用打开 / 在编辑器中打开 / 复制路径 / 复制相对路径。
///
/// 前三项作用于工作区里的同名文件；提交里的文件可能已经删了，点下去时再检查，不在就提示（不在每次渲染时查磁盘）。
enum FileRowMenu {
    /// - Parameter inWorkingTree: 明确知道工作区里没有这个文件（更改页的「已删除」）时传 false，只留复制项。
    static func actions(repository: RepositoryModel, path: String, inWorkingTree: Bool = true) -> [ChangeRowActions.Action] {
        typealias Action = ChangeRowActions.Action
        var actions: [Action] = []
        if inWorkingTree {
            actions.append(Action(title: String(localized: "在 Finder 中显示"), systemImage: "folder") { repository.revealWorkingTreeFile(path) })
            actions.append(Action(title: String(localized: "用默认应用打开"), systemImage: "arrow.up.forward.app") { repository.openWorkingTreeFile(path) })
            actions.append(Action(title: String(localized: "在编辑器中打开"), systemImage: "chevron.left.forwardslash.chevron.right") {
                repository.openInExternalEditor(path: path)
            })
            actions.append(.divider)
        }
        actions.append(Action(title: String(localized: "复制路径"), systemImage: "doc.on.doc") { repository.copyPath(path, relative: false) })
        actions.append(Action(title: String(localized: "复制相对路径"), systemImage: "doc.on.doc") { repository.copyPath(path, relative: true) })
        return actions
    }
}
