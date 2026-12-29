import Foundation

/// `run_git` 的命令分级：只读（不问就跑、只读模式也放行）与「永远人工确认」。按**参数数组**判，不经 shell。
///
/// 只读判定是安全边界，规则是白名单：认得的子命令 + 认得安全的写法才算只读，其余一律交给用户确认。
/// 不沿用 AgentKit 给 `run_command` 写的 git 规则（`ReadOnlyShellCommand`）——那一套面向远端 shell，放在本机仓库里有洞：
/// - `-C <目录>` 被当成只读前缀：能读到磁盘上别的仓库；
/// - `grep` 无条件放行：`-O<命令>` / `--open-files-in-pager` 会把匹配到的文件交给任意命令执行；
/// - `diff` / `grep` 的 `--no-index`、`blame --contents` 能读仓库外的任意文件。
nonisolated enum GitCommandRules {
    // MARK: - 只读

    static func isReadOnly(_ args: [String]) -> Bool {
        guard !args.contains(where: isSensitive) else { return false }
        var rest = args[...]
        // 全局选项只认 `--no-pager`：`-C` / `--git-dir` / `--work-tree` 换仓库，`-c` 能改 pager、fsmonitor 之类（等于执行命令）。
        while let flag = rest.first, flag.hasPrefix("-") {
            guard flag == "--no-pager" else { return false }
            rest = rest.dropFirst()
        }
        guard let sub = rest.first else { return false }
        let tail = Array(rest.dropFirst())
        switch sub {
        case "status", "ls-files", "ls-tree", "rev-parse", "describe", "shortlog", "rev-list", "merge-base",
             "show-ref", "for-each-ref", "name-rev", "cat-file", "count-objects", "check-ignore", "check-attr":
            return true
        case "diff":
            // 有路径指向工作区外时 `git diff <路径> <路径>` 自动按 `--no-index` 比较任意文件，所以带这种路径的也不算只读。
            return !hasLong(tail, ["--output", "--ext-diff", "--no-index"]) && !tail.contains(where: pointsOutside)
        case "log", "show", "diff-tree", "whatchanged":
            return !hasLong(tail, ["--output", "--ext-diff"])
        case "blame", "annotate":
            return !hasLong(tail, ["--contents"])
        case "grep":
            // `-O` 可以和别的短选项合写（`-nOsh`），所以按字母查。
            return !hasLong(tail, ["--open-files-in-pager", "--no-index"]) && !hasShort(tail, "O")
        case "branch":
            return isListing(tail, flags: branchListFlags)
        case "tag":
            return isListing(tail, flags: tagListFlags)
        case "remote":
            return tail.isEmpty || tail == ["-v"] || (tail.count == 2 && tail[0] == "get-url" && !tail[1].hasPrefix("-"))
        case "stash":
            guard let action = tail.first else { return false }
            if action == "list" { return !hasLong(tail, ["--output"]) }
            return action == "show" && !hasLong(tail, ["--output", "--ext-diff"])
        case "reflog":
            // `expire` / `delete` / `drop` 会删条目；其余（省略、`show`、`exists`、引用名）只读。
            return !["expire", "delete", "drop"].contains(tail.first ?? "") && !hasLong(tail, ["--output", "--ext-diff"])
        case "worktree":
            return tail.first == "list"
        default:
            return false
        }
    }

    /// 列出分支时能带的选项（带 `=值` 的写法也算）。
    private static let branchListFlags: Set<String> = [
        "-a", "-r", "-v", "-vv", "-l", "-i", "--all", "--remotes", "--list", "--show-current", "--verbose", "--ignore-case",
        "--merged", "--no-merged", "--contains", "--no-contains", "--points-at", "--sort", "--format",
        "--column", "--no-column", "--abbrev", "--no-abbrev", "--color", "--no-color",
    ]
    private static let tagListFlags: Set<String> = [
        "-l", "-n", "-i", "--list", "--ignore-case", "--merged", "--no-merged", "--contains", "--no-contains",
        "--points-at", "--sort", "--format", "--column", "--no-column", "--color", "--no-color",
    ]
    /// 出现这些才是「列出」模式：此时不带 `-` 的参数是匹配模式 / 修订，不是要新建的名字。
    private static let listTriggers: Set<String> = [
        "-l", "--list", "--merged", "--no-merged", "--contains", "--no-contains", "--points-at",
    ]

    /// `branch` / `tag`：只有认得的列出选项；带了普通参数时必须处在列出模式（否则 `git branch foo` 是新建）。
    private static func isListing(_ tail: [String], flags: Set<String>) -> Bool {
        var listing = false
        var hasOperand = false
        for arg in tail {
            guard arg.hasPrefix("-") else {
                hasOperand = true
                continue
            }
            let name = arg.split(separator: "=", maxSplits: 1).first.map(String.init) ?? arg
            // `-n` 可以带行数（`-n5`）。
            guard flags.contains(name) || (flags.contains("-n") && arg.hasPrefix("-n") && arg.dropFirst(2).allSatisfy(\.isNumber)) else {
                return false
            }
            if listTriggers.contains(name) { listing = true }
        }
        return !hasOperand || listing
    }

    /// 绝对路径、`~`、带 `..` 路径段的参数（修订范围 `a..b` 不算）。
    private static func pointsOutside(_ arg: String) -> Bool {
        guard !arg.hasPrefix("-") else { return false }
        return arg.hasPrefix("/") || arg.hasPrefix("~") || arg.split(separator: "/", omittingEmptySubsequences: false).contains("..")
    }

    private static func hasLong(_ args: [String], _ names: [String]) -> Bool {
        args.contains { arg in names.contains { arg == $0 || arg.hasPrefix($0 + "=") } }
    }

    private static func hasShort(_ args: [String], _ letters: String) -> Bool {
        args.contains { arg in
            arg.hasPrefix("-") && !arg.hasPrefix("--") && arg.dropFirst().contains { letters.contains($0) }
        }
    }

    /// 参数里提到凭据、私钥、令牌这类目标时不自动跑（`git show HEAD:.env`、`git grep password`）：
    /// 输出会原样发给模型服务，先让用户看一眼。词表与 AgentKit 的只读规则一致。
    static func isSensitive(_ arg: String) -> Bool {
        let lower = arg.lowercased()
        return sensitiveWords.contains { lower.contains($0) }
    }

    private static let sensitiveWords = [
        ".ssh", ".aws", ".gnupg", ".netrc", ".git-credentials", ".env", "id_rsa", "id_dsa", "id_ecdsa", "id_ed25519",
        ".pem", ".key", ".p12", ".pfx", ".keystore", "password", "secret", "credential", "token", "keychain",
    ]

    // MARK: - 永远人工确认

    /// 强推、删远端分支、`reset --hard`、`clean -f`、强制切换 / 丢弃储藏（未提交的改动找不回来）、
    /// 改写历史（`commit --amend`、`rebase`、`filter-branch`、`filter-repo`、`replace`）、强制删分支。
    static func isAlwaysManual(_ args: [String]) -> Bool {
        var rest = args[...]
        while let flag = rest.first, flag.hasPrefix("-") {
            rest = rest.dropFirst(flag == "-C" || flag == "-c" ? 2 : 1)
        }
        guard let sub = rest.first else { return false }
        let tail = Array(rest.dropFirst())
        switch sub {
        case "push":
            // 短选项可以合写：`-uf`、`-fu` 都是强推，`-d` 是删远端分支。
            return hasLong(tail, ["--force", "--force-with-lease", "--force-if-includes", "--delete", "--mirror", "--prune"])
                || hasShort(tail, "fd")
                || tail.contains { !$0.hasPrefix("-") && ($0.hasPrefix("+") || $0.hasPrefix(":")) }
        case "reset":
            return hasLong(tail, ["--hard", "--merge", "--keep"])
        case "clean":
            return hasLong(tail, ["--force"]) || hasShort(tail, "f")
        case "commit":
            return hasLong(tail, ["--amend"])
        case "rebase", "filter-branch", "filter-repo", "replace":
            return true
        case "branch":
            let deletes = hasLong(tail, ["--delete"]) || hasShort(tail, "d")
            let forces = hasLong(tail, ["--force"]) || hasShort(tail, "f")
            return hasShort(tail, "D") || (deletes && forces)
        case "checkout", "switch":
            return hasLong(tail, ["--force", "--discard-changes"]) || hasShort(tail, "f")
        case "stash":
            return tail.first == "drop" || tail.first == "clear"
        default:
            return false
        }
    }
}
