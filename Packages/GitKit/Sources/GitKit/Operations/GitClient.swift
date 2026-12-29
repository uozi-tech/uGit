import Foundation

/// diff 的比较对象。
public enum GitDiffTarget: Sendable, Equatable {
    /// 工作区相对暂存区（未暂存的改动）。
    case workingTree
    /// 暂存区相对 HEAD（已暂存的改动）。新仓库没有 HEAD 时与空树比较。
    case staged
    /// 某个提交相对它的第一个父提交；根提交与空树比较。
    case commit(String)
    /// 未跟踪文件：整份内容作为新增（`git diff --no-index /dev/null <path>`；符号链接是 `GitDiffParser.newSymlinkPatch`）。
    case untracked(path: String)
    /// 两个修订之间（历史页多选比较）：`threeDot == false` 为 `git diff <base> <head>`（两点）；
    /// `true` 为 `git diff <base>...<head>`（三点：从两者的合并基础到 `head`）。
    case compare(base: String, head: String, threeDot: Bool)
}

/// 类型化的 git 操作层：拼参数 → `GitRunner` → 解析器。
///
/// 这里只放「跑一条命令、解析一次」的薄封装；多步流程（如切分支前 stash）放在 App 的
/// Core 层。所有读命令都带 `GIT_OPTIONAL_LOCKS=0`。
public struct GitClient: Sendable {
    public var runner: GitRunner

    public init(runner: GitRunner = GitRunner()) {
        self.runner = runner
    }

    // MARK: 仓库识别

    /// `directory` 是否在某个仓库的工作区里。目录不存在、不是仓库都返回 `false`。
    public func isRepository(at directory: URL) async -> Bool {
        guard let output = try? await runner.run(["rev-parse", "--is-inside-work-tree"], in: directory, options: .readOnly) else {
            return false
        }
        return output.trimmedStdout == "true"
    }

    /// 工作区根目录（`git rev-parse --show-toplevel`，已解析符号链接）。
    public func repositoryRoot(for directory: URL) async throws -> URL {
        let output = try await runner.run(["rev-parse", "--show-toplevel"], in: directory, options: .readOnly)
        return URL(fileURLWithPath: output.trimmedStdout, isDirectory: true)
    }

    /// 当前分支名；分离头指针时为 `nil`。新仓库（还没有提交）也能拿到分支名。
    public func currentBranch(in repository: URL) async throws -> String? {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 1]  // --quiet 下分离头指针以 1 退出、无输出
        let output = try await runner.run(["symbolic-ref", "--quiet", "--short", "HEAD"], in: repository, options: options)
        let name = output.trimmedStdout
        return output.exitCode == 0 && !name.isEmpty ? name : nil
    }

    /// 所有 remote 名。
    public func remoteNames(in repository: URL) async throws -> [String] {
        let output = try await runner.run(["remote"], in: repository, options: .readOnly)
        return output.stdoutString.split(whereSeparator: \.isNewline).map(String.init)
    }

    /// 仓库的布局信息：工作区根、git 目录、公共 git 目录（全部是绝对路径，已解析符号链接）。
    ///
    /// linked worktree 的 `gitDirectory` 是 `<主仓库>/.git/worktrees/<名字>`，`commonDirectory`
    /// 是主仓库的 `.git`；普通仓库两者相同。`--path-format=absolute` 需要 git 2.31+。
    public func layout(of directory: URL) async throws -> GitRepositoryLayout {
        let output = try await runner.run(
            ["rev-parse", "--path-format=absolute", "--show-toplevel", "--absolute-git-dir", "--git-common-dir"],
            in: directory,
            options: .readOnly
        )
        let lines = output.stdoutString.split(separator: "\n", omittingEmptySubsequences: true).map(String.init)
        guard lines.count == 3 else {
            throw GitParseError(parser: "rev-parse", message: "expected 3 lines, got \(lines.count)", record: output.stdoutString)
        }
        func url(_ path: String) -> URL {
            URL(fileURLWithPath: path, isDirectory: true).resolvingSymlinksInPath()
        }
        return GitRepositoryLayout(root: url(lines[0]), gitDirectory: url(lines[1]), commonDirectory: url(lines[2]))
    }

    /// 所有 remote 及其 URL（`remote.<name>.url`），按配置出现顺序。没有 remote 时为空。
    public func remotes(in repository: URL) async throws -> [GitRemote] {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 1]  // 没有匹配项时 git config 以 1 退出
        let output = try await runner.run(GitRemoteParser.arguments, in: repository, options: options)
        return GitRemoteParser.parse(output.stdout)
    }

    /// 本地与远端分支。
    public func branches(in repository: URL, remoteNames: Set<String> = []) async throws -> [GitBranch] {
        let output = try await runner.run(GitBranchParser.arguments, in: repository, options: .readOnly)
        return try GitBranchParser.parse(output.stdout, remoteNames: remoteNames)
    }

    /// 最近检出过的分支名（reflog，新的在前，最多 `limit` 个）。可能含已删除的分支，调用方按现有分支过滤。
    /// 还没有提交（unborn）或没有 reflog 时返回空。
    public func recentBranches(limit: Int, in repository: URL) async throws -> [String] {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 128]  // 128：当前分支还没有提交
        let output = try await runner.run(GitRecentBranchesParser.arguments, in: repository, options: options)
        return GitRecentBranchesParser.parse(String(decoding: output.stdout, as: UTF8.self), limit: limit)
    }

    /// remote 的默认分支：`refs/remotes/<remote>/HEAD` 指向的分支名（不带 remote 前缀）。
    /// clone 时 git 会写这个符号引用；手动 `remote add` 的仓库通常没有，返回 nil。
    public func remoteDefaultBranch(remote: String, in repository: URL) async throws -> String? {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 1]  // 1：符号引用不存在
        let output = try await runner.run(["symbolic-ref", "--quiet", "refs/remotes/\(remote)/HEAD"], in: repository, options: options)
        let target = output.trimmedStdout
        let prefix = "refs/remotes/\(remote)/"
        guard target.hasPrefix(prefix), target.count > prefix.count else { return nil }
        return String(target.dropFirst(prefix.count))
    }

    /// 某个提交改动的文件列表（合并提交相对第一个父提交，根提交相对空树）。
    public func changedFiles(in repository: URL, commit revision: String) async throws -> [GitChangedFile] {
        let output = try await runner.run(GitNameStatusParser.arguments(for: revision), in: repository, options: .readOnly)
        return try GitNameStatusParser.parse(output.stdout)
    }

    /// 某个提交的增删行数合计（口径同 `changedFiles(in:commit:)`）。
    public func diffStat(in repository: URL, commit revision: String) async throws -> GitDiffStat {
        let output = try await runner.run(GitNumstatParser.arguments(for: revision), in: repository, options: .readOnly)
        return GitNumstatParser.parse(String(decoding: output.stdout, as: UTF8.self))
    }

    /// 两个修订之间改动的文件（`git diff --name-status`，参数同 `GitNameStatusParser` 的提交版）。
    public func changedFiles(in repository: URL, base: String, head: String, threeDot: Bool) async throws -> [GitChangedFile] {
        let arguments = GitDiffParser.globalOptions + ["diff", "--name-status", "-z", "--find-renames", "--no-color", "--no-ext-diff"]
            + Self.compareRevisions(base: base, head: head, threeDot: threeDot) + ["--"]
        let output = try await runner.run(arguments, in: repository, options: .readOnly)
        return try GitNameStatusParser.parse(output.stdout)
    }

    /// 两个修订之间的增删行数合计（口径同 `changedFiles(in:base:head:threeDot:)`）。
    public func diffStat(in repository: URL, base: String, head: String, threeDot: Bool) async throws -> GitDiffStat {
        let arguments = GitNumstatParser.arguments(base: base, head: head, threeDot: threeDot)
        let output = try await runner.run(arguments, in: repository, options: .readOnly)
        return GitNumstatParser.parse(String(decoding: output.stdout, as: UTF8.self))
    }

    static func compareRevisions(base: String, head: String, threeDot: Bool) -> [String] {
        threeDot ? ["\(base)...\(head)"] : [base, head]
    }

    /// `git --version` 的版本号部分（如 `2.50.1 (Apple Git-155)`）。
    public func version() async throws -> String {
        let output = try await runner.run(["--version"], options: GitRunOptions(timeout: .seconds(10)))
        let text = output.trimmedStdout
        return text.hasPrefix("git version ") ? String(text.dropFirst("git version ".count)) : text
    }

    // MARK: 状态

    public func status(in repository: URL, includeIgnored: Bool = false) async throws -> GitStatus {
        let output = try await runner.run(
            GitStatusParser.arguments(includeIgnored: includeIgnored),
            in: repository,
            options: .readOnly
        )
        return try GitStatusParser.parse(output.stdout)
    }

    /// 轻量 status（`GitStatusParser.summaryArguments`）：仓库列表的改动 / ahead-behind 指示器用。
    /// 未跟踪目录不展开、不检测重命名，条目只够判断「有没有改动」，不要拿去显示文件列表。
    public func statusSummary(in repository: URL, timeout: Duration? = nil) async throws -> GitStatus {
        var options = GitRunOptions.readOnly
        options.timeout = timeout
        let output = try await runner.run(GitStatusParser.summaryArguments, in: repository, options: options)
        return try GitStatusParser.parse(output.stdout)
    }

    // MARK: 历史

    /// - Parameters:
    ///   - range: 修订或范围（`main`、`main..feature`）；`nil` 为 HEAD。
    ///   - paths: 只看这些路径的历史。
    ///   - limit / skip: 分页。
    ///   - remoteNames: 已知 remote 名，帮助拆分 `refs/remotes/<remote>/<branch>`。
    /// 当前分支还没有提交时返回空数组。
    public func log(
        in repository: URL,
        range: String? = nil,
        paths: [String] = [],
        limit: Int? = nil,
        skip: Int = 0,
        remoteNames: Set<String> = []
    ) async throws -> [GitCommit] {
        var arguments = GitLogParser.arguments
        if let limit { arguments.append("--max-count=\(limit)") }
        if skip > 0 { arguments.append("--skip=\(skip)") }
        // 不显式写 HEAD：省略时 git 对空仓库报「does not have any commits yet」，能和坏修订区分开。
        if let range { arguments.append(range) }
        arguments.append("--")
        arguments.append(contentsOf: paths)
        do {
            let output = try await runner.run(arguments, in: repository, options: .readOnly)
            return try GitLogParser.parse(output.stdout, remoteNames: remoteNames)
        } catch let error as GitError where error.reason == .noCommitsYet && range == nil {
            return []
        }
    }

    // MARK: Diff

    /// 解析后的 diff。
    public func diff(
        in repository: URL,
        target: GitDiffTarget,
        paths: [String] = [],
        contextLines: Int = 3,
        whitespace: GitDiffWhitespace = .none
    ) async throws -> [GitFileDiff] {
        try GitDiffParser.parse(try await rawDiff(in: repository, target: target, paths: paths,
                                                  contextLines: contextLines, whitespace: whitespace))
    }

    /// 原始补丁文本（未解析）。
    public func rawDiff(
        in repository: URL,
        target: GitDiffTarget,
        paths: [String] = [],
        contextLines: Int = 3,
        whitespace: GitDiffWhitespace = .none
    ) async throws -> Data {
        var options = GitRunOptions.readOnly
        var arguments = GitDiffParser.globalOptions
        let common = GitDiffParser.options + GitDiffParser.whitespaceArguments(whitespace) + ["--unified=\(contextLines)"]
        switch target {
        case .workingTree:
            arguments += ["diff"] + common + ["--"] + paths
        case .staged:
            arguments += ["diff", "--cached"] + common + ["--"] + paths
        case .commit(let revision):
            // diff-tree：根提交用 --root 与空树比；合并提交只看第一个父提交。
            arguments += ["diff-tree", "-r", "-p", "--root", "--no-commit-id", "--diff-merges=first-parent"]
                + common + [revision, "--"] + paths
        case .untracked(let path):
            // 符号链接自己拼补丁：链接指向目录时 `--no-index` 会把它当目录、去比 `<链接>/null`，只报错不出补丁。
            if let target = try? FileManager.default.destinationOfSymbolicLink(atPath: repository.appendingPathComponent(path).path) {
                return GitDiffParser.newSymlinkPatch(path: path, target: target)
            }
            // --no-index 有差异时退出码为 1，出错也是 1：有差异必有补丁，所以 1 + 空输出 + 有报错按失败抛。
            options.acceptedExitCodes = [0, 1]
            arguments += ["diff", "--no-index"] + common + ["--", "/dev/null", path]
            let output = try await runner.run(arguments, in: repository, options: options)
            if output.exitCode == 1, output.stdout.isEmpty, !output.stderr.isEmpty {
                throw GitError.commandFailed(GitCommandFailure(arguments: arguments, exitCode: 1, stderr: output.stderrString))
            }
            return output.stdout
        case .compare(let base, let head, let threeDot):
            arguments += ["diff"] + common + Self.compareRevisions(base: base, head: head, threeDot: threeDot) + ["--"] + paths
        }
        return try await runner.run(arguments, in: repository, options: options).stdout
    }

    // MARK: 文件内容

    /// 某个版本里一个文件的原始字节（图片 diff 的新旧两侧、展开上下文时补读的行）。
    ///
    /// `revision` 为 `nil` 时读暂存区（stage 0，即 `:<path>`），否则读 `<revision>:<path>`（路径相对仓库根）。
    /// 对象不存在（新增文件的旧侧、根提交的父提交、路径不在该版本里）返回 `nil`，不抛错。
    ///
    /// 用 `git cat-file --batch`：输出头是 `<oid> <type> <size>` 或 `<spec> missing`，不用按错误文案区分
    /// 「不存在」和别的失败；`cat-file` 不走 textconv / 过滤器，读到的就是库里的字节。`--batch` 按行读输入，
    /// 路径里含换行时无法表达，直接返回 `nil`。
    public func blob(in repository: URL, revision: String?, path: String) async throws -> Data? {
        guard !path.contains("\n"), !(revision ?? "").contains("\n") else { return nil }
        let spec = "\(revision ?? ""):\(path)\n"
        var options = GitRunOptions.readOnly
        options.standardInput = Data(spec.utf8)
        let output = try await runner.run(["cat-file", "--batch"], in: repository, options: options)
        return Self.parseBatchBlob(output.stdout)
    }

    /// blob 的字节数（`cat-file --batch-check`，不读内容）；对象不存在或不是 blob 为 `nil`。读全文前先判大小用。
    public func blobSize(in repository: URL, revision: String?, path: String) async throws -> Int? {
        guard !path.contains("\n"), !(revision ?? "").contains("\n") else { return nil }
        var options = GitRunOptions.readOnly
        options.standardInput = Data("\(revision ?? ""):\(path)\n".utf8)
        let output = try await runner.run(["cat-file", "--batch-check"], in: repository, options: options)
        return Self.parseBatchCheckSize(output.trimmedStdout)
    }

    /// `--batch-check` 一行：`<oid> blob <size>`；`missing` / 其他类型为 `nil`。
    static func parseBatchCheckSize(_ line: String) -> Int? {
        let fields = line.split(separator: " ")
        guard fields.count == 3, fields[1] == "blob" else { return nil }
        return Int(fields[2])
    }

    /// `cat-file --batch` 单个对象的输出：头一行 `<oid> blob <size>` 后跟 size 字节；其他类型或 missing 为 `nil`。
    static func parseBatchBlob(_ data: Data) -> Data? {
        guard let newline = data.firstIndex(of: 0x0A) else { return nil }
        let header = String(decoding: data[data.startIndex..<newline], as: UTF8.self).split(separator: " ")
        guard header.count == 3, header[1] == "blob", let size = Int(header[2]) else { return nil }
        let start = data.index(after: newline)
        guard data.distance(from: start, to: data.endIndex) >= size else { return nil }
        return Data(data[start..<data.index(start, offsetBy: size)])
    }
}
