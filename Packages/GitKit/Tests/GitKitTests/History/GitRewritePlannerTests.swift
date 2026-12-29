import Foundation
import Testing
@testable import GitKit

/// 改写历史的 todo 生成（纯函数，对照 GitHub Desktop `reorder.ts` / `squash.ts` 的例子）。
@Suite("GitRewritePlanner")
struct GitRewritePlannerTests {
    /// 旧 → 新：A B C D E。
    private static let commits: [GitCommit] = ["A", "B", "C", "D", "E"].map(commit)

    private static func commit(_ name: String) -> GitCommit {
        let signature = GitSignature(name: "t", email: "t@t", date: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        return GitCommit(sha: name, parents: [], author: signature, committer: signature, refs: [], subject: "subject \(name)", body: "")
    }

    private func picks(_ todo: GitRebaseTodo) -> String {
        todo.entries.map { "\($0.action.rawValue.prefix(1))\($0.sha)" }.joined(separator: " ")
    }

    @Test("reorder：把 A、E 挪到 C 之前 → B A E C D（被挪的保持日志顺序）")
    func reorderBefore() throws {
        let todo = try GitRewritePlanner.reorder(commits: Self.commits, moving: ["E", "A"], before: "C")
        #expect(picks(todo) == "pB pA pE pC pD")
        #expect(todo.text.hasPrefix("pick B subject B\npick A subject A\n"))
        #expect(todo.text.hasSuffix("\n"))
    }

    @Test("reorder：before 为 nil 挪到最新；锚点不在范围里报错")
    func reorderToEnd() throws {
        #expect(picks(try GitRewritePlanner.reorder(commits: Self.commits, moving: ["B"], before: nil)) == "pA pC pD pE pB")
        #expect(throws: GitHistoryRewriteError.anchorNotInRange("Z")) {
            try GitRewritePlanner.reorder(commits: Self.commits, moving: ["B"], before: "Z")
        }
        #expect(throws: GitHistoryRewriteError.notInCurrentHistory("Z")) {
            try GitRewritePlanner.reorder(commits: Self.commits, moving: ["Z"], before: nil)
        }
        #expect(throws: GitHistoryRewriteError.nothingToRewrite) {
            try GitRewritePlanner.reorder(commits: Self.commits, moving: [], before: nil)
        }
    }

    @Test("squash：A、E 并进 C → B A+C+E D；只选一个报错")
    func squash() throws {
        let todo = try GitRewritePlanner.squash(commits: Self.commits, squashing: ["A", "E"], onto: "C")
        #expect(picks(todo) == "pB pA sC sE pD")
        // 连续的最后两个：不管谁并进谁，都按日志顺序（D 在前）。
        #expect(picks(try GitRewritePlanner.squash(commits: Self.commits, squashing: ["D"], onto: "E")) == "pA pB pC pD sE")
        #expect(throws: GitHistoryRewriteError.nothingToRewrite) {
            try GitRewritePlanner.squash(commits: Self.commits, squashing: ["C"], onto: "C")
        }
    }

    @Test("reword：只把目标改成 reword")
    func reword() throws {
        #expect(picks(try GitRewritePlanner.reword(commits: Self.commits, target: "D")) == "pA pB pC rD pE")
    }

    @Test("编辑器变量里的路径用单引号包住（含单引号的路径也安全）")
    func shellQuoting() {
        #expect(GitClient.shellQuoted("/tmp/a b/todo") == "'/tmp/a b/todo'")
        #expect(GitClient.shellQuoted("/tmp/it's") == "'/tmp/it'\\''s'")
    }
}
