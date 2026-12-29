import Foundation
import Testing
@testable import GitKit

/// 按 `GitLogParser.formatArgument` 的结构拼一条记录：RS 开头、NUL 分隔、tformat 补换行。
private func record(
    sha: String,
    parents: String = "",
    author: (String, String, String) = ("Alice", "alice@example.com", "2026-01-02T03:04:05+08:00"),
    committer: (String, String, String) = ("Bob", "bob@example.com", "2026-01-02T04:00:00+00:00"),
    refs: String = "",
    subject: String,
    body: String = ""
) -> String {
    "\u{1E}" + [
        sha, parents,
        author.0, author.1, author.2,
        committer.0, committer.1, committer.2,
        refs, subject, body,
    ].joined(separator: "\0") + "\n"
}

private let sha1 = String(repeating: "a", count: 40)
private let sha2 = String(repeating: "b", count: 40)
private let sha3 = String(repeating: "c", count: 40)

@Suite("log 格式解析")
struct GitLogParserTests {
    @Test("格式串与字段数一致")
    func formatArgument() {
        #expect(GitLogParser.formatArgument.hasPrefix("--format=tformat:%x1e%H%x00%P"))
        #expect(GitLogParser.formatArgument.components(separatedBy: "%x00").count == 11)
        #expect(GitLogParser.arguments.contains("--decorate=full"))
        #expect(GitLogParser.arguments.contains("--no-show-signature"))
    }

    @Test("根提交：没有父提交")
    func rootCommit() throws {
        let commits = try GitLogParser.parse(Data(record(sha: sha1, subject: "init").utf8))
        let commit = try #require(commits.first)
        #expect(commit.sha == sha1)
        #expect(commit.parents.isEmpty)
        #expect(commit.isRoot)
        #expect(!commit.isMerge)
        #expect(commit.subject == "init")
        #expect(commit.body == "")
        #expect(commit.shortSHA == "aaaaaaa")
    }

    @Test("合并提交：两个父提交")
    func mergeCommit() throws {
        let commits = try GitLogParser.parse(Data(record(sha: sha3, parents: "\(sha1) \(sha2)", subject: "Merge branch 'x'").utf8))
        #expect(commits[0].parents == [sha1, sha2])
        #expect(commits[0].isMerge)
    }

    @Test("作者 / 提交者与时区")
    func signatures() throws {
        let commit = try #require(try GitLogParser.parse(Data(record(sha: sha1, subject: "s").utf8)).first)
        #expect(commit.author.name == "Alice")
        #expect(commit.author.email == "alice@example.com")
        // 2026-01-02T03:04:05+08:00 == 2026-01-01T19:04:05Z
        #expect(commit.author.date == Date(timeIntervalSince1970: 1_767_294_245))
        #expect(commit.author.timeZone.secondsFromGMT() == 8 * 3600)
        #expect(commit.committer.name == "Bob")
        #expect(commit.committer.timeZone.secondsFromGMT() == 0)
    }

    @Test("多行正文、中文、标题里的特殊字符")
    func bodyAndUnicode() throws {
        let data = Data(record(
            sha: sha1,
            subject: "feat: 支持「中文」提交 & <tags>",
            body: "第一段\n\n第二段 with\ttab\n"
        ).utf8)
        let commit = try #require(try GitLogParser.parse(data).first)
        #expect(commit.subject == "feat: 支持「中文」提交 & <tags>")
        #expect(commit.body == "第一段\n\n第二段 with\ttab")
    }

    @Test("多条记录")
    func multipleRecords() throws {
        let data = Data((record(sha: sha2, parents: sha1, subject: "second") + record(sha: sha1, subject: "first")).utf8)
        let commits = try GitLogParser.parse(data)
        #expect(commits.map(\.sha) == [sha2, sha1])
        #expect(commits[0].parents == [sha1])
    }

    @Test("空输出")
    func empty() throws {
        #expect(try GitLogParser.parse(Data()).isEmpty)
    }

    @Test("字段数不对抛出解析错误")
    func malformed() {
        #expect(throws: GitParseError.self) {
            try GitLogParser.parse(Data("\u{1E}\(sha1)\0only two".utf8))
        }
        #expect(throws: GitParseError.self) {
            try GitLogParser.parse(Data(record(sha: sha1, author: ("a", "b", "not a date"), subject: "x").utf8))
        }
    }

    // MARK: 引用

    @Test("完整引用名（--decorate=full）")
    func fullRefs() {
        let refs = GitLogParser.parseRefs(
            "HEAD -> refs/heads/main, tag: refs/tags/v1.0, refs/remotes/origin/main, refs/remotes/origin/HEAD, refs/heads/origin/local-lookalike, refs/stash",
            remoteNames: ["origin"]
        )
        #expect(refs == [
            .localBranch(name: "main", isHead: true),
            .tag("v1.0"),
            .remoteBranch(remote: "origin", branch: "main"),
            .remoteBranch(remote: "origin", branch: "HEAD"),
            .localBranch(name: "origin/local-lookalike", isHead: false),
            .other("refs/stash"),
        ])
    }

    @Test("分离头指针")
    func detachedHead() {
        #expect(GitLogParser.parseRefs("HEAD, refs/heads/main") == [.detachedHead, .localBranch(name: "main", isHead: false)])
    }

    @Test("remote 名含斜杠：取最长匹配")
    func remoteWithSlash() {
        let refs = GitLogParser.parseRefs("refs/remotes/team/upstream/feature/x", remoteNames: ["team", "team/upstream"])
        #expect(refs == [.remoteBranch(remote: "team/upstream", branch: "feature/x")])
    }

    @Test("短名：有已知 remote 时按 remote 前缀判断")
    func shortNamesWithKnownRemotes() {
        let refs = GitLogParser.parseRefs("HEAD -> main, tag: v2, origin/main, feature/login", remoteNames: ["origin"])
        #expect(refs == [
            .localBranch(name: "main", isHead: true),
            .tag("v2"),
            .remoteBranch(remote: "origin", branch: "main"),
            .localBranch(name: "feature/login", isHead: false),
        ])
    }

    @Test("短名：没有 remote 信息时含 / 视为远端")
    func shortNamesFallback() {
        let refs = GitLogParser.parseRefs("main, upstream/dev")
        #expect(refs == [.localBranch(name: "main", isHead: false), .remoteBranch(remote: "upstream", branch: "dev")])
    }

    @Test("shallow 仓库的 grafted 标记")
    func grafted() {
        #expect(GitLogParser.parseRefs("grafted, HEAD -> refs/heads/main") == [.other("grafted"), .localBranch(name: "main", isHead: true)])
    }

    @Test("ISO 8601 解析", arguments: [
        ("2026-01-01T00:00:00+00:00", 1_767_225_600.0, 0),
        ("2026-01-01T08:00:00+08:00", 1_767_225_600.0, 28_800),
        ("2025-12-31T19:30:00-04:30", 1_767_225_600.0, -16_200),
        ("2026-01-01T00:00:00Z", 1_767_225_600.0, 0),
    ])
    func iso8601(text: String, epoch: Double, offset: Int) throws {
        let (date, zone) = try #require(GitLogParser.parseStrictISO8601(text))
        #expect(date.timeIntervalSince1970 == epoch)
        #expect(zone.secondsFromGMT() == offset)
    }

    @Test("ISO 8601：手写的日期换算与 Calendar 一致（闰年、世纪年、每月首尾）")
    func iso8601MatchesCalendar() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(secondsFromGMT: 0))
        for year in [1970, 1972, 1999, 2000, 2004, 2024, 2026, 2100, 2400] {
            for month in 1...12 {
                let first = try #require(calendar.date(from: DateComponents(year: year, month: month, day: 1)))
                let length = try #require(calendar.range(of: .day, in: .month, for: first)).count
                for day in [1, length] {
                    let expected = try #require(calendar.date(from: DateComponents(
                        year: year, month: month, day: day, hour: 23, minute: 59, second: 58)))
                    let text = String(format: "%04d-%02d-%02dT23:59:58+00:00", year, month, day)
                    #expect(GitLogParser.parseStrictISO8601(text)?.0 == expected, "\(text)")
                }
            }
        }
    }

    @Test("正文去掉首尾空白：换行、ASCII 空白、全角空格；中间的保留", arguments: [
        ("\n\n a\n\nb \t\r\n", "a\n\nb"), ("\u{3000}中文\u{3000}\n", "中文"), ("中文\n", "中文"), (" \n", ""),
    ])
    func bodyTrimming(raw: String, expected: String) throws {
        #expect(try GitLogParser.parse(Data(record(sha: sha1, subject: "s", body: raw).utf8)).first?.body == expected)
    }

    @Test("非法日期", arguments: ["", "2026-01-01", "2026-01-01T00:00:00", "2026-01-01T00:00:00+0800", "abcd-01-01T00:00:00+00:00"])
    func invalidISO8601(text: String) {
        #expect(GitLogParser.parseStrictISO8601(text) == nil)
    }
}
