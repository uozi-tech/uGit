import Foundation
import UControlKit

/// 把命令行给的仓库 / 文件路径限定在 **uGit 已管理的仓库**里（计划 §6.3 第 3 条：uGit 不开沙盒，
/// 没有沙盒替我们拦，handler 必须自己拦）。
///
/// - 仓库：绝对路径（仓库根或里面任意子目录 / 文件，取最深的那个已管理仓库），或已管理仓库的别名 / 目录名
///   （精确匹配，别名优先于目录名，不唯一时报歧义）。路径两边都先 `standardized` + 解开符号链接再比较，`..` 越不出去。
/// - 仓库里的文件：相对仓库根或绝对路径，规范化后必须仍在仓库根之内，且不能落进 `.git/`。
nonisolated enum ManagedRepositoryResolver {
    struct Candidate: Equatable, Sendable {
        var path: String
        var name: String
        var alias: String?
    }

    static let notFoundCode = "repository_not_found"
    static let ambiguousCode = "repository_ambiguous"
    static let requiredCode = "repository_required"
    static let pathOutsideCode = "path_outside_repository"

    static func resolve(_ reference: String?, in candidates: [Candidate]) throws(ControlFailure) -> Candidate {
        guard let raw = reference?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            throw ControlFailure(code: requiredCode, message: "缺少仓库：用 --repo 指定 uGit 已管理的仓库路径或别名")
        }
        if raw.hasPrefix("/") || raw.hasPrefix("~") {
            let target = normalize((raw as NSString).expandingTildeInPath)
            let matches = candidates
                .map { (candidate: $0, root: normalize($0.path)) }
                .filter { target == $0.root || target.hasPrefix($0.root + "/") }
                .sorted { $0.root.count > $1.root.count }
            if let best = matches.first { return best.candidate }
            throw ControlFailure(
                code: notFoundCode,
                message: "\(raw) 不在 uGit 管理的仓库中。请先在 uGit 中添加该仓库（⌘O），或用 `ugitctl repos` 查看已管理的仓库。"
            )
        }
        // 别名是用户特意起的，先认别名；没有别名对得上才按目录名找。
        let aliased = candidates.filter { $0.alias == raw }
        let named = aliased.isEmpty ? candidates.filter { $0.name == raw } : aliased
        var unique: [Candidate] = []
        for candidate in named where !unique.contains(candidate) { unique.append(candidate) }
        if unique.count == 1 { return unique[0] }
        if unique.count > 1 {
            throw ControlFailure(
                code: ambiguousCode,
                message: "有 \(unique.count) 个仓库名为「\(raw)」：\(unique.map(\.path).joined(separator: "、"))。请改用路径。"
            )
        }
        throw ControlFailure(code: notFoundCode, message: "uGit 中没有名为「\(raw)」的仓库。用 `ugitctl repos` 查看已管理的仓库。")
    }

    /// 仓库里的一个路径 → 相对仓库根的路径（用 `/` 分隔）。越出仓库根或进 `.git/` 的一律拒绝。
    static func relativePath(_ raw: String, inRepository root: String) throws(ControlFailure) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let rootPath = normalize(root)
        let absolute: String
        if trimmed.hasPrefix("/") || trimmed.hasPrefix("~") {
            absolute = normalize((trimmed as NSString).expandingTildeInPath)
        } else {
            absolute = normalize(URL(fileURLWithPath: rootPath).appendingPathComponent(trimmed).path)
        }
        guard !trimmed.isEmpty, absolute.hasPrefix(rootPath + "/") else {
            throw ControlFailure(code: pathOutsideCode, message: "\(raw) 不在仓库 \(root) 里")
        }
        let relative = String(absolute.dropFirst(rootPath.count + 1))
        if relative == ".git" || relative.hasPrefix(".git/") {
            throw ControlFailure(code: pathOutsideCode, message: "不能操作 .git 目录里的文件：\(raw)")
        }
        return relative
    }

    /// 规范化：展开 `.` / `..`、解开符号链接（逐级，到最后一个存在的祖先为止）。
    static func normalize(_ path: String) -> String {
        var url = URL(fileURLWithPath: path).standardizedFileURL
        var trailing: [String] = []
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
            trailing.insert(url.lastPathComponent, at: 0)
            url.deleteLastPathComponent()
        }
        var resolved = url.resolvingSymlinksInPath()
        for component in trailing { resolved.appendPathComponent(component) }
        return resolved.standardizedFileURL.path
    }
}
