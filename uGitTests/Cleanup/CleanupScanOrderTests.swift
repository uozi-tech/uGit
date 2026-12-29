import Foundation
import GitKit
import Testing
@testable import uGit

/// 整轮扫描开始的顺序（docs/branch-cleanup.md §2.4）：工作树多的仓库先开始，结果仍按范围的顺序到达分区。
@Suite("清理扫描的开始顺序")
struct CleanupScanOrderTests {
    @Test("按登记的 linked worktree 数从多到少开始，一样多的保持列表顺序；linked worktree 也能认出它的仓库")
    func linkedWorktreesFirst() async throws {
        let fixture = try UIFixture()
        let small = try await fixture.makeRepository("small")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: small)
        let big = try await fixture.makeRepository("big")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: big)
        for name in ["one", "two", "three"] {
            try await fixture.git("worktree", "add", "--quiet", "-b", name, fixture.scratch.appendingPathComponent("big-\(name)").path, in: big)
        }
        let medium = try await fixture.makeRepository("medium")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: medium)
        try await fixture.git("worktree", "add", "--quiet", "-b", "only", fixture.scratch.appendingPathComponent("medium-only").path, in: medium)
        let plain = try await fixture.makeRepository("plain")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: plain)

        #expect(CleanupScanService.linkedWorktreeCount(at: big.path) == 3)
        #expect(CleanupScanService.linkedWorktreeCount(at: fixture.scratch.appendingPathComponent("big-two").path) == 3)
        #expect(CleanupScanService.linkedWorktreeCount(at: small.path) == 0)
        #expect(CleanupScanService.linkedWorktreeCount(at: fixture.scratch.appendingPathComponent("missing").path) == 0)

        let targets = [small, big, plain, medium].map { CleanupScanService.Target(path: $0.path, title: $0.lastPathComponent) }
        #expect(CleanupScanService.startOrder(targets) == [1, 3, 0, 2])
    }
}
