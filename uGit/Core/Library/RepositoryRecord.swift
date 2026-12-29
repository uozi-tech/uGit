import Foundation
import GitKit
import SwiftData

/// 仓库列表里的一项（SwiftData，只存本地：路径和机器绑定，不走 CloudKit，见计划 D7）。
///
/// `remoteURL` / `gitDirectory` / `commonDirectory` 是缓存的元数据，只用于分组与隐藏
/// linked worktree；添加时和每次打开时刷新，读不到也不影响打开。
@Model
final class RepositoryRecord {
    /// 工作区根目录的绝对路径（已解析符号链接）。去重键。
    @Attribute(.unique) var path: String
    /// 用户起的别名；nil 时显示目录名。
    var alias: String?
    var addedAt: Date
    var lastOpenedAt: Date?
    /// 手动排序位（目前按添加顺序递增，列表展示另按名字排序）。
    var sortOrder: Int
    /// 用于分组的 remote URL（优先 origin）。
    var remoteURL: String?
    var gitDirectory: String?
    var commonDirectory: String?

    init(path: String, alias: String? = nil, addedAt: Date = Date(), sortOrder: Int) {
        self.path = path
        self.alias = alias
        self.addedAt = addedAt
        self.sortOrder = sortOrder
    }
}

/// 仓库列表项的值快照：分组、过滤、界面都只读它，不直接碰 SwiftData 对象。
nonisolated struct RepositoryListItem: Identifiable, Hashable, Sendable {
    var path: String
    var alias: String?
    var lastOpenedAt: Date?
    var sortOrder: Int
    var remoteURL: String?
    var gitDirectory: String?
    var commonDirectory: String?

    var id: String { path }

    /// 目录名。
    var name: String { (path as NSString).lastPathComponent }

    /// 显示名：别名优先。
    var title: String {
        if let alias, !alias.trimmingCharacters(in: .whitespaces).isEmpty { return alias }
        return name
    }

    /// 父目录（`~` 缩写）。
    var parentDisplayPath: String {
        Self.abbreviatingHome((path as NSString).deletingLastPathComponent)
    }

    var displayPath: String { Self.abbreviatingHome(path) }

    var parsedRemote: GitRemoteURL? {
        remoteURL.flatMap(GitRemoteURL.init(parsing:))
    }

    static func abbreviatingHome(_ path: String) -> String {
        let home = NSHomeDirectory()
        if path == home { return "~" }
        if path.hasPrefix(home + "/") { return "~" + path.dropFirst(home.count) }
        return path
    }
}

extension RepositoryListItem {
    init(_ record: RepositoryRecord) {
        self.init(
            path: record.path,
            alias: record.alias,
            lastOpenedAt: record.lastOpenedAt,
            sortOrder: record.sortOrder,
            remoteURL: record.remoteURL,
            gitDirectory: record.gitDirectory,
            commonDirectory: record.commonDirectory
        )
    }
}
