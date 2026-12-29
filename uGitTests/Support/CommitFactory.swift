import Foundation
import GitKit

/// 造假的提交（提交表格的结构 / 成本测试用，不跑 git）。
enum CommitFactory {
    static func sha(_ index: Int, salt: Int = 0) -> String {
        String(format: "%08x%032x", salt, index)
    }

    static func commits(_ count: Int, salt: Int = 0) -> [GitCommit] {
        let base = Date(timeIntervalSince1970: 1_767_225_600)
        return (0..<count).map { index in
            let signature = GitSignature(name: "Author \(index % 17)", email: "a\(index % 17)@example.com",
                                         date: base.addingTimeInterval(-Double(index) * 60), timeZone: .gmt)
            return GitCommit(sha: sha(index, salt: salt), parents: [sha(index + 1, salt: salt)], author: signature,
                             committer: signature, refs: index == 0 ? [.localBranch(name: "main", isHead: true)] : [],
                             subject: "Commit number \(index) with a reasonably long subject line", body: "")
        }
    }

    /// 一个具名提交（sha = 名字，标题 `subject <名字>`）。
    static func commit(_ name: String) -> GitCommit {
        let signature = GitSignature(name: "t", email: "t@t", date: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        return GitCommit(sha: name, parents: [], author: signature, committer: signature, refs: [], subject: "subject \(name)", body: "")
    }
}
