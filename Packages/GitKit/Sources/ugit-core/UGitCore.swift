import Foundation
import GitKit
import HostingKit

// uGit 内核的命令行外壳：给不能直接链接 Swift 的程序（tolo 的 Go 连接器）用。
// 一次调用一条命令，标准输出是一个 JSON 对象；失败时 `ok` 为 false、退出码 1。会改仓库的是 `delete-branch`、`restore-branch`、`commit`、`push`。
// git 用 `PATH` 里的那个。单次运行时和本进程同组：调用方超时终止这一组时，git 不会留下来继续跑。

struct Failure: Error, Encodable {
    var code: String
    var message: String
    var candidates: [String]?
}

struct Envelope<Payload: Encodable>: Encodable {
    var ok: Bool
    var `protocol` = 1
    var result: Payload?
    var error: Failure?
}

struct Arguments {
    private(set) var values: [String: [String]] = [:]

    init(_ raw: ArraySlice<String>, allowed: Set<String>) throws {
        var iterator = raw.makeIterator()
        while let flag = iterator.next() {
            guard allowed.contains(flag), let value = iterator.next() else {
                throw Failure(code: "invalid_arguments", message: "Unknown or incomplete option: \(flag)")
            }
            values[flag, default: []].append(value)
        }
    }

    func one(_ flag: String) -> String? { values[flag]?.last }

    func required(_ flag: String) throws -> String {
        // 换行会在 `update-ref --stdin` 里变成另一条命令。
        guard let value = one(flag), !value.isEmpty, !value.contains(where: \.isNewline) else {
            throw Failure(code: "invalid_arguments", message: "Missing \(flag)")
        }
        return value
    }

    func directory(_ flag: String) throws -> URL {
        URL(fileURLWithPath: try required(flag), isDirectory: true)
    }
}

func emit(_ value: some Encodable) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    encoder.dateEncodingStrategy = .iso8601
    var data = try encoder.encode(value)
    if let context = Server.context { data = Data("{\"id\":\(context.id),\"reply\":".utf8) + data + Data("}".utf8) }
    data.append(0x0A)
    Server.write(data)
}

func describe(_ error: any Error) -> Failure {
    if let failure = error as? Failure { return failure }
    if case .outputTooLarge? = error as? GitError {
        return Failure(code: "output_too_large", message: "Output exceeds 4 MiB; narrow the change scope")
    }
    if error is CancellationError {
        return Failure(code: "cancelled", message: "Cancelled")
    }
    if error is GitCleanupStale {
        return Failure(code: "stale", message: "The branch changed after it was checked; refresh and confirm again")
    }
    if let missing = error as? PullRequestMissing {
        return Failure(code: "pull_request_missing", message: missing.message)
    }
    if let failure = error as? PullRequestFailure {
        return Failure(code: "pull_request_failed", message: failure.message)
    }
    if let refused = error as? GitCleanupRefused {
        return Failure(code: "refused", message: "This branch must be kept: \(refused.reasons.map(\.rawValue).joined(separator: ", "))")
    }
    if error is GitUnsupportedFileName {
        return Failure(code: "unsupported_file_name", message: "A file name is not valid UTF-8")
    }
    if let large = error as? GitCheckpointTooLarge {
        return Failure(code: "checkpoint_too_large", message: "\(large.bytes)")
    }
    if let refused = error as? GitHostedChangeRefused {
        return Failure(code: "change_refused", message: refused.message)
    }
    if let refresh = error as? GitIndexRefreshFailed {
        return Failure(code: "index_refresh_failed", message: describe(refresh.underlying).message)
    }
    if case .commandFailed(let failure)? = error as? GitError {
        return Failure(code: "git_failed", message: "git：\(failure.stderr.trimmingCharacters(in: .whitespacesAndNewlines)) (exit status \(failure.exitCode))")
    }
    return Failure(code: "git_failed", message: String(describing: error))
}

@main
enum UGitCore {
    static func main() async {
        let arguments = Array(CommandLine.arguments.dropFirst())
        if arguments.first == "serve" {
            await Server.run { _ = await respond(to: $0, ownProcessGroup: true) }
        } else if await !respond(to: arguments, ownProcessGroup: false) {
            exit(1)
        }
    }

    /// 做一件事并写出结果，返回是否成功。常驻时每个 git 自成一组，取消一个不影响别的。
    static func respond(to arguments: [String], ownProcessGroup: Bool) async -> Bool {
        do {
            let raw = arguments[...]
            var runner = GitRunner(executableURL: GitRunner.executableURL(searching: GitRunner.searchPath))
            runner.usesOwnProcessGroup = ownProcessGroup
            let client = GitClient(runner: runner)
            // 提交和推送的输出直接给用户看，也会传给 hook：语言跟随用户，不像别的命令固定成英文。空字符串等于没设。
            let inherited = ProcessInfo.processInfo.environment
            for name in ["LC_ALL", "LANG", "LANGUAGE"] { runner.environment[name] = inherited[name] ?? "" }
            // 调用方原来一直带着它，hook 和 git 自己起的子命令都看得到。
            runner.environment["GIT_OPTIONAL_LOCKS"] = "0"
            let writer = GitClient(runner: runner)
            switch raw.first {
            case "version":
                try emit(Envelope(ok: true, result: ["git": try await client.version()]))
            case "panel-state":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo"])
                try emit(Envelope(ok: true, result: try await PanelReport.read(client: client, directory: arguments.directory("--repo"))))
            case "file-diff":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo", "--path", "--section", "--context"])
                guard let path = arguments.one("--path"), let section = GitWorkingTreeDiffSection(rawValue: arguments.one("--section") ?? "") else {
                    throw Failure(code: "invalid_arguments", message: "file-diff needs --path and a valid --section")
                }
                let patch = try await client.workingTreePatch(
                    of: path, section: section, fullContext: arguments.one("--context") == "full",
                    outputLimit: FileDiffReport.byteLimit, at: arguments.directory("--repo")
                )
                try emit(Envelope(ok: true, result: FileDiffReport(found: patch != nil, patch: patch?.patch, fullContext: patch?.isFullContext ?? false)))
            case "cleanup-scan":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo", "--base", "--in-use"])
                let report = try await CleanupReport.scan(
                    client: client, repository: arguments.directory("--repo"),
                    base: arguments.one("--base"), inUse: arguments.values["--in-use"] ?? []
                )
                try emit(Envelope(ok: true, result: report))
            case "delete-branch":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo", "--branch", "--token", "--base", "--in-use"])
                let repository = try arguments.directory("--repo")
                let (branch, token, base) = (try arguments.required("--branch"), try arguments.required("--token"), try arguments.required("--base"))
                let (policy, _) = try await CleanupReport.policy(
                    client: client, repository: repository, base: base, inUse: arguments.values["--in-use"] ?? []
                )
                let sha = try await client.removeBranch(
                    branch, token: token, policy: policy, backupRef: { CleanupReport.backupRef(branch, $0) }, in: repository
                )
                try emit(Envelope(ok: true, result: BranchChange(branch: branch, sha: sha)))
            case "restore-branch":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo", "--branch", "--sha"])
                let (branch, sha) = (try arguments.required("--branch"), try arguments.required("--sha"))
                try await client.restoreRemovedBranch(
                    branch, at: sha, backupRef: CleanupReport.backupRef(branch, sha), in: arguments.directory("--repo")
                )
                try emit(Envelope(ok: true, result: BranchChange(branch: branch, sha: sha)))
            case "commit":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo"])
                let input = try readInput(CommitInput.self)
                let output = try await writer.commitWithoutHooks(message: input.message, paths: input.paths, head: input.head, in: arguments.directory("--repo"))
                try emit(Envelope(ok: true, result: WriteOutput(output: output)))
            case "push":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo", "--remote", "--branch", "--force-with-lease"])
                let output = try await writer.pushSettingUpstream(
                    remote: arguments.required("--remote"), branch: arguments.required("--branch"),
                    forceWithLease: arguments.one("--force-with-lease") == "true", in: arguments.directory("--repo")
                )
                try emit(Envelope(ok: true, result: WriteOutput(output: output)))
            case "change":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo"])
                let output = try await writer.perform(try readInput(GitHostedChange.self), in: arguments.directory("--repo"))
                try emit(Envelope(ok: true, result: WriteOutput(output: output)))
            case "checkpoint":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo"])
                try await CheckpointInput.run(client: writer, in: arguments.directory("--repo"))
            case "read":
                let arguments = try Arguments(raw.dropFirst(), allowed: ["--repo"])
                try await ReadInput.run(client: client, in: arguments.directory("--repo"))
            case "pull-request":
                try await PullRequestSession.run()
            default:
                throw Failure(code: "unknown_command", message: "Usage: ugit-core version | panel-state | file-diff | cleanup-scan | delete-branch | restore-branch | commit | push | change | checkpoint | read | pull-request")
            }
        } catch {
            try? emit(Envelope<String>(ok: false, error: describe(error)))
            return false
        }
        return true
    }
}
