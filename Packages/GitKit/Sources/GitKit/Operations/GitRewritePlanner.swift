import Foundation

/// 改写历史（reorder / squash / reword）时交给 `git rebase -i` 的待办列表（纯值，可单测）。
///
/// 照 GitHub Desktop（`app/src/lib/git/reorder.ts` / `squash.ts`）：自己按日志从旧到新生成整份 todo，
/// 经 `GIT_SEQUENCE_EDITOR=cat '<todo>' >` 原样换掉 git 生成的那份，rebase 不再交互。
public struct GitRebaseTodo: Sendable, Equatable {
    public enum Action: String, Sendable {
        case pick, squash, reword
    }

    public struct Entry: Sendable, Equatable {
        public var action: Action
        public var sha: String
        public var subject: String

        public init(_ action: Action, _ sha: String, _ subject: String) {
            self.action = action
            self.sha = sha
            self.subject = subject
        }
    }

    public var entries: [Entry]

    public init(_ entries: [Entry]) {
        self.entries = entries
    }

    /// todo 文件正文。标题里的换行（不会出现，保险起见）压成空格；git 只认行首的动作和 sha。
    public var text: String {
        entries.map { "\($0.action.rawValue) \($0.sha) \($0.subject.replacingOccurrences(of: "\n", with: " "))" }
            .joined(separator: "\n") + "\n"
    }
}

/// 改写历史失败的原因（App 按它给出可行动的文案）。
public enum GitHistoryRewriteError: Error, Sendable, Equatable {
    /// 没有选中任何提交，或 squash 只选了一个。
    case nothingToRewrite
    /// 选中的提交不在当前分支（HEAD）的历史上。
    case notInCurrentHistory(String)
    /// 范围里有合并提交：非交互 rebase 会把它们拍平，不做。
    case containsMergeCommits(String)
    /// reorder 的目标位置不在范围里。
    case anchorNotInRange(String)
}

/// 从「范围内的提交（从旧到新）+ 用户的选择」生成 todo。
///
/// `commits` 是 `base..HEAD` 的提交，**从旧到新**，必须是一条直线（调用方保证没有合并提交）。
public enum GitRewritePlanner {
    /// 把 `moving` 挪到 `before` 之前（更旧的一侧）；`before == nil` 挪到最新（HEAD 之后）。
    ///
    /// 被挪的提交保持它们在日志里的相对顺序（减少冲突，同 Desktop）。
    public static func reorder(commits: [GitCommit], moving: Set<String>, before: String?) throws -> GitRebaseTodo {
        guard !moving.isEmpty else { throw GitHistoryRewriteError.nothingToRewrite }
        try requireAll(moving, in: commits)
        if let before {
            guard commits.contains(where: { $0.sha == before }) else { throw GitHistoryRewriteError.anchorNotInRange(before) }
            if moving.contains(before) { throw GitHistoryRewriteError.nothingToRewrite }
        }
        let moved = commits.filter { moving.contains($0.sha) }
        var entries: [GitRebaseTodo.Entry] = []
        for commit in commits where !moving.contains(commit.sha) {
            if commit.sha == before {
                entries += moved.map { .init(.pick, $0.sha, $0.subject) }
            }
            entries.append(.init(.pick, commit.sha, commit.subject))
        }
        if before == nil {
            entries += moved.map { .init(.pick, $0.sha, $0.subject) }
        }
        return GitRebaseTodo(entries)
    }

    /// 把 `squashing` 并进 `onto`：所有参与的提交按日志顺序在 `onto` 的位置合成一个（第一个 pick，其余 squash）。
    ///
    /// 同 Desktop：A、E 并进 C（旧 → 新 A B C D E）得到 B、A+C+E、D。
    public static func squash(commits: [GitCommit], squashing: Set<String>, onto: String) throws -> GitRebaseTodo {
        var squashing = squashing
        squashing.remove(onto)
        guard !squashing.isEmpty else { throw GitHistoryRewriteError.nothingToRewrite }
        try requireAll(squashing.union([onto]), in: commits)
        let group = commits.filter { squashing.contains($0.sha) || $0.sha == onto }
        var entries: [GitRebaseTodo.Entry] = []
        for commit in commits where !squashing.contains(commit.sha) {
            if commit.sha == onto {
                for (index, member) in group.enumerated() {
                    entries.append(.init(index == 0 ? .pick : .squash, member.sha, member.subject))
                }
            } else {
                entries.append(.init(.pick, commit.sha, commit.subject))
            }
        }
        return GitRebaseTodo(entries)
    }

    /// 只改 `target` 的说明（`reword`），其余照旧。
    public static func reword(commits: [GitCommit], target: String) throws -> GitRebaseTodo {
        try requireAll([target], in: commits)
        return GitRebaseTodo(commits.map { .init($0.sha == target ? .reword : .pick, $0.sha, $0.subject) })
    }

    private static func requireAll(_ shas: Set<String>, in commits: [GitCommit]) throws {
        let known = Set(commits.map(\.sha))
        if let missing = shas.first(where: { !known.contains($0) }) {
            throw GitHistoryRewriteError.notInCurrentHistory(missing)
        }
    }
}
