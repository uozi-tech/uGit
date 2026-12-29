import Foundation

// MARK: - 扫描

/// 清理扫描用到的参数与输出解析（与 `GitClient.cleanupScan` 配套，改 flag 时同步改这里和测试）。
public enum GitCleanupScanner {
    /// 每个分支最多列出多少个独有提交（总数另记）。
    public static let uniqueCommitLimit = 50
    /// 未跟踪文件超过这个数就不逐个比对，落地情况记为 `.unknown`。
    public static let untrackedFileLimit = 2_000
    /// 单条比较命令（cherry / merge-tree / diff / apply）的时限。
    static let commandTimeout: Duration = .seconds(30)
    /// 一个仓库里同时判几个提交 / 工作树：按核数放宽（每个判定是一串短的 git 子进程，大多花在读对象上），2 到 6 个。
    /// 实测见 docs/branch-cleanup.md §2.4。
    public static let defaultConcurrency = max(2, min(6, ProcessInfo.processInfo.activeProcessorCount / 3))
    /// base 的根提交超过这么多（合并过大量无关历史）就不用 `--contains` 批量判共同祖先，退回逐个 `merge-base`。
    static let rootLimit = 64

    /// 有界并行的 `map`：最多 `limit` 个同时跑，结果按输入顺序返回。取消时抛 `CancellationError`
    /// （子任务随之取消，在跑的 git 子进程由 `GitRunner` 终止）。
    static func boundedMap<Input: Sendable, Output: Sendable>(
        _ inputs: [Input], limit: Int, _ transform: @escaping @Sendable (Input) async -> Output
    ) async throws -> [Output] {
        guard !inputs.isEmpty else { return [] }
        var results = [Output?](repeating: nil, count: inputs.count)
        try await withThrowingTaskGroup(of: (Int, Output).self) { group in
            var next = 0
            func enqueue() {
                guard next < inputs.count else { return }
                let index = next
                let input = inputs[index]
                next += 1
                group.addTask {
                    try Task.checkCancellation()
                    return (index, await transform(input))
                }
            }
            for _ in 0..<max(1, limit) { enqueue() }
            while let (index, output) = try await group.next() {
                results[index] = output
                try Task.checkCancellation()
                enqueue()
            }
        }
        try Task.checkCancellation()
        return results.map { $0! }
    }

    /// 已经是 base 祖先的分支：`for-each-ref --merged=<base>`，整个仓库一条命令。
    /// `--format=%(refname)` 每行一个完整引用名；符号引用（`origin/HEAD`）也会列出，调用方按分支列表取交集。
    static func mergedArguments(base: String) -> [String] {
        ["for-each-ref", "--merged=\(base)", "--format=%(refname)", "refs/heads", "refs/remotes"]
    }

    /// 工作树的未提交内容：`status --porcelain=v2 -z`，输出交给 `GitStatusParser.parse`。
    /// - `--untracked-files=normal`：未跟踪目录只报目录本身（逐个文件另用 `ls-files`，只在需要比对时跑）；
    ///   覆盖用户的 `status.showUntrackedFiles`。
    /// - `--ignored=no`：忽略的路径另外列（`ignoredArguments`）。`--ignored=traditional` 为了判断忽略的目录是不是空的、
    ///   会把 `build/`、`node_modules/` 整棵走一遍（实测一个 Xcode 工作树 7.8 万个路径、0.3–0.9 秒，并行时内核里互相拖慢），
    ///   而结果只报目录本身。
    /// - `--no-renames`：只关心有没有改动、改了哪些路径；覆盖 `status.renames`。
    static let statusArguments = [
        "status", "--porcelain=v2", "-z", "--branch",
        "--untracked-files=normal", "--ignored=no", "--no-renames",
    ]

    /// 被忽略的路径，和 `status --untracked-files=normal --ignored=traditional` 的 `!` 行逐条一致（同一套 dir.c 规则：
    /// 整目录被忽略时只报目录、空目录不报），但不进被忽略的目录里数文件。只有一处不同：它不进未跟踪的目录，
    /// 未跟踪目录里的忽略项由 `ignoredInsideArguments` 补上。
    static let ignoredArguments = ["ls-files", "-z", "--others", "--ignored", "--exclude-standard", "--directory", "--no-empty-directory"]

    /// 未跟踪目录（`? dir/`）里的忽略项：只在这几个目录里跑 traditional 的 status（路径按字面量）。
    static func ignoredInsideArguments(_ directories: [String]) -> [String] {
        ["--literal-pathspecs", "status", "--porcelain=v2", "-z", "--untracked-files=normal", "--ignored=traditional", "--no-renames", "--"]
            + directories
    }

    /// 未跟踪目录超过这么多就不逐个列在命令行上，整个工作树跑一次 traditional 的 status 取忽略项。
    static let ignoredInsideLimit = 256

    /// traditional 的 status 里 `!` 行的顺序（git 按路径的字节序排）。
    static func sortedLikeGit(_ paths: [String]) -> [String] {
        paths.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
    }

    /// 已跟踪文件相对 HEAD 的全部改动（暂存 + 未暂存），用来在 base 上反向套用。
    /// - `--binary --full-index`：二进制文件也生成能 apply 的补丁；
    /// - `--no-renames`：删 + 增，apply 不依赖相似度检测（覆盖 `diff.renames`）；
    /// - 其余同 `GitDiffParser.options`：固定前缀、不走外部 diff / textconv、子模块只给提交变化。
    static let uncommittedDiffArguments = GitDiffParser.globalOptions + [
        "diff", "HEAD", "--binary", "--full-index", "--no-renames",
        "--no-color", "--no-ext-diff", "--no-textconv",
        "--src-prefix=a/", "--dst-prefix=b/", "--submodule=short", "--",
    ]

    /// 在 base 的临时 index 上检查补丁能不能反向套用：能 = 改动后的内容已经在 base 里。
    /// `--whitespace=nowarn` 覆盖 `apply.whitespace=error`（只检查，不该因为空白规则失败）。
    static let reverseApplyCheckArguments = ["apply", "--cached", "--check", "--reverse", "--whitespace=nowarn", "-"]

    /// 逐个列出未跟踪、未忽略的文件（展开目录），路径相对工作区根。
    static let untrackedFilesArguments = ["ls-files", "--others", "--exclude-standard", "-z"]

    /// 已跟踪的文件（只读 index，不碰工作区文件），给「有没有被移出本机的文件」用。
    static let trackedFilesArguments = ["ls-files", "-z"]

    /// 被文件提供方（iCloud 云盘「优化 Mac 存储空间」、`~/Library/CloudStorage` 下的网盘）移出本机、只剩占位的文件
    /// 带这个标志（`SF_DATALESS`）。`lstat` 看标志不会触发下载，读内容会。
    static let datalessFlag: UInt32 = 0x4000_0000

    /// 这个目录可能有被移出本机的文件：在 iCloud 云盘里（含同步到 iCloud 的「文稿」「桌面」），或在
    /// `~/Library/CloudStorage` 下。只有这种工作树才逐个查文件标志，普通目录不多花一次 `ls-files`。
    static func mayHoldEvictedFiles(_ directory: URL) -> Bool {
        if directory.path.contains("/Library/CloudStorage/") || directory.path.contains("/Library/Mobile Documents/") { return true }
        #if canImport(Darwin)
        return (try? directory.resourceValues(forKeys: [.isUbiquitousItemKey]).isUbiquitousItem) == true
        #else
        return false
        #endif
    }

    static func isEvicted(_ path: String) -> Bool {
        #if canImport(Darwin)
        var info = stat()
        return lstat(path, &info) == 0 && info.st_flags & datalessFlag != 0
        #else
        return false
        #endif
    }

    /// `ls-files -z` 列出的文件里有被移出本机的（找到一个就停）。
    ///
    /// git 读到这种文件（status 刷新 index 时 stat 对不上要重算内容、diff、hash-object）会等它下载：没网或同步卡住时
    /// 一直等到时限（实测 iCloud「文稿」里的一个工作树每次扫描都卡满 30 秒），有网时一次只读扫描却去下载用户的文件。
    /// 所以这种工作树不读内容，落地情况记为判断不了（同超时的结果，结论 review）。
    static func hasEvictedFiles(_ listing: Data, in worktree: URL) -> Bool {
        listing.split(separator: 0, omittingEmptySubsequences: true).contains { record in
            isEvicted(worktree.appendingPathComponent(String(decoding: record, as: UTF8.self)).path)
        }
    }

    /// `git cherry <base> <tip>` 的输出：每行 `+ <sha>`（base 里没有等价提交）或 `- <sha>`（有）。
    /// 按 git 的输出顺序（旧的在前）。不认识的行忽略。
    public static func parseCherry(_ output: String) -> (unique: [String], equivalent: Int) {
        var unique: [String] = []
        var equivalent = 0
        for line in output.split(whereSeparator: \.isNewline) {
            let fields = line.split(separator: " ", omittingEmptySubsequences: true)
            guard fields.count >= 2 else { continue }
            switch fields[0] {
            case "+": unique.append(String(fields[1]))
            case "-": equivalent += 1
            default: continue
            }
        }
        return (unique, equivalent)
    }

    /// `cat-file --batch-check` 每行 `<oid> <type> <size>` 或 `<spec> missing`：blob 的 oid，其余为 `nil`。
    static func parseBatchCheckOID(_ line: Substring) -> String? {
        let fields = line.split(separator: " ")
        guard fields.count == 3, fields[1] == "blob" else { return nil }
        return String(fields[0])
    }
}

/// 工作树里有被移出本机（iCloud 等，`SF_DATALESS`）的文件，清理扫描不读它的内容（见 `GitCleanupScanner.hasEvictedFiles`）。
public struct GitCleanupEvictedFilesError: Error, Sendable, Equatable {
    public var path: String
}

extension GitClient {
    /// 扫描一个仓库的分支和工作树，按 `policy` 给出清理结论。只读：不改引用、index、工作区
    /// （`merge-tree` 会往对象库写不可达的临时对象，由 gc 回收；反向套用检查用的是临时 index 文件）。
    ///
    /// 单个分支 / 工作树的证据拿不到时记为 `.unknown`（结论 keep / review），不让整次扫描失败；
    /// base 解析不了、列不出分支或工作树时抛错；取消时抛 `CancellationError`（在跑的 git 子进程随之终止）。
    ///
    /// - Parameters:
    ///   - branches: 调用方刚列过的全部分支（`branches(in:remoteNames:)`，含远端）；给了就不再列一遍。
    ///   - cache: 跨扫描复用的落地结论（按 base 与 tip 的 sha），重扫时没变的分支不再跑 cherry / merge-tree。
    ///   - concurrency: 同时判几个提交 / 工作树（结果顺序与串行一致）。
    ///   - progress: 每判完一个提交 / 工作树调用一次（命令行接口用它给长请求续期，不带进度数值）。
    public func cleanupScan(
        policy: GitCleanupPolicy,
        in repository: URL,
        branches knownBranches: [GitBranch]? = nil,
        cache: GitCleanupScanCache? = nil,
        concurrency: Int = GitCleanupScanner.defaultConcurrency,
        progress: (@Sendable () -> Void)? = nil
    ) async throws -> GitCleanupScan {
        guard !policy.base.hasPrefix("-") else { throw GitError.commandFailed(.invalidRevision(policy.base)) }
        // 互不依赖的整仓库查询一起跑：不用 base 的 sha 的和解析 base 同时起跑，用 sha 的等它一到就一起跑
        // （一个小仓库的耗时大多是这一串前后依赖的短子进程，少一段就少一次进程启动的等待）。
        async let fullName = try? runner.run(["rev-parse", "--symbolic-full-name", policy.base], in: repository, options: .readOnly).trimmedStdout
        async let worktreeListing = worktrees(in: repository)
        async let commonOutput = policy.orphanDirectoryContainers.isEmpty
            ? nil
            : runner.run(["rev-parse", "--path-format=absolute", "--git-common-dir"], in: repository, options: .readOnly)
        let baseSHA = try await runner.run(["rev-parse", "--verify", "\(policy.base)^{commit}"], in: repository, options: .readOnly).trimmedStdout
        async let baseTreeOutput = runner.run(["rev-parse", "--verify", "\(baseSHA)^{tree}"], in: repository, options: .readOnly)
        async let mergedOutput = runner.run(GitCleanupScanner.mergedArguments(base: baseSHA), in: repository, options: .readOnly)
        async let relatedRefs = self.refsSharingHistory(with: baseSHA, in: repository)
        let baseTree = try await baseTreeOutput.trimmedStdout
        let allBranches: [GitBranch]
        if let knownBranches {
            allBranches = knownBranches
        } else {
            allBranches = try await branches(in: repository, remoteNames: Set(try await remoteNames(in: repository)))
        }
        let merged = Set(try await mergedOutput.stdoutString.split(whereSeparator: \.isNewline).map(String.init))
        let related = await relatedRefs
        let worktreeList = try await worktreeListing
        let commonDirectory = try await commonOutput?.trimmedStdout
        let baseRefs: Set<String> = await fullName.map { $0.hasPrefix("refs/") ? [$0] : [] } ?? []

        let context = CleanupContext(client: self, repository: repository, baseSHA: baseSHA, baseTree: baseTree, cache: cache)
        let branches = allBranches.filter { policy.includeRemoteBranches || !$0.isRemote }
        let localBranches = Dictionary(allBranches.filter { !$0.isRemote }.map { ($0.refName, $0) }, uniquingKeysWith: { first, _ in first })
        let inUse = policy.inUsePaths.map(Self.canonicalPath)
        let worktreeInputs = worktreeList.filter { !$0.isBare }.map { worktree in
            (worktree: worktree, inUse: Self.isInUse(worktree.path, inUsePaths: inUse))
        }

        // 1. 要判的提交：分支 tip、要检查的工作树的 HEAD，按 sha 去重（同一个提交只判一次）。
        //    `merged` / `related` 是整仓库一次查出来的（引用才有；分离头指针的 HEAD 由 landing 自己查）。
        var tips: [String] = []
        var hints: [String: CleanupContext.Hint] = [:]
        func want(_ sha: String, refName: String?) {
            if hints[sha] == nil { tips.append(sha) }
            var hint = hints[sha] ?? CleanupContext.Hint()
            if let refName {
                if merged.contains(refName) { hint.merged = true } else if hint.merged == nil { hint.merged = false }
                if let related {
                    if related.contains(refName) { hint.related = true } else if hint.related == nil { hint.related = false }
                }
            }
            hints[sha] = hint
        }
        for branch in branches { want(branch.sha, refName: branch.refName) }
        for input in worktreeInputs where CleanupContext.inspects(input.worktree, inUse: input.inUse) {
            if let head = input.worktree.head { want(head, refName: input.worktree.branchRef) }
        }
        let tipHints = hints

        // 提交的落地判定和工作树的未提交内容互不依赖，放进同一个有界的池子一起跑（工作树的 status 先起跑：
        // 它们是最长的几项，排在最后就成了尾巴）。结论在后面按原来的顺序拼。
        let inspected = worktreeInputs.indices.filter { index in
            CleanupContext.inspects(worktreeInputs[index].worktree, inUse: worktreeInputs[index].inUse) && worktreeInputs[index].worktree.head != nil
        }
        let jobs = inspected.map(CleanupContext.Job.files) + tips.map(CleanupContext.Job.landing)
        let outcomes = try await GitCleanupScanner.boundedMap(jobs, limit: concurrency) { job -> CleanupContext.Outcome in
            let outcome: CleanupContext.Outcome
            switch job {
            case .files(let index):
                outcome = .files(index, try? await context.files(at: worktreeInputs[index].worktree.url))
            case .landing(let tip):
                outcome = .landing(tip, await context.landing(of: tip, hint: tipHints[tip] ?? CleanupContext.Hint()))
            }
            progress?()
            return outcome
        }
        var landings: [String: GitCommitLanding] = [:]
        var inspections: [Int: (files: GitWorktreeFiles, status: Data)] = [:]
        for outcome in outcomes {
            switch outcome {
            case .landing(let tip, let landing): landings[tip] = landing
            case .files(let index, let result): inspections[index] = result
            }
        }

        // 2. 分支自身的结论
        var branchItems = branches.map { branch in
            let hosting = Self.hostingSignal(for: branch, in: policy)
            let landing = landings[branch.sha] ?? .unknown
            let (verdict, reasons) = GitCleanupClassifier.classify(
                branch: branch, landing: landing, baseRefs: baseRefs, policy: policy, hosting: hosting
            )
            return GitBranchCleanupItem(
                branch: branch,
                landing: landing,
                checkedOutWorktree: nil,
                verdict: verdict,
                reasons: reasons,
                token: GitCleanupToken.make([baseSHA, branch.refName, branch.sha])
            )
        }

        // 3. 工作树（status 与未提交内容的落地检查已在上面的池子里跑完）
        let worktreeItems = worktreeInputs.enumerated().map { index, input in
            let worktree = input.worktree
            if !inspected.contains(index) { progress?() }
            return context.worktreeItem(
                worktree,
                branch: worktree.branchRef.flatMap { localBranches[$0] },
                landing: worktree.head.flatMap { landings[$0] },
                inspection: inspections[index],
                inUse: input.inUse,
                baseRefs: baseRefs,
                policy: policy
            )
        }

        // 4. 检出在工作树里的分支跟着工作树走：工作树能清，分支才能清。
        let byBranch = Dictionary(worktreeItems.compactMap { item in item.worktree.branchRef.map { ($0, item) } }, uniquingKeysWith: { first, _ in first })
        for index in branchItems.indices {
            guard !branchItems[index].branch.isRemote, let item = byBranch[branchItems[index].branch.refName] else { continue }
            branchItems[index].checkedOutWorktree = item.worktree.path
            if item.worktree.isMain {
                branchItems[index].verdict = .keep
                branchItems[index].reasons.insert(.currentHead, at: 0)
            } else {
                branchItems[index].verdict = max(branchItems[index].verdict, item.verdict)
                branchItems[index].reasons.append(.checkedOut)
            }
        }

        // 5. 孤儿目录
        var directories: [GitDirectoryCleanupItem] = []
        if let main = worktreeList.first(where: \.isMain), let commonDirectory {
            let registered = Set(worktreeList.map { Self.canonicalPath($0.path) })
            directories = Self.orphanDirectories(root: main.url, commonDirectory: commonDirectory, registered: registered, inUsePaths: inUse, policy: policy)
        }

        return GitCleanupScan(base: policy.base, baseSHA: baseSHA, branches: branchItems, worktrees: worktreeItems, directories: directories)
    }

    /// 和 `base` 有共同祖先的引用（完整引用名）：两段历史有公共提交 ⇔ 一方能走到另一方的某个根提交，
    /// 所以先取 base 的根提交（`rev-list --max-parents=0`），再 `for-each-ref --contains=<根>…`（多个 `--contains`
    /// 是「含任一」）。整个仓库两条命令，代替逐个分支 `merge-base`。查不出来时为 `nil`（退回逐个 `merge-base`）。
    func refsSharingHistory(with base: String, in repository: URL) async -> Set<String>? {
        guard let roots = try? await runner.run(["rev-list", "--max-parents=0", base], in: repository, options: .readOnly)
            .stdoutString.split(whereSeparator: \.isNewline).map(String.init),
              !roots.isEmpty, roots.count <= GitCleanupScanner.rootLimit
        else { return nil }
        let arguments = ["for-each-ref"] + roots.map { "--contains=\($0)" } + ["--format=%(refname)", "refs/heads", "refs/remotes"]
        guard let output = try? await runner.run(arguments, in: repository, options: .readOnly) else { return nil }
        return Set(output.stdoutString.split(whereSeparator: \.isNewline).map(String.init))
    }

    /// 约定放工作树的目录里、不在 `worktree list` 里的子目录。只读文件系统，不跑 git。
    /// `inUsePaths` 已经是规范路径。
    static func orphanDirectories(
        root: URL, commonDirectory: String, registered: Set<String>, inUsePaths: [String], policy: GitCleanupPolicy
    ) -> [GitDirectoryCleanupItem] {
        let manager = FileManager.default
        let worktreesDirectory = canonicalPath(URL(fileURLWithPath: commonDirectory).appendingPathComponent("worktrees").path) + "/"
        var result: [GitDirectoryCleanupItem] = []
        for container in policy.orphanDirectoryContainers {
            let parent = root.appendingPathComponent(container, isDirectory: true)
            guard let children = try? manager.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey])
            else { continue }
            for child in children.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
                guard (try? child.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { continue }
                let path = canonicalPath(child.path)
                guard !registered.contains(path) else { continue }
                let entries = ((try? manager.contentsOfDirectory(atPath: child.path)) ?? []).filter { $0 != ".DS_Store" }.sorted()
                let kind = directoryKind(child, entries: entries, worktreesDirectory: worktreesDirectory)
                let (verdict, reasons) = GitCleanupClassifier.classify(directory: kind, inUse: isInUse(path, inUsePaths: inUsePaths))
                let modified = (try? child.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)?.timeIntervalSince1970 ?? 0
                result.append(GitDirectoryCleanupItem(
                    path: path, kind: kind, entryCount: entries.count, verdict: verdict, reasons: reasons,
                    token: GitCleanupToken.make([path, kind.rawValue, entries.joined(separator: "\u{0}"), String(modified)])
                ))
            }
        }
        return result
    }

    private static func directoryKind(_ directory: URL, entries: [String], worktreesDirectory: String) -> GitDirectoryCleanupItem.Kind {
        guard entries.contains(".git") else { return entries.isEmpty ? .empty : .leftover }
        let dotGit = directory.appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: dotGit.path, isDirectory: &isDirectory), !isDirectory.boolValue,
              let text = try? String(contentsOf: dotGit, encoding: .utf8),
              let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:")
        else { return .otherRepository }
        let raw = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        let target = SystemFiles.isAbsolute(raw) ? raw : directory.appendingPathComponent(raw).path
        return canonicalPath(target).hasPrefix(worktreesDirectory) ? .staleCheckout : .otherRepository
    }

    /// 一个提交相对 base 的落地情况（不跑 `for-each-ref`，给单个提交复核用）。
    public func commitLanding(of tip: String, base: String, in repository: URL) async throws -> GitCommitLanding {
        guard !tip.hasPrefix("-"), !base.hasPrefix("-") else { throw GitError.commandFailed(.invalidRevision(tip, base)) }
        let baseSHA = try await runner.run(["rev-parse", "--verify", "\(base)^{commit}"], in: repository, options: .readOnly).trimmedStdout
        let baseTree = try await runner.run(["rev-parse", "--verify", "\(baseSHA)^{tree}"], in: repository, options: .readOnly).trimmedStdout
        let context = CleanupContext(client: self, repository: repository, baseSHA: baseSHA, baseTree: baseTree, cache: nil)
        return await context.landing(of: tip, hint: CleanupContext.Hint())
    }

    /// 工作树里未提交的内容，以及它们是否已在 `base` 里。
    public func worktreeFiles(at worktree: URL, base: String) async throws -> GitWorktreeFiles {
        guard !base.hasPrefix("-") else { throw GitError.commandFailed(.invalidRevision(base)) }
        let baseSHA = try await runner.run(["rev-parse", "--verify", "\(base)^{commit}"], in: worktree, options: .readOnly).trimmedStdout
        let context = CleanupContext(client: self, repository: worktree, baseSHA: baseSHA, baseTree: "", cache: nil)
        return try await context.files(at: worktree).files
    }

    /// 一批提交的标题（`log --no-walk=unsorted --format=%H%x00%s`；`--no-show-signature` / `--no-color` 覆盖
    /// `log.showSignature`、`color.ui`），按 sha 索引。
    /// 清理报告给独有提交配上标题，让人 / agent 不用再逐个 `git show`。
    public func commitSubjects(_ shas: [String], in repository: URL) async throws -> [String: String] {
        let revisions = shas.filter { !$0.isEmpty && !$0.hasPrefix("-") }
        guard !revisions.isEmpty else { return [:] }
        var options = GitRunOptions.readOnly
        options.timeout = GitCleanupScanner.commandTimeout
        let output = try await runner.run(["log", "--no-walk=unsorted", "--format=%H%x00%s", "--no-show-signature", "--no-color", "--encoding=UTF-8"] + revisions + ["--"], in: repository, options: options)
        var subjects: [String: String] = [:]
        for line in output.stdoutString.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: "\0", maxSplits: 1, omittingEmptySubsequences: false)
            guard parts.count == 2 else { continue }
            subjects[String(parts[0])] = String(parts[1])
        }
        return subjects
    }

    static func hostingSignal(for branch: GitBranch, in policy: GitCleanupPolicy) -> GitCleanupHostingSignal? {
        if !branch.isRemote, let upstream = branch.upstream, let slash = upstream.firstIndex(of: "/"),
           let signal = policy.hosting[String(upstream[upstream.index(after: slash)...])] {
            return signal
        }
        return policy.hosting[branch.name]
    }

    /// 比较用的规范路径：最长的已存在前缀经 `realpath`（`/var` → `/private/var`），其余部分原样接上。
    /// 不用 `resolvingSymlinksInPath`：它对存在的路径去掉 `/private`、对不存在的原样返回，前后口径不一致，
    /// 而失效的工作树、调用方传来的子目录恰好可能不存在。
    public static func canonicalPath(_ path: String) -> String {
        var url = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        var missing: [String] = []
        while true {
            if case .path(let resolved) = SystemFiles.canonical(url.path) {
                var result = URL(fileURLWithPath: resolved, isDirectory: true)
                for component in missing.reversed() { result.appendPathComponent(component) }
                return result.path
            }
            let parent = url.deletingLastPathComponent()
            // 到根了：`/`，或 Windows 的盘符。
            guard url.path != "/", !url.path.isEmpty, parent.path.count < url.path.count else { return path }
            missing.append(url.lastPathComponent)
            url = parent
        }
    }

    /// `inUsePaths` 里有路径落在工作树目录里（或就是它）。
    static func isInUse(_ worktreePath: String, inUsePaths: [String]) -> Bool {
        let root = canonicalPath(worktreePath)
        return inUsePaths.contains { $0 == root || $0.hasPrefix(root.hasSuffix("/") ? root : root + "/") }
    }
}

// MARK: - 证据收集

/// 一次扫描内共用的 base 信息（不可变，可以在并行的子任务里共用）。
private struct CleanupContext: Sendable {
    /// 整仓库一次查出来的、关于某个提交的已知事实（`nil` = 不知道，自己查）。
    struct Hint: Sendable {
        /// 是 base 的祖先（`for-each-ref --merged`）。
        var merged: Bool?
        /// 和 base 有共同祖先（`for-each-ref --contains=<base 的根>`）。
        var related: Bool?
    }

    let client: GitClient
    let repository: URL
    let baseSHA: String
    let baseTree: String
    let cache: GitCleanupScanCache?

    private var runner: GitRunner { client.runner }

    private func readOnly(acceptedExitCodes: Set<Int32> = [0], input: Data? = nil, environment: [String: String] = [:]) -> GitRunOptions {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = acceptedExitCodes
        options.timeout = GitCleanupScanner.commandTimeout
        options.standardInput = input
        options.environment = environment
        return options
    }

    /// 要不要检查这个工作树的提交与未提交内容（主工作树、锁定、失效、正在用的不查）。
    static func inspects(_ worktree: GitWorktree, inUse: Bool) -> Bool {
        !worktree.isMain && !worktree.isLocked && !worktree.isPrunable && !inUse
    }

    /// 祖先 → 共同祖先 → cherry → merge-tree，查到能下结论就停。先看跨扫描的缓存（同一对 base / tip 的结论不会变；
    /// 判断不了的 `.unknown` 不缓存，下次重试）。
    func landing(of tip: String, hint: Hint) async -> GitCommitLanding {
        if let cached = cache?.landing(base: baseSHA, tip: tip) { return cached }
        let result = await computeLanding(of: tip, hint: hint)
        if result != .unknown, !Task.isCancelled { cache?.store(result, base: baseSHA, tip: tip) }
        return result
    }

    private func computeLanding(of tip: String, hint: Hint) async -> GitCommitLanding {
        do {
            let merged: Bool
            if let known = hint.merged {
                merged = known
            } else {
                merged = try await client.isAncestor(tip, of: baseSHA, in: repository)
            }
            if merged { return .mergedAncestor }

            let related: Bool
            if let known = hint.related {
                related = known
            } else {
                related = try await client.mergeBase(baseSHA, tip, in: repository) != nil
            }
            guard related else { return .orphan }

            let cherry = try await runner.run(["cherry", baseSHA, tip], in: repository, options: readOnly())
            let (unique, _) = GitCleanupScanner.parseCherry(cherry.stdoutString)
            if unique.isEmpty { return .patchEquivalent }

            let tree = try await runner.run(
                GitMergeTreeParser.arguments(ours: baseSHA, theirs: tip), in: repository, options: readOnly(acceptedExitCodes: [0, 1])
            )
            if tree.exitCode == 0,
               let first = tree.stdout.split(separator: 0, omittingEmptySubsequences: true).first,
               String(decoding: first, as: UTF8.self) == baseTree {
                return .contentInBase
            }
            return .unique(commits: Array(unique.prefix(GitCleanupScanner.uniqueCommitLimit)), count: unique.count)
        } catch {
            return .unknown
        }
    }

    /// 要判的提交 / 工作树（`cleanupScan` 的池子里的一项）。`files` 是 `worktreeInputs` 的下标。
    enum Job: Sendable {
        case files(Int)
        case landing(String)
    }

    enum Outcome: Sendable {
        case files(Int, (files: GitWorktreeFiles, status: Data)?)
        case landing(String, GitCommitLanding)
    }

    /// `landing` 是 HEAD 的落地情况、`inspection` 是 `files(at:)` 的结果（调用方已判好；只有 `inspects` 且有 HEAD 的
    /// 工作树才用得上，`inspection` 为 `nil` 是没读出来）。
    func worktreeItem(
        _ worktree: GitWorktree,
        branch: GitBranch?,
        landing headLanding: GitCommitLanding?,
        inspection: (files: GitWorktreeFiles, status: Data)?,
        inUse: Bool,
        baseRefs: Set<String>,
        policy: GitCleanupPolicy
    ) -> GitWorktreeCleanupItem {
        let hosting = branch.flatMap { GitClient.hostingSignal(for: $0, in: policy) }
        let protections = branch.map { GitCleanupClassifier.branchProtections($0, baseRefs: baseRefs, policy: policy, hosting: hosting) } ?? []
        var landing: GitCommitLanding?
        var files: GitWorktreeFiles?
        var statusData = Data()

        if Self.inspects(worktree, inUse: inUse), worktree.head != nil {
            landing = headLanding ?? .unknown
            if let inspection {
                files = inspection.files
                statusData = inspection.status
            }
        }
        let (verdict, reasons) = GitCleanupClassifier.classify(
            worktree: worktree, landing: landing, files: files, branchProtections: protections, hosting: hosting, inUse: inUse
        )
        return GitWorktreeCleanupItem(
            worktree: worktree,
            landing: landing,
            files: files,
            verdict: verdict,
            reasons: reasons,
            token: GitCleanupToken.make([baseSHA, worktree.path, worktree.head ?? ""], data: statusData)
        )
    }

    /// 工作树的未提交内容与落地情况；返回 status 原始输出（连同忽略项）给指纹用。
    /// 工作树里有被移出本机的文件（`GitCleanupScanner.hasEvictedFiles`）时不读内容，抛 `GitCleanupEvictedFilesError`。
    func files(at worktree: URL) async throws -> (files: GitWorktreeFiles, status: Data) {
        if GitCleanupScanner.mayHoldEvictedFiles(worktree) {
            let listing = try await runner.run(GitCleanupScanner.trackedFilesArguments, in: worktree, options: readOnly())
            if GitCleanupScanner.hasEvictedFiles(listing.stdout, in: worktree) { throw GitCleanupEvictedFilesError(path: worktree.path) }
        }
        // status 不列忽略项，忽略项另由 ls-files 列（两条一起跑），合起来与 `--ignored=traditional` 的结果一致。
        async let ignoredListing = runner.run(GitCleanupScanner.ignoredArguments, in: worktree, options: readOnly())
        let output = try await runner.run(GitCleanupScanner.statusArguments, in: worktree, options: readOnly())
        let status = try GitStatusParser.parse(output.stdout)
        var files = GitWorktreeFiles()
        var conflicted = false
        for entry in status.entries {
            switch entry.kind {
            case .ordinary, .renamed, .copied: files.trackedChanges.append(entry.path)
            case .unmerged: files.trackedChanges.append(entry.path); conflicted = true
            case .untracked: files.untracked.append(entry.path)
            case .ignored: files.ignored.append(entry.path)
            }
        }
        files.ignored = try await ignoredPaths(at: worktree, listing: ignoredListing.stdout, untracked: files.untracked)
        if !files.hasUncommittedChanges {
            files.landing = .clean
        } else if conflicted {
            files.landing = .unlanded
        } else {
            files.landing = await uncommittedLanding(at: worktree, files: files)
        }
        return (files, output.stdout + Data([0]) + Data(files.ignored.joined(separator: "\0").utf8))
    }

    /// 忽略项：`ls-files` 列出的（未跟踪目录之外的）+ 未跟踪目录里的（只在这些目录里跑 traditional 的 status），
    /// 按 git 的顺序。未跟踪目录太多时整个工作树跑一次 traditional 的 status。
    private func ignoredPaths(at worktree: URL, listing: Data, untracked: [String]) async throws -> [String] {
        var paths = listing.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        let directories = untracked.filter { $0.hasSuffix("/") }
        guard !directories.isEmpty else { return GitCleanupScanner.sortedLikeGit(paths) }
        let arguments: [String]
        if directories.count <= GitCleanupScanner.ignoredInsideLimit {
            arguments = GitCleanupScanner.ignoredInsideArguments(directories)
        } else {
            arguments = GitCleanupScanner.ignoredInsideArguments([])
            paths = []
        }
        let inside = try GitStatusParser.parse(try await runner.run(arguments, in: worktree, options: readOnly()).stdout)
        var seen = Set(paths)
        for entry in inside.entries where entry.kind == .ignored && seen.insert(entry.path).inserted {
            paths.append(entry.path)
        }
        return GitCleanupScanner.sortedLikeGit(paths)
    }

    private func uncommittedLanding(at worktree: URL, files: GitWorktreeFiles) async -> GitWorktreeFiles.Landing {
        do {
            if !files.trackedChanges.isEmpty {
                guard try await trackedChangesLanded(at: worktree) else { return .unlanded }
            }
            if !files.untracked.isEmpty {
                guard let landed = try await untrackedFilesLanded(at: worktree) else { return .unknown }
                guard landed else { return .unlanded }
            }
            return .landed
        } catch {
            return .unknown
        }
    }

    /// 把「HEAD → 工作区」的补丁在 base 的临时 index 上反向套用：能套上，说明改动后的内容已经在 base 里。
    private func trackedChangesLanded(at worktree: URL) async throws -> Bool {
        let patch = try await runner.run(GitCleanupScanner.uncommittedDiffArguments, in: worktree, options: readOnly()).stdout
        guard !patch.isEmpty else { return true }

        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ugit-cleanup-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let environment = ["GIT_INDEX_FILE": directory.appendingPathComponent("index").path]

        try await runner.run(["read-tree", baseSHA], in: worktree, options: readOnly(environment: environment))
        let check = try await runner.run(
            GitCleanupScanner.reverseApplyCheckArguments, in: worktree,
            options: readOnly(acceptedExitCodes: [0, 1], input: patch, environment: environment)
        )
        return check.exitCode == 0
    }

    /// 未跟踪文件逐个和 `base:路径` 比 blob id。`nil`：文件太多或路径无法经按行的 stdin 表达。
    private func untrackedFilesLanded(at worktree: URL) async throws -> Bool? {
        let listing = try await runner.run(GitCleanupScanner.untrackedFilesArguments, in: worktree, options: readOnly())
        let paths = listing.stdout.split(separator: 0, omittingEmptySubsequences: true).map { String(decoding: $0, as: UTF8.self) }
        guard paths.count <= GitCleanupScanner.untrackedFileLimit, !paths.contains(where: { $0.contains("\n") }) else { return nil }
        guard !paths.isEmpty else { return true }
        // 被移出本机的未跟踪文件：hash-object 一读就去下载，判断不了。
        guard !paths.contains(where: { GitCleanupScanner.isEvicted(worktree.appendingPathComponent($0).path) }) else { return nil }

        let hashes = try await runner.run(
            ["hash-object", "--stdin-paths"], in: worktree,
            options: readOnly(input: Data((paths.joined(separator: "\n") + "\n").utf8))
        ).stdoutString.split(whereSeparator: \.isNewline)
        let specs = paths.map { "\(baseSHA):\($0)" }.joined(separator: "\n") + "\n"
        let baseObjects = try await runner.run(
            ["cat-file", "--batch-check"], in: worktree, options: readOnly(input: Data(specs.utf8))
        ).stdoutString.split(whereSeparator: \.isNewline)
        guard hashes.count == paths.count, baseObjects.count == paths.count else { return nil }
        return zip(hashes, baseObjects).allSatisfy { hash, object in
            GitCleanupScanner.parseBatchCheckOID(object) == String(hash)
        }
    }
}
