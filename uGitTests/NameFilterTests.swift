import Foundation
import GitKit
import Testing
@testable import uGit

@Suite("名字过滤：ASCII 走字节查找，结果同系统比较")
struct NameFilterTests {
    @Test("不分大小写、子串、首尾空白；非 ASCII 退回系统比较")
    func matches() {
        let names = ["main", "Feature/Login-Page", "origin/feature/x", "修复/登录", "café", "release-1.2", ""]
        for query in ["", "  ", "MAIN", "feature", "login-p", "/x", "登录", "cafe", "CAFÉ", "1.2", "zzz", " main "] {
            let filter = NameFilter(query)
            let needle = query.trimmingCharacters(in: .whitespacesAndNewlines)
            for name in names {
                #expect(filter.matches(name) == (needle.isEmpty || name.localizedStandardContains(needle)), "「\(query)」对「\(name)」")
            }
        }
        #expect(NameFilter(" ").isEmpty)
    }

    @Test("过滤后的分支分区与先过滤再排序的一样")
    @MainActor func sectionsKeepOrder() {
        let names = ["b10", "b2", "a1", "B3", "ab"]
        let branches = names.map { GitBranch(refName: "refs/heads/\($0)", name: $0, kind: .local, sha: "") }
            + names.reversed().map { GitBranch(refName: "refs/remotes/origin/\($0)", name: $0, kind: .remote("origin"), sha: "") }
        let model = BranchesModel()
        for filter in ["", "b", "B1", "origin", "没有"] {
            #expect(model.sections(branches: branches, filter: filter) == BranchesModel.sections(for: branches, filter: filter), "「\(filter)」")
        }
    }
}
