import Foundation
import GitKitTestSupport
import Testing
@testable import GitKit

/// 和 tolo 原来结果的逐项对照在 tolo 的 `TestKernelReadsMatchGit`、`TestKernelAnswersMatchGit`，这里守住规则本身。
@Suite("tolo 的只读查询")
struct GitHostedReadTests {
    @Test("改动的文件：改名、二进制和特殊文件名都有行数")
    func rawNumstat() throws {
        let raw = ":100644 100644 a b R090\0old\0new\0:000000 100644 0 b A\0a\"\n图\0:100644 100644 a b M\0x.png\0"
            + "2\t1\t\0old\0new\0" + "3\t0\ta\"\n图\0" + "-\t-\tx.png\0"
        let files = try GitClient.parseRawNumstat(Data(raw.utf8))
        #expect(files == [
            GitHostedFile(path: "new", oldPath: "old", status: "R", additions: 2, deletions: 1, binary: false),
            GitHostedFile(path: "a\"\n图", oldPath: nil, status: "A", additions: 3, deletions: 0, binary: false),
            GitHostedFile(path: "x.png", oldPath: nil, status: "M", additions: 0, deletions: 0, binary: true),
        ])
        #expect(try GitClient.parseRawNumstat(Data()).isEmpty)
        #expect(throws: GitUnsupportedFileName.self) { try GitClient.parseRawNumstat(Data(":100644 100644 a b M\0".utf8) + [0xFF, 0]) }
    }

    @Test("没有提交时历史是空的；问题答不上来时说明原因")
    func unborn() async throws {
        let repo = try await TemporaryRepository.make()
        #expect(try await repo.client.hostedCommits(limit: 5, in: repo.url).isEmpty)
        let answers = try await repo.client.answers([.currentBranch, .commit("HEAD"), .reference("refs/heads/x"), .isBranchName("a..b")], in: repo.url)
        #expect(answers[0].value?.isEmpty == false && answers[0].exitCode == 0)
        #expect(answers[1].value == nil && answers[1].failure?.isEmpty == false)
        #expect(answers[2] == GitAnswer(value: nil, failure: "", exitCode: 1), "没有只是没有，不是出错")
        #expect(answers[3].value == nil)
    }

    @Test("历史、说明、内容和补丁")
    func reads() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "一\n")
        try await repo.commitAll("first | 第一\n\nbody\n\nmore")
        let first = try #require(try await repo.client.resolveCommit("HEAD", in: repo.url))
        try repo.write("a.txt", "二\n")
        try await repo.commitAll("second")
        let commits = try await repo.client.hostedCommits(limit: 1, in: repo.url)
        #expect(commits.map(\.subject) == ["second"])
        #expect(try await repo.client.hostedCommits(limit: 1, only: first, in: repo.url).map(\.subject) == ["first | 第一"])
        #expect(try await repo.client.hostedMessages(since: first, to: "HEAD", limit: 0, skippingEquivalent: false, in: repo.url).map(\.subject) == ["second"])
        #expect(try await repo.client.hostedContent(of: "a.txt", at: first, limit: 100, in: repo.url).content == Data("一\n".utf8))
        #expect(try await repo.client.hostedContent(of: "a.txt", at: first, limit: 1, in: repo.url).tooLarge)
        #expect(try await repo.client.hostedContent(of: "gone", at: nil, limit: 100, in: repo.url) == GitHostedContent(content: nil, tooLarge: false))
        let patch = try await repo.client.hostedPatch(.workingTree(since: first), path: "a.txt", fullContext: true, outputLimit: 1000, in: repo.url)
        #expect(patch.fullContext && String(decoding: patch.patch, as: UTF8.self).contains("+二"))
        await #expect(throws: GitError.self) { _ = try await repo.client.hostedPatch(.commit(first), path: nil, fullContext: false, outputLimit: 5, in: repo.url) }
    }

    @Test("第一个有内容的文件：跳过空白文件和符号链接，没有这个提交也只是没找到")
    func firstText() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("one.md", " \n")
        try FileManager.default.createSymbolicLink(atPath: repo.url.appendingPathComponent("two.md").path, withDestinationPath: "three.md")
        try repo.write("three.md", "说明\n")
        try await repo.commitAll("x")
        let paths = ["one.md", "two.md", "missing.md", "three.md"]
        #expect(try await repo.client.firstHostedText(of: paths, at: "HEAD", limit: 100, in: repo.url) == GitHostedText(path: "three.md", content: Data("说明\n".utf8)))
        #expect(try await repo.client.firstHostedText(of: paths, at: "missing", limit: 100, in: repo.url) == nil)
    }

    @Test("文件清单和暂存区指纹")
    func fileList() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write(".gitignore", "node/\n")
        try repo.write("node/x/.env", "1")
        try repo.write("b.txt", "1")
        let before = try await repo.client.indexFingerprint(in: repo.url)
        #expect(try await repo.client.hostedFileList(.notIgnored, limit: 1, in: repo.url) == GitHostedFileList(paths: [".gitignore"], truncated: true))
        #expect(try await repo.client.hostedFileList(.ignored(globs: ["**/.env*"]), limit: 9, in: repo.url).paths == ["node/x/.env"])
        #expect(try await repo.client.answer(.isIgnored("node"), in: repo.url).exitCode == 0)
        try await repo.git("add", "--all")
        let after = try await repo.client.indexFingerprint(in: repo.url)
        #expect(after != before)
        #expect(try await repo.client.indexFingerprint(in: repo.url) == after)
    }

    @Test("三方合并")
    func mergeText() async throws {
        let client = GitClient()
        #expect(try await client.mergeText(base: "a\nb\nc\n", current: "A\nb\nc\n", intended: "a\nb\nC\n") == "A\nb\nC\n")
        #expect(try await client.mergeText(base: "a\n", current: "b\n", intended: "c\n") == nil)
    }

    @Test("问题只认固定的几种，名字不能当成选项")
    func decoding() throws {
        func decode(_ json: String) throws -> GitQuestion { try JSONDecoder().decode(GitQuestion.self, from: Data(json.utf8)) }
        #expect(try decode(#"{"kind":"ancestor","name":"a","other":"b"}"#) == .isAncestor("a", of: "b"))
        #expect(try decode(#"{"kind":"status","all":true,"ignored":true}"#) == .status(allUntracked: true, ignored: true))
        for bad in [#"{"kind":"commit","name":"--all"}"#, #"{"kind":"commit","name":""}"#, #"{"kind":"commit","name":"a\nb"}"#, #"{"kind":"gc"}"#] {
            #expect(throws: DecodingError.self, "\(bad)") { try decode(bad) }
        }
    }
}
