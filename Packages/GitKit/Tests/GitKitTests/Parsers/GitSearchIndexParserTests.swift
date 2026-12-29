import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

@Suite("⌘K 索引：提交摘要与跟踪文件")
struct GitSearchIndexParserTests {
    @Test("提交摘要：RS 开头、NUL 分隔，去掉 tformat 补的换行；标题可含空格与中文")
    func parsesSummaries() throws {
        let sha1 = String(repeating: "a", count: 40)
        let sha2 = String(repeating: "b", count: 40)
        let output = "\u{1e}\(sha1)\u{0}张三\u{0}1767225600\u{0}修复 登录 问题\n\u{1e}\(sha2)\u{0}Bob\u{0}1767225500\u{0}init\n"
        let commits = try GitCommitSummaryParser.parse(Data(output.utf8))
        #expect(commits.map(\.sha) == [sha1, sha2])
        #expect(commits[0].authorName == "张三")
        #expect(commits[0].subject == "修复 登录 问题")
        #expect(commits[0].date == Date(timeIntervalSince1970: 1_767_225_600))
        #expect(commits[1].shortSHA == "bbbbbbb")
        #expect(try GitCommitSummaryParser.parse(Data()).isEmpty)
    }

    @Test("提交摘要：字段数不对时报解析错误")
    func rejectsMalformed() {
        #expect(throws: GitParseError.self) { try GitCommitSummaryParser.parse(Data("\u{1e}abc\u{0}x\n".utf8)) }
    }

    @Test("ls-files -z：按 NUL 切开、路径原样（空格 / 中文 / 换行）、冲突的多个 stage（相邻）去重")
    func parsesFiles() {
        let output = "a.txt\u{0}a.txt\u{0}a.txt\u{0}dir/b c.swift\u{0}文档/说明.md\u{0}odd\nname\u{0}odd\nname\u{0}"
        #expect(GitLsFilesParser.parse(Data(output.utf8)) == ["a.txt", "dir/b c.swift", "文档/说明.md", "odd\nname"])
        #expect(GitLsFilesParser.parse(Data("a.txt\u{0}a.txt.orig\u{0}".utf8)) == ["a.txt", "a.txt.orig"], "前缀相同不算重复")
        #expect(GitLsFilesParser.parse(Data()).isEmpty)
    }

    @Test("集成：commitSummaries 顺序同 log、受 limit 限制，空仓库为空；trackedFiles 列出已跟踪文件、不含未跟踪")
    func integration() async throws {
        let empty = try await TemporaryRepository.make()
        defer { empty.cleanup() }
        #expect(try await empty.client.commitSummaries(in: empty.url, limit: 10).isEmpty)
        #expect(try await empty.client.trackedFiles(in: empty.url).isEmpty)

        let repo = try await TemporaryRepository.make()
        defer { repo.cleanup() }
        try repo.write("a.txt", "1\n")
        try repo.write("目录/文件 1.md", "x\n")
        try await repo.commitAll("one")
        try repo.write("a.txt", "2\n")
        try await repo.commitAll("two")
        try repo.write("untracked.txt", "u\n")

        let summaries = try await repo.client.commitSummaries(in: repo.url, limit: 10)
        let log = try await repo.client.log(in: repo.url)
        #expect(summaries.map(\.sha) == log.map(\.sha))
        #expect(summaries.map(\.subject) == ["two", "one"])
        #expect(summaries.first?.authorName == TemporaryRepository.authorName)
        #expect(try await repo.client.commitSummaries(in: repo.url, limit: 1).map(\.subject) == ["two"])

        #expect(try await repo.client.trackedFiles(in: repo.url) == ["a.txt", "目录/文件 1.md"])
    }

    @Test("集成：冲突中的文件在 ls-files 里有多个 stage，trackedFiles 只列一次")
    func trackedFilesDuringConflict() async throws {
        let repo = try await TemporaryRepository.make()
        defer { repo.cleanup() }
        try repo.write("a.txt", "1\n")
        try repo.write("z.txt", "z\n")
        try await repo.commitAll("one")
        try await repo.createConflict(path: "m.txt")

        let stages = try await repo.git("ls-files", "-s", "--", "m.txt")
        #expect(stages.split(separator: "\n").count == 3, "冲突文件有 base / ours / theirs 三个 stage")
        #expect(try await repo.client.trackedFiles(in: repo.url) == ["a.txt", "m.txt", "z.txt"])
    }
}
