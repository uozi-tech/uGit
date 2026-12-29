import Foundation

/// 本地 git config 编辑器（`<公共 git 目录>/config`）的文件操作。
///
/// 写入流程照搬 Electron 版并做成原子的：
/// 1. 新文本写到目标文件**同目录**下的临时文件；
/// 2. `git config --file <临时文件> --list` 校验，git 解析失败就抛 `GitConfigSaveError.invalid`，原文件不动；
/// 3. 确认磁盘上的原文件和打开编辑器时读到的一样（否则 `.modifiedExternally`，不覆盖别人的改动）；
/// 4. 把临时文件的权限对齐原文件，`rename(2)` 覆盖——同一目录内的 rename 是原子的，不会留下写了一半的配置。
extension GitClient {
    /// 仓库的本地配置文件。linked worktree 的 git 目录（`.git/worktrees/<名字>`）里没有 `config`，
    /// 本地配置在公共 git 目录里，所以一律取 `commonDirectory`。
    public static func localConfigURL(for layout: GitRepositoryLayout) -> URL {
        layout.commonDirectory.appendingPathComponent("config", isDirectory: false)
    }

    /// 读本地配置文件。文件不存在时返回空串（新建仓库前后极少见，按空文件处理）。
    public func readConfigFile(_ file: URL) throws -> Data {
        do {
            return try Data(contentsOf: file)
        } catch CocoaError.fileReadNoSuchFile {
            return Data()
        }
    }

    /// 用 git 解析一份配置文本：合法时返回全部项，不合法时抛 `GitConfigSaveError.invalid`。
    ///
    /// - Parameter directory: 临时文件放在这里（相对路径的 `include.path` 按它解析，和目标文件一致）。
    public func parseConfig(_ text: String, near directory: URL) async throws -> [GitConfigEntry] {
        try await withTemporaryConfig(text, in: directory, displayName: "config") { temporary in
            try await listConfig(file: temporary, displayName: "config")
        }
    }

    /// 校验通过后原子覆盖 `file`。
    ///
    /// - Parameter original: 打开编辑器时读到的内容；磁盘上的文件和它不一样时不写（`.modifiedExternally`）。
    ///   传 `nil` 表示不检查。
    public func saveConfigFile(_ text: String, to file: URL, expecting original: Data?) async throws {
        // 配置文件是符号链接（dotfiles 管理）时，改的是它指向的文件，链接本身保持不变。
        let target = file.resolvingSymlinksInPath()
        let directory = target.deletingLastPathComponent()
        let temporary = Self.temporaryConfigURL(in: directory)
        try Data(text.utf8).write(to: temporary)
        do {
            _ = try await listConfig(file: temporary, displayName: file.lastPathComponent)
            if let original, try readConfigFile(target) != original {
                throw GitConfigSaveError.modifiedExternally
            }
            if let permissions = (try? FileManager.default.attributesOfItem(atPath: target.path))?[.posixPermissions] {
                try FileManager.default.setAttributes([.posixPermissions: permissions], ofItemAtPath: temporary.path)
            }
            if let reason = SystemFiles.replace(target, with: temporary) {
                throw CocoaError(.fileWriteUnknown, userInfo: [NSFilePathErrorKey: target.path, NSLocalizedFailureReasonErrorKey: reason])
            }
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    /// 让 git 在一份配置文本上做修改（表单视图），返回改后的文本。原文本不合法时抛 `.invalid`。
    public func editConfig(_ text: String, edits: [GitConfigEdit], near directory: URL) async throws -> String {
        try await withTemporaryConfig(text, in: directory, displayName: "config") { temporary in
            _ = try await listConfig(file: temporary, displayName: "config")
            for edit in edits {
                var options = GitRunOptions(optionalLocks: false, acceptedExitCodes: edit.acceptedExitCodes)
                if case .removeSection = edit { options.acceptedExitCodes.insert(128) }
                let output = try await runner.run(["config", "--file", temporary.path] + edit.arguments, options: options)
                if case .removeSection = edit, output.exitCode == 128,
                   !output.stderrString.lowercased().contains("no such section") {
                    throw GitConfigSaveError.invalid(message: Self.scrub(output.stderrString, temporary: temporary, displayName: "config"))
                }
            }
            return String(decoding: try Data(contentsOf: temporary), as: UTF8.self)
        }
    }

    private func listConfig(file: URL, displayName: String) async throws -> [GitConfigEntry] {
        do {
            let output = try await runner.run(GitConfigListParser.arguments(file: file), options: .readOnly)
            return GitConfigListParser.parse(output.stdout)
        } catch let error as GitError {
            guard case .commandFailed(let failure) = error else { throw error }
            throw GitConfigSaveError.invalid(message: Self.scrub(failure.stderr, temporary: file, displayName: displayName))
        }
    }

    private func withTemporaryConfig<T>(_ text: String, in directory: URL, displayName: String, _ body: (URL) async throws -> T) async throws -> T {
        let temporary = Self.temporaryConfigURL(in: directory)
        try Data(text.utf8).write(to: temporary)
        defer { try? FileManager.default.removeItem(at: temporary) }
        return try await body(temporary)
    }

    /// 临时文件名以 `config.ugit-` 开头：万一残留，一眼能看出是谁留下的。
    static func temporaryConfigURL(in directory: URL) -> URL {
        directory.appendingPathComponent("config.ugit-\(UUID().uuidString).tmp", isDirectory: false)
    }

    /// git 报错里的临时文件路径换成目标文件名（「bad config line 3 in file config」）。
    static func scrub(_ message: String, temporary: URL, displayName: String) -> String {
        message
            .replacingOccurrences(of: temporary.path, with: displayName)
            .replacingOccurrences(of: temporary.resolvingSymlinksInPath().path, with: displayName)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
