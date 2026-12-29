import Foundation
import Testing
@testable import GitKit

/// 用 NUL 拼出 `--porcelain=v2 -z` 的原始输出。
private func porcelain(_ records: String...) -> Data {
    Data(records.map { $0 + "\0" }.joined().utf8)
}

private let hashA = "1111111111111111111111111111111111111111"
private let hashB = "2222222222222222222222222222222222222222"
private let hashC = "3333333333333333333333333333333333333333"

@Suite("status --porcelain=v2 解析")
struct GitStatusParserTests {
    @Test("分支头：oid、分支名、上游、ahead/behind、stash")
    func branchHeaders() throws {
        let status = try GitStatusParser.parse(porcelain(
            "# branch.oid \(hashA)",
            "# branch.head feature/登录",
            "# branch.upstream origin/feature/登录",
            "# branch.ab +3 -12",
            "# stash 2"
        ))
        #expect(status.branch.oid == hashA)
        #expect(status.branch.head == .branch("feature/登录"))
        #expect(status.branch.branchName == "feature/登录")
        #expect(status.branch.upstream == "origin/feature/登录")
        #expect(status.branch.aheadBehind == .init(ahead: 3, behind: 12))
        #expect(status.stashCount == 2)
        #expect(status.entries.isEmpty)
    }

    @Test("路径以组合符开头：不和前面的分隔空格并成一个字符")
    func pathStartingWithCombiningMark() throws {
        let status = try GitStatusParser.parse(porcelain(
            "1 .M N... 100644 100644 100644 \(hashA) \(hashB) \u{301}a.txt",
            "? \u{301}b.txt"
        ))
        #expect(status.entries.map(\.path) == ["\u{301}a.txt", "\u{301}b.txt"])
    }

    @Test("新仓库：(initial)，无上游")
    func initialCommit() throws {
        let status = try GitStatusParser.parse(porcelain(
            "# branch.oid (initial)",
            "# branch.head main"
        ))
        #expect(status.branch.oid == nil)
        #expect(status.branch.head == .branch("main"))
        #expect(status.branch.upstream == nil)
        #expect(status.branch.aheadBehind == nil)
        #expect(status.stashCount == 0)
    }

    @Test("分离头指针")
    func detachedHead() throws {
        let status = try GitStatusParser.parse(porcelain(
            "# branch.oid \(hashA)",
            "# branch.head (detached)"
        ))
        #expect(status.branch.head == .detached)
        #expect(status.branch.branchName == nil)
    }

    @Test("上游已删除（gone）：有 upstream、没有 ab")
    func upstreamGone() throws {
        let status = try GitStatusParser.parse(porcelain(
            "# branch.oid \(hashA)",
            "# branch.head main",
            "# branch.upstream origin/main"
        ))
        #expect(status.branch.upstream == "origin/main")
        #expect(status.branch.aheadBehind == nil)
    }

    @Test("普通修改：XY、路径含空格和中文")
    func ordinaryEntries() throws {
        let status = try GitStatusParser.parse(porcelain(
            "1 .M N... 100644 100644 100644 \(hashA) \(hashA) docs/说明 文档.md",
            "1 A. N... 000000 100644 100644 \(hashB) \(hashB) new file.txt",
            "1 MD N... 100644 100644 000000 \(hashA) \(hashB) gone.txt",
            "1 .T N... 100644 100644 120000 \(hashA) \(hashA) link"
        ))
        #expect(status.entries.count == 4)

        let first = status.entries[0]
        #expect(first.kind == .ordinary)
        #expect(first.path == "docs/说明 文档.md")
        #expect(first.index == .unmodified)
        #expect(first.worktree == .modified)
        #expect(first.submodule == nil)
        #expect(!first.hasStagedChanges)
        #expect(first.hasUnstagedChanges)

        #expect(status.entries[1].index == .added)
        #expect(status.entries[1].hasStagedChanges)
        #expect(!status.entries[1].hasUnstagedChanges)
        #expect(status.entries[2].index == .modified)
        #expect(status.entries[2].worktree == .deleted)
        #expect(status.entries[3].worktree == .typeChanged)
    }

    @Test("重命名与复制：原路径是下一条 NUL 记录")
    func renamedAndCopied() throws {
        let status = try GitStatusParser.parse(porcelain(
            "2 R. N... 100644 100644 100644 \(hashA) \(hashA) R100 new name.txt",
            "old name.txt",
            "2 C. N... 100644 100644 100644 \(hashA) \(hashA) C75 copy.txt",
            "orig.txt",
            "? after.txt"
        ))
        #expect(status.entries.count == 3)
        #expect(status.entries[0].kind == .renamed(similarity: 100))
        #expect(status.entries[0].path == "new name.txt")
        #expect(status.entries[0].originalPath == "old name.txt")
        #expect(status.entries[1].kind == .copied(similarity: 75))
        #expect(status.entries[1].originalPath == "orig.txt")
        #expect(status.entries[2].kind == .untracked)
        #expect(status.entries[2].path == "after.txt")
    }

    @Test("未合并：七种冲突类型", arguments: [
        ("DD", GitConflictKind.bothDeleted),
        ("AU", .addedByUs),
        ("UD", .deletedByThem),
        ("UA", .addedByThem),
        ("DU", .deletedByUs),
        ("AA", .bothAdded),
        ("UU", .bothModified),
    ])
    func unmerged(xy: String, expected: GitConflictKind) throws {
        let status = try GitStatusParser.parse(porcelain(
            "u \(xy) N... 100644 100644 100644 100644 \(hashA) \(hashB) \(hashC) conflict file.swift"
        ))
        let entry = try #require(status.entries.first)
        #expect(entry.kind == .unmerged(expected))
        #expect(entry.path == "conflict file.swift")
        #expect(!entry.hasStagedChanges)
        #expect(!entry.hasUnstagedChanges)
    }

    @Test("未跟踪与忽略")
    func untrackedAndIgnored() throws {
        let status = try GitStatusParser.parse(porcelain(
            "? 新建 文件.txt",
            "! build/out.o"
        ))
        #expect(status.entries[0] == GitStatusEntry(kind: .untracked, path: "新建 文件.txt", index: .untracked, worktree: .untracked))
        #expect(status.entries[0].hasUnstagedChanges)
        #expect(status.entries[1] == GitStatusEntry(kind: .ignored, path: "build/out.o", index: .ignored, worktree: .ignored))
    }

    @Test("子模块状态位")
    func submodule() throws {
        let status = try GitStatusParser.parse(porcelain(
            "1 .M SCMU 160000 160000 160000 \(hashA) \(hashA) vendor/lib",
            "1 .M S.M. 160000 160000 160000 \(hashA) \(hashA) vendor/other"
        ))
        #expect(status.entries[0].submodule == GitSubmoduleState(commitChanged: true, hasTrackedChanges: true, hasUntrackedChanges: true))
        #expect(status.entries[1].submodule == GitSubmoduleState(commitChanged: false, hasTrackedChanges: true, hasUntrackedChanges: false))
    }

    @Test("路径里有换行也不会被切开（-z 的意义）")
    func newlineInPath() throws {
        let status = try GitStatusParser.parse(porcelain("? line\nbreak.txt"))
        #expect(status.entries.map(\.path) == ["line\nbreak.txt"])
    }

    @Test("空输出")
    func emptyOutput() throws {
        let status = try GitStatusParser.parse(Data())
        #expect(status.entries.isEmpty)
        #expect(status.branch.head == .detached)
    }

    @Test("格式错误抛出解析错误")
    func malformed() {
        #expect(throws: GitParseError.self) {
            try GitStatusParser.parse(porcelain("1 .M N... truncated"))
        }
        #expect(throws: GitParseError.self) {
            try GitStatusParser.parse(porcelain("2 R. N... 100644 100644 100644 \(hashA) \(hashA) R100 only-new.txt"))
        }
        #expect(throws: GitParseError.self) {
            try GitStatusParser.parse(porcelain("x unknown"))
        }
    }

    @Test("未来新增的头部被忽略")
    func unknownHeaderIgnored() throws {
        let status = try GitStatusParser.parse(porcelain("# branch.oid \(hashA)", "# something.new value", "# branch.head main"))
        #expect(status.branch.head == .branch("main"))
    }

    @Test("参数")
    func arguments() {
        #expect(GitStatusParser.arguments().contains("-z"))
        #expect(GitStatusParser.arguments().contains("--porcelain=v2"))
        #expect(!GitStatusParser.arguments().contains("--ignored=matching"))
        #expect(GitStatusParser.arguments(includeIgnored: true).contains("--ignored=matching"))
    }

    @Test("轻量参数：仍是 -z v2 + 分支头，未跟踪不展开、不检测重命名、不读储藏、显式算 ahead/behind")
    func summaryArguments() {
        let args = GitStatusParser.summaryArguments
        #expect(args.first == "status")
        #expect(args.contains("-z"))
        #expect(args.contains("--porcelain=v2"))
        #expect(args.contains("--branch"))
        #expect(args.contains("--untracked-files=normal"))
        #expect(args.contains("--no-renames"))
        #expect(args.contains("--ahead-behind"))
        #expect(!args.contains("--show-stash"))
        #expect(!args.contains("--untracked-files=all"))
    }
}
