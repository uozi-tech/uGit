import Foundation

// 给 ugit-core 的工作区改动：逐条照 tolo 原来的做法（sourcecontrol/workflow.go、checkout.go），参数由调用方按当前状态算好并核对过。

/// 一次改动。路径都相对仓库根目录，改名要把新旧两个都列出来。
public enum GitHostedChange: Sendable, Equatable {
    case stage(paths: [String]?)
    /// `hasHead` 为假是还没有提交的仓库，那时没有可以退回去的内容。
    case unstage(paths: [String]?, hasHead: Bool)
    /// 只暂存（或取消暂存）补丁里的几行。
    case applyToIndex(patch: String, reverse: Bool)
    /// 丢弃改动，找不回来。`added` 是暂存了但 HEAD 里没有的，和 `untracked` 一样从磁盘删掉；`tracked` 恢复成 HEAD 的内容。
    case discard(tracked: [String], added: [String], untracked: [String], head: String?)
    case stashPush(message: String?, paths: [String], includeUntracked: Bool)
    case stashPop(ref: String?)
    case stashApply(ref: String?)
    case stashDrop(ref: String)
    /// `remote` 为 `nil` 时取全部远端。
    case fetch(remote: String?)
    /// 都为 `nil` 时按上游拉取。
    case pull(remote: String?, branch: String?)
    case rebase(onto: String)
    case rebaseContinue
    case rebaseSkip
    case rebaseAbort
    /// 不跑 hook；会盖掉被忽略的文件时失败。
    case switchBranch(String)
    case createBranch(String, at: String)
    case detach(at: String)

    // 工作树和交付（tolo 的 worktree 包）。每条 git 命令各限时 `worktreeStepLimit`。
    /// 只更新 `origin/<branch>`。
    case fetchBase(branch: String)
    /// 把远端的一个引用取到本地的 `target`，不管是不是快进。
    case fetchReference(String, to: String, remote: String)
    case setUpstream(branch: String, upstream: String)
    case addWorktree(path: String, newBranch: String, at: String)
    case checkOutWorktree(path: String, branch: String)
    case removeWorktree(path: String, force: Bool)
    case pruneWorktrees
    case renameBranch(String, to: String)
    case markBranch(String, at: String)
    /// 不强制时，没合并的分支删不掉。
    case removeBranch(String, force: Bool)
    case deliver(GitWorktreeDelivery)
    /// 推送工作树的分支并设上游，跑 pre-push；限时由调用方管。
    case pushBranch(String, remote: String)
}

/// 把工作树的提交合进主目录当前的分支。
public struct GitWorktreeDelivery: Sendable, Equatable, Decodable {
    public enum Method: String, Sendable, Decodable {
        case fastForward = "fast-forward"
        case merge, squash, rebase
    }

    public var method: Method
    /// 要合进来的提交。
    public var head: String
    /// 主目录现在的提交，失败时回到这里。
    public var target: String
    public var message: String
    /// 工作树的位置，变基在那里做。
    public var worktree: String
}

/// 没有动仓库就拒绝了，`message` 直接给用户看。
public struct GitHostedChangeRefused: Error, Sendable, Equatable {
    public var message: String
}

extension GitClient {
    private static let plain = ["--literal-pathspecs", "-c", "color.ui=false", "-c", "core.quotepath=false"]
    private static let fromInput = ["--pathspec-from-file=-", "--pathspec-file-nul"]

    /// 返回 git 的输出。中途失败时停在那一步（冲突、变基到一半都留给用户处理），不自动回退。
    @discardableResult
    public func perform(_ change: GitHostedChange, in repository: URL) async throws -> String {
        func git(_ arguments: [String], paths: [String]? = nil) async throws -> String {
            try await combinedOutput(Self.plain + arguments + (paths == nil ? [] : Self.fromInput), input: paths.map(Self.pathspecs), in: repository)
        }
        func reference(_ ref: String?) -> [String] { ref.map { [$0] } ?? [] }
        switch change {
        case .stage(let paths):
            return try await git(["add", "--all"], paths: paths)
        case .unstage(let paths, hasHead: true):
            // reset 的提交要写在选项后面。
            return try await combinedOutput(Self.plain + ["reset", "--quiet"] + (paths == nil ? [] : Self.fromInput) + ["HEAD"],
                                            input: paths.map(Self.pathspecs), in: repository)
        case .unstage(let paths, hasHead: false):
            return try await paths == nil ? git(["rm", "--cached", "-r", "--quiet", "."]) : git(["rm", "--cached", "--quiet"], paths: paths)
        case .applyToIndex(let patch, let reverse):
            return try await combinedOutput(
                ["--literal-pathspecs", "apply", "--cached"] + (reverse ? ["--reverse"] : []) + ["--unidiff-zero", "--whitespace=nowarn", "-"],
                input: Data(patch.utf8), in: repository
            )
        case .discard(let tracked, let added, let untracked, let head):
            try await discard(tracked: tracked, added: added, untracked: untracked, head: head, in: repository)
            return ""
        case .stashPush(let message, let paths, let includeUntracked):
            // 这里不能带 --literal-pathspecs：git 里面清理未跟踪文件的那一步会因此漏掉它们。
            return try await combinedOutput(
                Array(Self.plain.dropFirst()) + ["stash", "push"] + (includeUntracked ? ["--include-untracked"] : [])
                    + (message.map { ["-m", $0] } ?? []) + (paths.isEmpty ? [] : Self.fromInput),
                input: paths.isEmpty ? nil : Self.pathspecs(paths), in: repository
            )
        case .stashPop(let ref): return try await git(["stash", "pop"] + reference(ref))
        case .stashApply(let ref): return try await git(["stash", "apply"] + reference(ref))
        case .stashDrop(let ref): return try await git(["stash", "drop", ref])
        case .fetch(let remote): return try await git(["fetch"] + (remote.map { ["--prune", "--", $0] } ?? ["--all", "--prune"]))
        case .pull(let remote, let branch):
            return try await git(["pull", "--no-edit"] + (remote.map { ["--", $0] } ?? []) + reference(branch))
        case .rebase(let target):
            let commit = try await runner.run(["rev-parse", "--verify", "--quiet", "\(target)^{commit}"], in: repository,
                                              options: GitRunOptions(optionalLocks: false, acceptedExitCodes: Set(0...255)))
            guard commit.exitCode == 0 else { throw GitHostedChangeRefused(message: "Target branch not found: \(target)") }
            return try await git(["rebase", "--", target])
        // 继续时不打开编辑器，沿用原来的提交说明。
        case .rebaseContinue: return try await git(["-c", "core.editor=true", "rebase", "--continue"])
        case .rebaseSkip: return try await git(["rebase", "--skip"])
        case .rebaseAbort: return try await git(["rebase", "--abort"])
        case .switchBranch(let name): return try await git(Self.switchArguments + ["--", name])
        case .createBranch(let name, let commit): return try await git(Self.switchArguments + ["-c", name, commit])
        case .detach(let commit): return try await git(Self.switchArguments + ["--detach", commit])
        case .fetchBase(let branch):
            return try await step(Self.noHooks + ["fetch", "origin", "+refs/heads/\(branch):refs/remotes/origin/\(branch)"], in: repository)
        case .fetchReference(let ref, let target, let remote):
            return try await step(Self.noHooks + ["fetch", "--", remote, "+\(ref):\(target)"], in: repository)
        case .setUpstream(let branch, let upstream):
            return try await step(["branch", "--set-upstream-to=\(upstream)", "--", branch], in: repository)
        case .addWorktree(let path, let branch, let commit):
            return try await step(Self.noHooks + ["worktree", "add", "-b", branch, "--", path, commit], in: repository)
        case .checkOutWorktree(let path, let branch):
            return try await step(Self.noHooks + ["worktree", "add", "--", path, branch], in: repository)
        case .removeWorktree(let path, let force):
            return try await step(Self.noHooks + ["worktree", "remove"] + (force ? ["--force"] : []) + ["--", path], in: repository)
        case .pruneWorktrees: return try await step(Self.noHooks + ["worktree", "prune"], in: repository)
        case .renameBranch(let name, let new): return try await step(["branch", "-m", "--", name, new], in: repository)
        case .markBranch(let name, let commit): return try await step(["branch", "--", name, commit], in: repository)
        case .removeBranch(let name, let force): return try await step(["branch", force ? "-D" : "-d", "--", name], in: repository)
        case .pushBranch(let branch, let remote): return try await combinedOutput(["push", "-u", remote, branch], in: repository)
        case .deliver(let delivery):
            try await deliver(delivery, in: repository)
            return ""
        }
    }

    static let worktreeStepLimit = Duration.seconds(30)

    @discardableResult
    private func step(_ arguments: [String], in directory: URL) async throws -> String {
        try await combinedOutput(arguments, timeout: Self.worktreeStepLimit, in: directory)
    }

    /// 合并失败（冲突、超时）时主目录回到合并之前；调用方已经确认过那里没有未提交的改动。
    private func deliver(_ delivery: GitWorktreeDelivery, in repository: URL) async throws {
        func identity(in directory: URL) async -> [String] {
            var arguments: [String] = []
            for (key, fallback) in [("user.name", "Tolo"), ("user.email", "tolo@localhost")] {
                let value = try? await step(["config", "--get", key], in: directory)
                if (value ?? "").allSatisfy(\.isWhitespace) { arguments += ["-c", "\(key)=\(fallback)"] }
            }
            return arguments + Self.noHooks + ["-c", "commit.gpgsign=false"]
        }
        func fastForward(_ commit: String) async throws { try await step(Self.noHooks + ["merge", "--ff-only", "--", commit], in: repository) }
        func orRollBack(_ work: () async throws -> Void) async throws {
            do {
                try await work()
            } catch {
                // 另起任务：被取消时回退也要做完。
                await Task {
                    _ = try? await step(Self.noHooks + ["merge", "--abort"], in: repository)
                    _ = try? await step(Self.noHooks + ["reset", "--hard", delivery.target], in: repository)
                    _ = try? await step(["clean", "-fd"], in: repository)
                }.value
                throw error
            }
        }
        switch delivery.method {
        case .fastForward: try await fastForward(delivery.head)
        case .merge:
            let options = await identity(in: repository)
            try await orRollBack { try await step(options + ["merge", "--no-ff", "-m", delivery.message, "--", delivery.head], in: repository) }
        case .squash:
            // --squash 不提交，但没有身份时 git 连这一步也不肯做。
            let options = await identity(in: repository)
            try await orRollBack {
                try await step(options + ["merge", "--squash", "--", delivery.head], in: repository)
                try await step(options + ["commit", "-m", delivery.message], in: repository)
            }
        case .rebase:
            let worktree = URL(fileURLWithPath: delivery.worktree, isDirectory: true)
            do {
                try await step(await identity(in: worktree) + ["rebase", delivery.target], in: worktree)
            } catch {
                await Task {
                    _ = try? await step(Self.noHooks + ["rebase", "--abort"], in: worktree)
                    _ = try? await step(Self.noHooks + ["reset", "--hard", delivery.head], in: worktree)
                }.value
                throw error
            }
            try await fastForward(try await step(["rev-parse", "--verify", "HEAD^{commit}"], in: worktree).trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    private static let switchArguments = noHooks + ["switch", "--no-guess", "--no-overwrite-ignore"]

    static func pathspecs(_ paths: [String]) -> Data { Data(paths.map { $0 + "\0" }.joined().utf8) }

    private func discard(tracked: [String], added: [String], untracked: [String], head: String?, in repository: URL) async throws {
        // 先核对全部路径再动手：有一个越界就什么都不做。
        for path in tracked + added + untracked { _ = try Self.containedURL(path, in: repository) }
        if !added.isEmpty { try await perform(.unstage(paths: added, hasHead: head != nil), in: repository) }
        if !tracked.isEmpty {
            try await combinedOutput(Self.plain + ["checkout"] + Self.fromInput + (head.map { [$0] } ?? []), input: Self.pathspecs(tracked), in: repository)
        }
        for path in untracked + added { try Self.removeItem(path, in: repository) }
    }

    /// 仓库里的一个位置。路径往外走、或者上级目录是指到仓库外的符号链接时抛错。
    static func containedURL(_ path: String, in repository: URL) throws -> URL {
        let parts = path.split(separator: "/").filter { $0 != "." }
        #if os(Windows)
        // `\\` 也是分隔符，`:` 会换到别的盘或文件流；git 自己给的路径里都没有。
        let hasOtherSeparators = path.contains { $0 == "\\" || $0 == ":" }
        #else
        let hasOtherSeparators = false
        #endif
        guard !SystemFiles.isAbsolute(path), !hasOtherSeparators, !parts.isEmpty, !parts.contains("..") else {
            throw GitHostedChangeRefused(message: "Changed path is outside the repository: \(path)")
        }
        let url = repository.appendingPathComponent(parts.joined(separator: "/"))
        switch SystemFiles.canonical(url.deletingLastPathComponent().path) {
        case .missing: return url
        case .unknown: throw GitHostedChangeRefused(message: "Changed path cannot be checked: \(path)")
        case .path(let parent):
            guard case .path(let root) = SystemFiles.canonical(repository.path),
                  parent == root || parent.hasPrefix(root.hasSuffix("/") ? root : root + "/") else {
                throw GitHostedChangeRefused(message: "Changed path parent escapes the repository: \(path)")
            }
            return url
        }
    }

    /// 删文件或整个目录；符号链接只删链接本身，不在了不算错。删之前再核对一次位置。
    static func removeItem(_ path: String, in repository: URL) throws {
        let url = try containedURL(path, in: repository)
        guard (try? FileManager.default.attributesOfItem(atPath: url.path)) != nil else { return }
        try FileManager.default.removeItem(at: url)
    }
}

extension GitHostedChange: Decodable {
    private enum Keys: String, CodingKey {
        case path, commit, force, delivery
        case operation, paths, patch, tracked, added, untracked, head, message, includeUntracked, ref, remote, branch, target
    }

    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: Keys.self)
        func text(_ key: Keys) throws -> String? { try values.decodeIfPresent(String.self, forKey: key).flatMap { $0.isEmpty ? nil : $0 } }
        func required(_ key: Keys) throws -> String {
            guard let value = try text(key) else { throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "missing") }
            return value
        }
        func list(_ key: Keys) throws -> [String]? {
            guard let paths = try values.decodeIfPresent([String].self, forKey: key) else { return nil }
            guard paths.allSatisfy({ !$0.isEmpty && !$0.contains("\0") }) else {
                throw DecodingError.dataCorruptedError(forKey: key, in: values, debugDescription: "invalid path")
            }
            return paths
        }
        /// 空列表和「全部」差得太远，不猜。
        func pathsOrAll() throws -> [String]? {
            let paths = try list(.paths)
            guard paths?.isEmpty != true else { throw DecodingError.dataCorruptedError(forKey: .paths, in: values, debugDescription: "empty") }
            return paths
        }
        self = switch try values.decode(String.self, forKey: .operation) {
        case "stage": .stage(paths: try pathsOrAll())
        case "unstage": .unstage(paths: try pathsOrAll(), hasHead: try text(.head) != nil)
        case "stage-patch": .applyToIndex(patch: try required(.patch), reverse: false)
        case "unstage-patch": .applyToIndex(patch: try required(.patch), reverse: true)
        case "discard": .discard(tracked: try list(.tracked) ?? [], added: try list(.added) ?? [], untracked: try list(.untracked) ?? [], head: try text(.head))
        case "stash-push": .stashPush(message: try text(.message), paths: try pathsOrAll() ?? [], includeUntracked: try values.decodeIfPresent(Bool.self, forKey: .includeUntracked) ?? false)
        case "stash-pop": .stashPop(ref: try text(.ref))
        case "stash-apply": .stashApply(ref: try text(.ref))
        case "stash-drop": .stashDrop(ref: try required(.ref))
        case "fetch": .fetch(remote: try text(.remote))
        case "pull": .pull(remote: try text(.remote), branch: try text(.branch))
        case "rebase": .rebase(onto: try required(.target))
        case "rebase-continue": .rebaseContinue
        case "rebase-skip": .rebaseSkip
        case "rebase-abort": .rebaseAbort
        case "switch": .switchBranch(try required(.branch))
        case "create-branch": .createBranch(try required(.branch), at: try required(.head))
        case "detach": .detach(at: try required(.head))
        case "fetch-base": .fetchBase(branch: try required(.branch))
        case "fetch-ref": .fetchReference(try required(.ref), to: try required(.target), remote: try required(.remote))
        case "set-upstream": .setUpstream(branch: try required(.branch), upstream: try required(.target))
        case "worktree-create": .addWorktree(path: try required(.path), newBranch: try required(.branch), at: try required(.commit))
        case "worktree-add": .checkOutWorktree(path: try required(.path), branch: try required(.branch))
        case "worktree-remove": .removeWorktree(path: try required(.path), force: try values.decodeIfPresent(Bool.self, forKey: .force) ?? false)
        case "worktree-prune": .pruneWorktrees
        case "branch-rename": .renameBranch(try required(.branch), to: try required(.target))
        case "branch-mark": .markBranch(try required(.branch), at: try required(.commit))
        case "branch-remove": .removeBranch(try required(.branch), force: try values.decodeIfPresent(Bool.self, forKey: .force) ?? false)
        case "push-branch": .pushBranch(try required(.branch), remote: try required(.remote))
        case "deliver": .deliver(try values.decode(GitWorktreeDelivery.self, forKey: .delivery))
        default: throw DecodingError.dataCorruptedError(forKey: .operation, in: values, debugDescription: "unknown operation")
        }
    }
}
