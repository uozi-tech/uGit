import Foundation
import Testing
@testable import GitKit

/// 按 `GitBranchParser.formatArgument` 的结构拼一条记录。
private func ref(
    _ refName: String,
    sha: String = String(repeating: "a", count: 40),
    head: Bool = false,
    upstream: String = "",
    track: String = "",
    symref: String = "",
    date: String = "2026-01-02T03:04:05+08:00",
    author: String = "Alice",
    subject: String = "subject"
) -> String {
    "\u{1E}" + [refName, sha, head ? "*" : " ", upstream, track, symref, date, author, subject].joined(separator: "\0") + "\n"
}

@Suite("for-each-ref 分支解析")
struct GitBranchParserTests {
    @Test("格式串与字段数一致")
    func format() {
        #expect(GitBranchParser.formatArgument.hasPrefix("--format=%1e%(refname)%00"))
        #expect(GitBranchParser.formatArgument.components(separatedBy: "%00").count == 9)
        #expect(GitBranchParser.arguments.suffix(2) == ["refs/heads", "refs/remotes"])
    }

    @Test("本地 / 远端 / HEAD / 上游 / symref")
    func branches() throws {
        let text = ref("refs/heads/main", head: true, upstream: "refs/remotes/origin/main", track: "[ahead 2, behind 1]", subject: "Fix it")
            + ref("refs/heads/feature/x", upstream: "refs/remotes/origin/feature/x", track: "[gone]")
            + ref("refs/heads/local-only")
            + ref("refs/heads/synced", upstream: "refs/remotes/origin/synced")
            + ref("refs/remotes/origin/HEAD", symref: "refs/remotes/origin/main")
            + ref("refs/remotes/origin/main")
            + ref("refs/remotes/my/fork/topic/a")
        let branches = try GitBranchParser.parse(Data(text.utf8), remoteNames: ["origin", "my/fork"])
        #expect(branches.count == 6)

        let main = branches[0]
        #expect(main.name == "main")
        #expect(main.kind == .local)
        #expect(main.isHead)
        #expect(main.upstream == "origin/main")
        #expect(main.tracking == .aheadBehind(ahead: 2, behind: 1))
        #expect(main.subject == "Fix it")
        #expect(main.authorName == "Alice")
        #expect(main.committerDate == Date(timeIntervalSince1970: 1_767_294_245))

        #expect(branches[1].name == "feature/x")
        #expect(branches[1].tracking == .gone)
        #expect(branches[2].upstream == nil)
        #expect(branches[2].tracking == .none)
        #expect(branches[3].tracking == .aheadBehind(ahead: 0, behind: 0))

        #expect(branches[4].kind == .remote("origin"))
        #expect(branches[4].name == "main")
        #expect(branches[4].displayName == "origin/main")
        #expect(branches[5].kind == .remote("my/fork"))
        #expect(branches[5].name == "topic/a")
    }

    @Test("track 文本", arguments: [
        ("", GitBranch.Tracking.aheadBehind(ahead: 0, behind: 0)),
        ("[ahead 3]", .aheadBehind(ahead: 3, behind: 0)),
        ("[behind 12]", .aheadBehind(ahead: 0, behind: 12)),
        ("[ahead 1, behind 2]", .aheadBehind(ahead: 1, behind: 2)),
        ("[gone]", .gone),
    ])
    func track(text: String, expected: GitBranch.Tracking) {
        #expect(GitBranchParser.parseTrack(text) == expected)
    }

    @Test("字段数不对时报错")
    func malformed() {
        #expect(throws: GitParseError.self) {
            try GitBranchParser.parse(Data("\u{1E}refs/heads/x\0abc\n".utf8))
        }
    }
}

@Suite("name-status 解析")
struct GitNameStatusParserTests {
    @Test("增删改、重命名、复制、类型变化、特殊路径")
    func parse() throws {
        let raw = "M\0src/a.swift\0A\0新 文件.txt\0D\0gone\0R087\0old/name.txt\0new/name.txt\0C100\0x\0y\0T\0link\0U\0conflicted\0"
        let files = try GitNameStatusParser.parse(Data(raw.utf8))
        #expect(files == [
            GitChangedFile(status: .modified, path: "src/a.swift"),
            GitChangedFile(status: .added, path: "新 文件.txt"),
            GitChangedFile(status: .deleted, path: "gone"),
            GitChangedFile(status: .renamed(similarity: 87), path: "new/name.txt", oldPath: "old/name.txt"),
            GitChangedFile(status: .copied(similarity: 100), path: "y", oldPath: "x"),
            GitChangedFile(status: .typeChanged, path: "link"),
            GitChangedFile(status: .other("U"), path: "conflicted"),
        ])
    }

    @Test("空输出与截断记录")
    func edgeCases() throws {
        #expect(try GitNameStatusParser.parse(Data()).isEmpty)
        #expect(throws: GitParseError.self) { try GitNameStatusParser.parse(Data("R100\0only-old\0".utf8)) }
    }

    @Test("参数：-z、--root、first-parent")
    func arguments() {
        let args = GitNameStatusParser.arguments(for: "abc")
        #expect(args.contains("-z"))
        #expect(args.contains("--root"))
        #expect(args.contains("--diff-merges=first-parent"))
        #expect(args.suffix(2) == ["abc", "--"])
    }
}

@Suite("numstat 合计")
struct GitNumstatParserTests {
    @Test("行数相加；二进制单独计数；重命名与引号转义的路径不影响")
    func parse() {
        let raw = "3\t1\tsrc/a.swift\n0\t0\told.txt => new.txt\n-\t-\timage.png\n10\t2\t\"tab\\there\"\n"
        #expect(GitNumstatParser.parse(raw) == GitDiffStat(added: 13, removed: 3, binaryFiles: 1))
        #expect(GitNumstatParser.parse("") == GitDiffStat())
        #expect(GitNumstatParser.parse("garbage\n") == GitDiffStat())
    }

    @Test("参数与 name-status 同口径：--root、first-parent、重命名检测")
    func arguments() {
        let args = GitNumstatParser.arguments(for: "abc")
        #expect(args.contains("--numstat"))
        #expect(args.contains("--root"))
        #expect(args.contains("--find-renames"))
        #expect(args.contains("--diff-merges=first-parent"))
        #expect(args.suffix(2) == ["abc", "--"])
    }
}

@Suite("remote 列表解析")
struct GitRemoteParserTests {
    @Test("config -z 输出，含带点的 remote 名与重复 url")
    func parse() {
        let raw = "remote.origin.url\ngit@github.com:a/b.git\0remote.my.fork.url\nhttps://x.io/c/d\0remote.origin.url\nhttps://mirror/a/b\0"
        let remotes = GitRemoteParser.parse(Data(raw.utf8))
        #expect(remotes == [
            GitRemote(name: "origin", url: "git@github.com:a/b.git"),
            GitRemote(name: "my.fork", url: "https://x.io/c/d"),
        ])
        #expect(remotes[0].parsedURL?.owner == "a")
    }
}
