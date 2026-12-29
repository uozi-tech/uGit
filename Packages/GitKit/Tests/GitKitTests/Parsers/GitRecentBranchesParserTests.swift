import Testing
@testable import GitKit

@Suite("最近检出的分支（reflog）")
struct GitRecentBranchesParserTests {
    private let sha = String(repeating: "a", count: 40)

    @Test("新的在前、去重、遇到 limit 停止；非切换行忽略")
    func order() {
        let output = """
        \(sha) checkout: moving from feature to main
        \(sha) commit: wip
        \(sha) checkout: moving from main to feature
        \(sha) checkout: moving from fix to main
        \(sha) checkout: moving from main to fix
        \(sha) checkout: moving from old to release
        """
        #expect(GitRecentBranchesParser.parse(output, limit: 5) == ["main", "feature", "fix", "release"])
        #expect(GitRecentBranchesParser.parse(output, limit: 2) == ["main", "feature"])
        #expect(GitRecentBranchesParser.parse(output, limit: 0).isEmpty)
    }

    @Test("改名：旧名不再出现；refs/heads/ 前缀去掉")
    func renamed() {
        let output = """
        \(sha) Branch: renamed refs/heads/topic to refs/heads/feature/topic
        \(sha) checkout: moving from main to topic
        """
        #expect(GitRecentBranchesParser.parse(output, limit: 5) == ["feature/topic"])
    }
}
