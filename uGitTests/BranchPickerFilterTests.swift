import Foundation
import GitKit
import Testing
@testable import uGit

@Suite("标题栏分支下拉的候选")
struct BranchPickerFilterTests {
    private static func local(_ name: String, head: Bool = false, upstream: String? = nil, age: TimeInterval) -> GitBranch {
        GitBranch(refName: "refs/heads/\(name)", name: name, kind: .local, sha: "a", isHead: head,
                  upstream: upstream, committerDate: Date(timeIntervalSince1970: 1_000_000 - age))
    }

    private static func remote(_ name: String, age: TimeInterval) -> GitBranch {
        GitBranch(refName: "refs/remotes/origin/\(name)", name: name, kind: .remote("origin"), sha: "b",
                  committerDate: Date(timeIntervalSince1970: 1_000_000 - age))
    }

    private let branches = [
        local("main", upstream: "origin/main", age: 300),
        local("feature/login", head: true, upstream: "origin/feature/login", age: 200),
        local("fix/crash", age: 100),
        remote("main", age: 300),
        remote("feature/login", age: 200),
        remote("release/1.0", age: 50),
        remote("fix/crash", age: 10),
    ]

    @Test("分组同 GitHub Desktop：默认分支 / 最近（reflog 顺序、去掉默认与已删除的）/ 其他（本地按最近提交，再接远端）")
    func groups() {
        let result = BranchPickerFilter.filter(branches, recentNames: ["feature/login", "main", "gone", "fix/crash"],
                                               defaultName: "main", query: "")
        #expect(result.defaultBranch?.name == "main")
        #expect(result.defaultBranch?.isRemote == false)
        #expect(result.recent.map(\.name) == ["feature/login", "fix/crash"])
        #expect(result.other.map(\.displayName) == ["origin/release/1.0"])
    }

    @Test("没有 reflog 时都进「其他」；默认分支只在远端时用远端的")
    func noRecent() {
        let result = BranchPickerFilter.filter(branches, defaultName: "release/1.0", query: "")
        #expect(result.defaultBranch?.displayName == "origin/release/1.0")
        #expect(result.recent.isEmpty)
        #expect(result.other.map(\.name) == ["fix/crash", "feature/login", "main"])
    }

    @Test("默认分支名：origin/HEAD → 托管平台 → main / master，且分支必须存在")
    func defaultName() {
        #expect(BranchPickerFilter.defaultBranchName(remoteDefault: "fix/crash", hostingDefault: "main", branches: branches) == "fix/crash")
        #expect(BranchPickerFilter.defaultBranchName(remoteDefault: nil, hostingDefault: "feature/login", branches: branches) == "feature/login")
        #expect(BranchPickerFilter.defaultBranchName(remoteDefault: "gone", hostingDefault: nil, branches: branches) == "main")
        #expect(BranchPickerFilter.defaultBranchName(remoteDefault: nil, hostingDefault: nil, branches: [branches[2]]) == nil)
    }

    @Test("过滤不区分大小写、三组都过滤，远端按带 remote 前缀的名字匹配；没有匹配时为空")
    func query() {
        let recent = ["feature/login", "fix/crash"]
        #expect(BranchPickerFilter.filter(branches, recentNames: recent, defaultName: "main", query: "FIX").recent.map(\.name) == ["fix/crash"])
        #expect(BranchPickerFilter.filter(branches, recentNames: recent, defaultName: "main", query: "FIX").defaultBranch == nil)
        #expect(BranchPickerFilter.filter(branches, query: "origin/rel").other.map(\.name) == ["release/1.0"])
        #expect(BranchPickerFilter.filter(branches, defaultName: "main", query: "  main ").defaultBranch?.name == "main")
        #expect(BranchPickerFilter.filter(branches, query: "nope").isEmpty)
    }
}
