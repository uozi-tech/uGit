import Foundation
import Testing
@testable import GitKit

@Suite("合并预览的解析器")
struct GitMergePreviewParserTests {
    @Test("rev-list --left-right --count：左 = ours 独有，右 = theirs 独有；格式不对报错")
    func aheadBehind() throws {
        #expect(GitAheadBehindParser.arguments(ours: "refs/heads/a", theirs: "refs/heads/b")
                == ["rev-list", "--left-right", "--count", "refs/heads/a...refs/heads/b", "--"])
        #expect(try GitAheadBehindParser.parse("3\t5\n") == GitBranchStatus.AheadBehind(ahead: 3, behind: 5))
        #expect(try GitAheadBehindParser.parse("0\t0") == GitBranchStatus.AheadBehind(ahead: 0, behind: 0))
        #expect(throws: GitParseError.self) { try GitAheadBehindParser.parse("") }
        #expect(throws: GitParseError.self) { try GitAheadBehindParser.parse("7\n") }
    }

    @Test("merge-tree：退出码 0 为干净；1 列出冲突文件（去重、保留空格与中文）；没有树 id 时判断不了")
    func mergeTree() {
        let tree = String(repeating: "a", count: 40)
        #expect(GitMergeTreeParser.parse(Data("\(tree)\0".utf8), exitCode: 0) == .clean)
        let conflicted = Data("\(tree)\0a.txt\0dir with space/新.txt\0a.txt\0".utf8)
        #expect(GitMergeTreeParser.parse(conflicted, exitCode: 1) == .conflicts(["a.txt", "dir with space/新.txt"]))
        #expect(GitMergeTreeParser.parse(Data(), exitCode: 1) == .unknown)
        #expect(GitMergeTreeParser.parse(Data("\(tree)\0".utf8), exitCode: 1) == .unknown)
        #expect(GitMergeTreeParser.isUnrelatedHistories("fatal: refusing to merge unrelated histories\n"))
        #expect(!GitMergeTreeParser.isUnrelatedHistories("error: unknown option `write-tree'"))
    }

    @Test("reflog 提交：每行一个 sha，空行忽略")
    func reflog() {
        #expect(GitReflogCommitsParser.arguments(ref: "refs/heads/main") == ["log", "-g", "--format=%H", "refs/heads/main", "--"])
        #expect(GitReflogCommitsParser.parse("aaa\n\nbbb\n") == ["aaa", "bbb"])
    }
}
