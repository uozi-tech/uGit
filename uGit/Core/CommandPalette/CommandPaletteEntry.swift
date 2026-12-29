import Foundation

/// ⌘K 结果的分组。`rawValue` 只用于行身份，展示用 `title`。
nonisolated enum CommandPaletteGroup: String, Sendable, CaseIterable {
    case repositories, branches, commands, tags, pullRequests, issues, stashes, worktrees, files, commits

    var title: String {
        switch self {
        case .repositories: String(localized: "仓库")
        case .branches: String(localized: "分支")
        case .commands: String(localized: "命令")
        // 与分支页的分区标题一致（docs/copy-guidelines.md：分区标题例外用「标签」）。
        case .tags: String(localized: "标签")
        case .pullRequests: String(localized: "PR")
        case .issues: String(localized: "Issue")
        case .stashes: String(localized: "储藏")
        case .worktrees: String(localized: "工作树")
        case .files: String(localized: "文件")
        case .commits: String(localized: "提交")
        }
    }

    /// 有查询时每组最多列几项（按得分取前几名；没打开仓库时仓库不限）。
    var limit: Int {
        switch self {
        case .repositories: 6
        case .branches, .files, .commits: 8
        case .commands: 6
        case .tags, .pullRequests, .issues, .stashes, .worktrees: 5
        }
    }
}

/// 不在 `RepositoryModel` 里的全局 / 仓库级命令（页面跳转另走 `CommandPaletteAction.section`）。
nonisolated enum CommandPaletteCommand: String, Sendable, CaseIterable {
    case fetch, pull, push, newBranch, stashChanges, merge, rebase, refresh
    case revealRepository, openInEditor, openInTerminal, settings
    case addRepository, cloneRepository, newRepository, scanWorkspace
}

/// 选中一项后做什么（纯值；执行在 `WindowModel.performPaletteAction`）。
nonisolated enum CommandPaletteAction: Sendable, Equatable {
    case openRepository(path: String)
    case switchLocalBranch(name: String)
    case checkoutRemoteBranch(remote: String, branch: String)
    /// 当前分支：进分支页选中它（不切换）。
    case showCurrentBranch(refName: String)
    case showTag(name: String, sha: String)
    case showCommit(sha: String)
    case showFile(path: String)
    case showStash(sha: String)
    case showWorktree(path: String)
    case showPullRequest(number: Int)
    case showIssue(number: Int)
    /// `WorkspaceSection.rawValue`（那个枚举是主线程隔离的，这里只存原始值）。
    case section(String)
    case command(CommandPaletteCommand)
}

/// 一段可搜索的文字：预先转成小写 UTF-8 字节，每次按键只做字节比较（几万条也不用重新分配字符串）。
nonisolated struct CommandPaletteKey: Sendable {
    enum Mode: Sendable {
        case normal
        case prefixOnly
        /// 只认连续子串，不做子序列（长路径里几乎什么字母都能凑成子序列，如仓库路径）。
        case contiguous
    }

    let bytes: [UInt8]
    let weight: Int
    let mode: Mode

    init(_ text: String, weight: Int, mode: Mode = .normal) {
        self.bytes = Array(text.lowercased().utf8)
        self.weight = weight
        self.mode = mode
    }
}

/// ⌘K 的一项候选。
nonisolated struct CommandPaletteEntry: Sendable, Identifiable, Equatable {
    /// 行身份：分组 + 组内唯一键（同一仓库 / 分支只出现一次）。
    let id: String
    let group: CommandPaletteGroup
    let title: String
    let subtitle: String?
    let symbol: String
    /// 右侧的相对时间（提交、分支、仓库最近打开）。
    let date: Date?
    /// 右侧的快捷键提示（命令）。
    let shortcut: String?
    /// 当前仓库 / 当前分支：图标换成勾。
    let isCurrent: Bool
    let action: CommandPaletteAction
    let keys: [CommandPaletteKey]
    /// 同分时的次序（小的在前）：文件用路径长度（浅的在前）；其余为 0，保持候选原来的顺序（最近打开 / 最近提交）。
    let tieBreak: Int

    init(group: CommandPaletteGroup, key: String, title: String, subtitle: String? = nil, symbol: String,
         date: Date? = nil, shortcut: String? = nil, isCurrent: Bool = false,
         action: CommandPaletteAction, keys: [CommandPaletteKey], tieBreak: Int = 0) {
        self.id = "\(group.rawValue):\(key)"
        self.group = group
        self.title = title
        self.subtitle = subtitle
        self.symbol = symbol
        self.date = date
        self.shortcut = shortcut
        self.isCurrent = isCurrent
        self.action = action
        self.keys = keys
        self.tieBreak = tieBreak
    }

    /// 列表拿它判断行有没有变：只比显示的东西（做什么由 `id` 定，搜索键是从标题来的）。
    static func == (lhs: CommandPaletteEntry, rhs: CommandPaletteEntry) -> Bool {
        lhs.id == rhs.id && lhs.title == rhs.title && lhs.subtitle == rhs.subtitle && lhs.symbol == rhs.symbol
            && lhs.date == rhs.date && lhs.shortcut == rhs.shortcut && lhs.isCurrent == rhs.isCurrent
    }
}

/// 一组结果（分组标题 + 行）。
nonisolated struct CommandPaletteSection: Sendable, Identifiable {
    let group: CommandPaletteGroup
    let entries: [CommandPaletteEntry]
    var id: String { group.rawValue }
}

/// 一次搜索的结果：分组给界面画标题，`flat` 给键盘 ↑↓ 跨组移动。
nonisolated struct CommandPaletteResults: Sendable {
    let sections: [CommandPaletteSection]
    let flat: [CommandPaletteEntry]

    init(sections: [CommandPaletteSection]) {
        self.sections = sections.filter { !$0.entries.isEmpty }
        self.flat = self.sections.flatMap(\.entries)
    }

    static let empty = CommandPaletteResults(sections: [])
}
