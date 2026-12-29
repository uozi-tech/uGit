import Foundation

/// 仓库里正在进行（因冲突或 `edit` 停下）的多步操作。
public enum GitOperationState: Sendable, Equatable {
    case merge(GitMergeInfo)
    case rebase(GitRebaseInfo)
    case cherryPick(head: String?)
    case revert(head: String?)

    public enum Kind: Sendable, Equatable {
        case merge, rebase, cherryPick, revert
    }

    public var kind: Kind {
        switch self {
        case .merge: .merge
        case .rebase: .rebase
        case .cherryPick: .cherryPick
        case .revert: .revert
        }
    }

    /// 读 git 目录里的状态文件判断（纯文件系统读，不跑 git，不会抢锁）。
    ///
    /// - `rebase-merge/`（交互式与默认的 merge 后端）、`rebase-apply/`（am 后端；`applying` 文件
    ///   存在时是 `git am` 而非 rebase，不算）；
    /// - `MERGE_HEAD`；`CHERRY_PICK_HEAD`；`REVERT_HEAD`。
    ///
    /// rebase 优先：rebase 中途 pick 冲突时也会写 `CHERRY_PICK_HEAD`。
    /// - Parameter gitDirectory: 本工作区的 git 目录（linked worktree 是 `.git/worktrees/<名字>`）。
    public static func detect(gitDirectory: URL) -> GitOperationState? {
        let fm = FileManager.default
        func path(_ name: String) -> String { gitDirectory.appendingPathComponent(name).path }
        func read(_ name: String) -> String? {
            guard let data = fm.contents(atPath: path(name)) else { return nil }
            let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }

        for directory in ["rebase-merge", "rebase-apply"] {
            var isDirectory: ObjCBool = false
            guard fm.fileExists(atPath: path(directory), isDirectory: &isDirectory), isDirectory.boolValue else { continue }
            if directory == "rebase-apply", fm.fileExists(atPath: path("rebase-apply/applying")) { continue }
            let step = read("\(directory)/msgnum").flatMap(Int.init) ?? read("\(directory)/next").flatMap(Int.init)
            let total = read("\(directory)/end").flatMap(Int.init) ?? read("\(directory)/last").flatMap(Int.init)
            let headName = read("\(directory)/head-name").map(Self.shortRef)
            let onto = read("\(directory)/onto")
            return .rebase(GitRebaseInfo(branch: headName, onto: onto, step: step, total: total))
        }
        if let mergeHead = read("MERGE_HEAD") {
            let message = read("MERGE_MSG")
            return .merge(GitMergeInfo(head: mergeHead.split(whereSeparator: \.isNewline).first.map(String.init) ?? mergeHead,
                                       message: message))
        }
        if fm.fileExists(atPath: path("CHERRY_PICK_HEAD")) {
            return .cherryPick(head: read("CHERRY_PICK_HEAD"))
        }
        if fm.fileExists(atPath: path("REVERT_HEAD")) {
            return .revert(head: read("REVERT_HEAD"))
        }
        return nil
    }

    static func shortRef(_ ref: String) -> String {
        ref.hasPrefix("refs/heads/") ? String(ref.dropFirst("refs/heads/".count)) : ref
    }
}

public struct GitMergeInfo: Sendable, Equatable {
    /// 被合并进来的提交（`MERGE_HEAD` 第一行）。
    public var head: String
    /// `MERGE_MSG`（git 准备好的合并说明，可能含 `#` 注释行）。
    public var message: String?

    public init(head: String, message: String?) {
        self.head = head
        self.message = message
    }

    /// `MERGE_MSG` 第一行里的来源，如 `Merge branch 'feature' into main` → `feature`。
    public var sourceDescription: String? {
        guard let first = message?.split(whereSeparator: \.isNewline).first else { return nil }
        let line = String(first)
        guard let open = line.firstIndex(of: "'"),
              let close = line[line.index(after: open)...].firstIndex(of: "'") else { return nil }
        return String(line[line.index(after: open)..<close])
    }
}

public struct GitRebaseInfo: Sendable, Equatable {
    /// 正在变基的分支（分离头指针时为 `detached HEAD` 或空）。
    public var branch: String?
    public var onto: String?
    public var step: Int?
    public var total: Int?

    public init(branch: String?, onto: String?, step: Int?, total: Int?) {
        self.branch = branch
        self.onto = onto
        self.step = step
        self.total = total
    }
}

/// `.gitignore` 规则（纯函数）。
public enum GitIgnoreRule {
    /// 忽略单个文件：从仓库根锚定（前导 `/`），转义通配符与行首的 `#` / `!`。
    public static func pattern(forPath path: String) -> String {
        var escaped = ""
        for character in path {
            if "*?[]\\".contains(character) { escaped.append("\\") }
            escaped.append(character)
        }
        if escaped.hasSuffix(" ") {
            // 行尾空格会被忽略，转义最后一个。
            escaped.removeLast()
            escaped += "\\ "
        }
        return "/" + escaped
    }

    /// 忽略某个扩展名：`*.log`。没有扩展名返回 `nil`。
    public static func pattern(forExtensionOf path: String) -> String? {
        let name = (path as NSString).lastPathComponent
        let ext = (name as NSString).pathExtension
        guard !ext.isEmpty, name != "." + ext else { return nil }
        return "*." + ext
    }

    /// 路径的各级上层文件夹，从仓库根往下：`a/b/c.txt` → `["a/", "a/b/"]`。带尾斜杠的目录项（`a/b/`，未跟踪的
    /// 嵌套仓库或空目录）不含它自己。配 `pattern(forPath:)` 得到 `/a/b/`：从根锚定、只匹配目录（照 Desktop
    /// 「Ignore Folder」子菜单）。
    public static func folders(containing path: String) -> [String] {
        var components = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard !components.isEmpty else { return [] }
        components.removeLast()
        var folders: [String] = []
        var prefix = ""
        for component in components {
            prefix += component + "/"
            folders.append(prefix)
        }
        return folders
    }

    /// 几条路径共同的上层文件夹（各自 `folders(containing:)` 的最长公共前缀），从仓库根往下；没有共同文件夹是空数组。
    public static func commonFolders(of paths: [String]) -> [String] {
        guard var common = paths.first.map(folders(containing:)) else { return [] }
        for path in paths.dropFirst() {
            common = zip(common, folders(containing: path)).prefix { $0 == $1 }.map(\.0)
            if common.isEmpty { break }
        }
        return common
    }

    /// 把规则追加到已有 `.gitignore` 内容末尾（缺尾换行时先补换行）；已存在完全相同的行则不重复添加。
    public static func appending(_ pattern: String, to contents: String) -> String {
        let lines = contents.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        if lines.contains(pattern) { return contents }
        var result = contents
        if !result.isEmpty, !result.hasSuffix("\n") { result += "\n" }
        return result + pattern + "\n"
    }
}
