import Foundation

/// Git LFS 指针文件（仓库里存的是它，真正的内容在 LFS 服务器上）：
///
/// ```
/// version https://git-lfs.github.com/spec/v1
/// oid sha256:4d7a2146…
/// size 12345
/// ```
public struct GitLFSPointer: Sendable, Equatable {
    /// `sha256:` 之后的十六进制摘要。
    public var oid: String
    public var size: Int64

    public init(oid: String, size: Int64) {
        self.oid = oid
        self.size = size
    }

    /// 指针文件很小（规范上限 1024 字节），只认 `version` 开头、带 `oid sha256:` 与 `size` 的文本。
    public static func parse(_ text: String) -> GitLFSPointer? {
        guard text.utf8.count <= 1024 else { return nil }
        let lines = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        guard let first = lines.first, first.hasPrefix("version https://git-lfs.github.com/spec/") || first == "version https://hawser.github.com/spec/v1" else {
            return nil
        }
        var oid: String?
        var size: Int64?
        for line in lines.dropFirst() {
            if line.hasPrefix("oid sha256:") {
                oid = String(line.dropFirst("oid sha256:".count))
            } else if line.hasPrefix("size ") {
                size = Int64(line.dropFirst("size ".count))
            }
        }
        guard let oid, !oid.isEmpty, oid.allSatisfy(\.isHexDigit), let size else { return nil }
        return GitLFSPointer(oid: oid, size: size)
    }

    /// 文件 diff 两侧都是（或一侧为空、另一侧是）指针时，返回两侧的指针；否则 `nil`（普通文本）。
    ///
    /// 指针只有三四行，默认 3 行上下文下整份内容都在 hunk 里，可以从 hunk 拼回两侧的全文。
    public static func change(in file: GitFileDiff) -> (old: GitLFSPointer?, new: GitLFSPointer?)? {
        guard !file.isBinary, !file.hunks.isEmpty else { return nil }
        var oldText = ""
        var newText = ""
        for line in file.hunks.flatMap(\.lines) {
            switch line.kind {
            case .context:
                oldText += line.text + "\n"
                newText += line.text + "\n"
            case .removed:
                oldText += line.text + "\n"
            case .added:
                newText += line.text + "\n"
            }
        }
        let old = oldText.isEmpty ? nil : parse(oldText)
        let new = newText.isEmpty ? nil : parse(newText)
        // 有内容的一侧必须都是指针（一侧指针一侧普通文本＝刚迁到 / 迁出 LFS，按文本显示）。
        guard (oldText.isEmpty || old != nil), (newText.isEmpty || new != nil), old != nil || new != nil else { return nil }
        return (old, new)
    }
}

/// `.gitattributes` 里交给 LFS 的模式（`filter=lfs`）。
public enum GitLFSAttributes {
    /// 只看仓库根的 `.gitattributes`，按行取 `filter=lfs` 的模式（注释、宏和取消属性的 `-filter` 不算）。
    public static func trackedPatterns(_ contents: String) -> [String] {
        contents.split(whereSeparator: \.isNewline).compactMap { raw in
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { return nil }
            let parts = line.split(whereSeparator: { $0 == " " || $0 == "\t" })
            guard let pattern = parts.first, parts.dropFirst().contains("filter=lfs") else { return nil }
            return String(pattern)
        }
    }
}

/// `GIT_LFS_PROGRESS` 文件里的一行：`<direction> <当前文件>/<文件总数> <已传>/<该文件大小> <文件名>`。
///
/// git-lfs 只在 stderr 是终端时打印进度条；我们跑的 git 没有终端，所以让它把进度写进一个文件，边跑边读
/// （同 GitHub Desktop `lfs.ts`）。
public struct GitLFSProgressLine: Sendable, Equatable {
    public enum Direction: String, Sendable {
        case download, upload, checkout
    }

    public var direction: Direction
    public var file: Int
    public var totalFiles: Int
    public var bytes: Int64
    public var totalBytes: Int64
    public var name: String

    public static func parse(_ line: String) -> GitLFSProgressLine? {
        let parts = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
        guard parts.count >= 3, let direction = Direction(rawValue: String(parts[0])) else { return nil }
        let files = parts[1].split(separator: "/")
        let bytes = parts[2].split(separator: "/")
        guard files.count == 2, bytes.count == 2,
              let file = Int(files[0]), let totalFiles = Int(files[1]),
              let done = Int64(bytes[0]), let total = Int64(bytes[1]) else { return nil }
        return GitLFSProgressLine(direction: direction, file: file, totalFiles: totalFiles, bytes: done, totalBytes: total,
                                  name: parts.count > 3 ? String(parts[3]) : "")
    }

    /// 转成状态栏用的进度：阶段名照 git-lfs 自己的说法（英文原文，App 里翻译），完成度按文件数。
    public var progress: GitProgress {
        let phase = switch direction {
        case .download: "Downloading LFS objects"
        case .upload: "Uploading LFS objects"
        case .checkout: "Checking out LFS objects"
        }
        let fileFraction = totalBytes > 0 ? Double(bytes) / Double(totalBytes) : 1
        let fraction = totalFiles > 0 ? min(1, (Double(max(file - 1, 0)) + fileFraction) / Double(totalFiles)) : 0
        let line = GitProgressLine(phase: phase, isRemote: false, percent: Int(fraction * 100), completed: file, total: totalFiles, detail: name)
        return GitProgress(line: line, fraction: fraction)
    }
}

extension GitClient {
    /// 切到本地分支，并经网络入口跑（`GitNetworkOptions`：askpass 凭据 + LFS 进度）。仓库用了 LFS 时，检出会经
    /// smudge 过滤器下载大文件，可能要很久、也要凭据；没用 LFS 时用普通的 `switchBranch`。
    public func switchBranch(_ name: String, network options: GitNetworkOptions, in repository: URL) async throws {
        try await runNetwork(["switch", "--quiet", "--no-guess", name], in: repository, kind: .clone, options: options)
    }

    /// 本机的 git 能不能跑 `git lfs`（装了 git-lfs 且在 PATH 上）。
    public func isLFSInstalled() async -> Bool {
        let output = try? await runner.run(["lfs", "version"], options: GitRunOptions(timeout: .seconds(10), optionalLocks: false))
        return output?.stdoutString.hasPrefix("git-lfs/") == true
    }

    /// 仓库根 `.gitattributes` 里交给 LFS 的模式。读文件，不跑 git。
    public func lfsTrackedPatterns(in repository: URL) -> [String] {
        let url = repository.appendingPathComponent(".gitattributes")
        guard let contents = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return GitLFSAttributes.trackedPatterns(contents)
    }
}
