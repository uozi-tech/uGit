import Foundation

/// 一个子模块（`.gitmodules` + `git submodule status`）。
public struct GitSubmodule: Sendable, Equatable, Identifiable {
    public enum State: Sendable, Equatable {
        /// 已初始化，检出的提交就是父仓库记录的那个。
        case current
        /// 还没初始化 / 没克隆（`-`）。
        case uninitialized
        /// 检出的提交和父仓库记录的不一致（`+`），通常是子模块里切了提交或父仓库更新了指针。
        case outOfSync
        /// 合并冲突（`U`）。
        case conflicted
    }

    /// `.gitmodules` 里的名字（`submodule.<name>.path`）。
    public var name: String
    /// 相对父仓库根目录的路径。
    public var path: String
    public var url: String?
    /// `submodule status` 给出的提交（未初始化时是父仓库记录的提交）。
    public var sha: String?
    public var state: State
    /// `git describe` 的结果（`(v1.2.0)`），没有时为 `nil`。
    public var describe: String?

    public init(name: String, path: String, url: String?, sha: String?, state: State, describe: String? = nil) {
        self.name = name
        self.path = path
        self.url = url
        self.sha = sha
        self.state = state
        self.describe = describe
    }

    public var id: String { path }
}

/// 子模块的参数与解析器。
///
/// - `configArguments`：读 `.gitmodules`（不是 `.git/config`：没初始化的子模块也要列出来）。`--null` 让键值以
///   `key\nvalue\0` 输出，路径里的空格、换行都不需要转义。名字里可以有点（`submodule.a.b.path`），取首尾之间。
/// - `statusArguments`：`git submodule status`（不递归：嵌套的子模块在打开那个子模块后再看）。每行
///   `<前缀><sha> <路径>[ (<describe>)]`，前缀 ` ` / `-` / `+` / `U`。`-c core.quotePath=false` 让中文路径原样输出。
public enum GitSubmoduleParser {
    public static let configArguments = ["config", "--file", ".gitmodules", "--null", "--get-regexp", #"^submodule\..*\.(path|url)$"#]
    public static let statusArguments = ["-c", "core.quotePath=false", "submodule", "status"]

    public struct ConfigEntry: Sendable, Equatable {
        public var name: String
        public var path: String?
        public var url: String?
    }

    /// 解析 `.gitmodules`，按出现顺序。
    public static func parseConfig(_ data: Data) -> [ConfigEntry] {
        var order: [String] = []
        var entries: [String: ConfigEntry] = [:]
        for record in data.split(separator: 0, omittingEmptySubsequences: true) {
            let text = String(decoding: record, as: UTF8.self)
            guard let newline = text.firstIndex(of: "\n") else { continue }
            let key = String(text[..<newline])
            let value = String(text[text.index(after: newline)...])
            guard key.hasPrefix("submodule.") else { continue }
            let rest = key.dropFirst("submodule.".count)
            guard let dot = rest.lastIndex(of: ".") else { continue }
            let name = String(rest[..<dot])
            let field = rest[rest.index(after: dot)...]
            if entries[name] == nil {
                order.append(name)
                entries[name] = ConfigEntry(name: name)
            }
            switch field {
            case "path": entries[name]?.path = value
            case "url": entries[name]?.url = value
            default: break
            }
        }
        return order.compactMap { entries[$0] }
    }

    public struct StatusLine: Sendable, Equatable {
        public var state: GitSubmodule.State
        public var sha: String
        public var path: String
        public var describe: String?
    }

    public static func parseStatus(_ text: String) -> [StatusLine] {
        text.split(whereSeparator: \.isNewline).compactMap { line in
            guard let prefix = line.first else { return nil }
            let state: GitSubmodule.State
            switch prefix {
            case "-": state = .uninitialized
            case "+": state = .outOfSync
            case "U": state = .conflicted
            case " ": state = .current
            default: return nil
            }
            let body = String(line.dropFirst())
            guard let space = body.firstIndex(of: " ") else { return nil }
            let sha = String(body[..<space])
            var rest = String(body[body.index(after: space)...])
            var describe: String?
            if rest.hasSuffix(")"), let open = rest.range(of: " (", options: .backwards) {
                describe = String(rest[open.upperBound..<rest.index(before: rest.endIndex)])
                rest = String(rest[..<open.lowerBound])
            }
            return StatusLine(state: state, sha: sha, path: rest, describe: describe)
        }
    }

    /// 合并两者：`.gitmodules` 为准（没初始化的也列出），状态按路径对上。
    public static func merge(config: [ConfigEntry], status: [StatusLine]) -> [GitSubmodule] {
        let byPath = Dictionary(status.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        return config.compactMap { entry in
            guard let path = entry.path else { return nil }
            let line = byPath[path]
            return GitSubmodule(name: entry.name, path: path, url: entry.url, sha: line?.sha,
                                state: line?.state ?? .uninitialized, describe: line?.describe)
        }
    }
}

/// diff 里一个子模块指针的变化（`--submodule=short`：`Subproject commit <sha>[-dirty]`）。
public struct GitSubmoduleChange: Sendable, Equatable {
    public var path: String
    /// 旧指针；新增子模块时为 `nil`。
    public var oldSHA: String?
    /// 新指针；删除子模块时为 `nil`。
    public var newSHA: String?
    /// 子模块工作区里有未提交的改动（工作区 diff 才会出现 `-dirty`）。
    public var isDirty: Bool

    public init(path: String, oldSHA: String?, newSHA: String?, isDirty: Bool) {
        self.path = path
        self.oldSHA = oldSHA
        self.newSHA = newSHA
        self.isDirty = isDirty
    }

    /// 模式是 `160000`（gitlink）的文件 diff 才是子模块；从 `Subproject commit` 行里取新旧指针。
    public static func parse(_ file: GitFileDiff) -> GitSubmoduleChange? {
        guard file.oldMode == "160000" || file.newMode == "160000" else { return nil }
        var old: String?
        var new: String?
        var dirty = false
        for line in file.hunks.flatMap(\.lines) {
            guard line.text.hasPrefix("Subproject commit ") else { continue }
            var sha = String(line.text.dropFirst("Subproject commit ".count))
            if sha.hasSuffix("-dirty") {
                sha.removeLast("-dirty".count)
                if line.kind != .removed { dirty = true }
            }
            switch line.kind {
            case .removed: old = sha
            case .added: new = sha
            case .context:
                old = old ?? sha
                new = new ?? sha
            }
        }
        // 只有 -dirty 变化时 git 给的是同一个 sha 的 -/+ 两行。
        return GitSubmoduleChange(path: file.path, oldSHA: old, newSHA: new, isDirty: dirty)
    }
}

extension GitClient {
    /// 仓库的子模块（没有 `.gitmodules` 时为空）。只读，不联网。
    public func submodules(in repository: URL) async throws -> [GitSubmodule] {
        guard FileManager.default.fileExists(atPath: repository.appendingPathComponent(".gitmodules").path) else { return [] }
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 1]  // 没有匹配的键时 git config 以 1 退出
        let config = GitSubmoduleParser.parseConfig(try await runner.run(GitSubmoduleParser.configArguments, in: repository, options: options).stdout)
        guard !config.isEmpty else { return [] }
        let status = try await runner.run(GitSubmoduleParser.statusArguments, in: repository, options: .readOnly)
        return GitSubmoduleParser.merge(config: config, status: GitSubmoduleParser.parseStatus(status.stdoutString))
    }

    /// `git submodule update --init --recursive --progress`：初始化并检出父仓库记录的提交（会联网克隆）。
    /// `paths` 为空时处理全部子模块。
    public func updateSubmodules(paths: [String] = [], options: GitNetworkOptions = GitNetworkOptions(), in repository: URL) async throws {
        var arguments = ["submodule", "update", "--init", "--recursive", "--progress"]
        if !paths.isEmpty { arguments += ["--"] + paths }
        try await runNetwork(arguments, in: repository, kind: .clone, options: options)
    }
}
