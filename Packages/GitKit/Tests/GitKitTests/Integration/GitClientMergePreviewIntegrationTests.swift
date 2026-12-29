import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

@Suite("GitClient 合并 / 变基预览")
struct GitClientMergePreviewIntegrationTests {
    /// main 上一个基础提交，`feature` 分出去后各自提交。
    private func diverged(featureFile: String = "feature.txt", mainFile: String = "main.txt") async throws -> TemporaryRepository {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "base\n")
        _ = try await repo.commitAll("base")
        try await repo.createBranch("feature", checkout: true)
        try repo.write(featureFile, "feature one\n")
        _ = try await repo.commitAll("feature 1")
        try repo.write(featureFile, "feature two\n")
        _ = try await repo.commitAll("feature 2")
        try await repo.checkout("main")
        try repo.write(mainFile, "main\n")
        _ = try await repo.commitAll("main 1")
        return repo
    }

    @Test("两边都有独有提交、改的文件不同：计数正确、预判干净，工作区与 index 不变")
    func cleanMerge() async throws {
        let repo = try await diverged()
        try repo.write("dirty.txt", "untracked\n")
        let before = try await repo.client.status(in: repo.url)

        let preview = try await repo.client.branchPreview(ours: "refs/heads/main", theirs: "refs/heads/feature", checkConflicts: true, in: repo.url)
        #expect(preview == GitBranchPreview(ahead: 1, behind: 2, mergeability: .clean))
        #expect(try await repo.client.status(in: repo.url) == before)
        #expect(try await repo.git("rev-parse", "HEAD") == repo.git("rev-parse", "refs/heads/main"))
    }

    @Test("改了同一个文件：预判冲突并列出文件")
    func conflictingMerge() async throws {
        let repo = try await diverged(featureFile: "a.txt", mainFile: "a.txt")
        let preview = try await repo.client.branchPreview(ours: "refs/heads/main", theirs: "refs/heads/feature", checkConflicts: true, in: repo.url)
        #expect(preview.ahead == 1)
        #expect(preview.behind == 2)
        #expect(preview.mergeability == .conflicts(["a.txt"]))
        // 预判不留下合并进行中的状态。
        #expect(GitOperationState.detect(gitDirectory: repo.url.appendingPathComponent(".git")) == nil)
    }

    @Test("已是最新不跑 merge-tree；可以快进时直接算干净；变基（不查冲突）只给计数")
    func upToDateAndFastForward() async throws {
        let repo = try await diverged()
        let upToDate = try await repo.client.branchPreview(ours: "refs/heads/feature", theirs: "refs/heads/feature~1", checkConflicts: true, in: repo.url)
        #expect(upToDate == GitBranchPreview(ahead: 1, behind: 0, mergeability: nil))

        let fastForward = try await repo.client.branchPreview(ours: "refs/heads/feature~2", theirs: "refs/heads/feature", checkConflicts: true, in: repo.url)
        #expect(fastForward == GitBranchPreview(ahead: 0, behind: 2, mergeability: .clean))

        let rebase = try await repo.client.branchPreview(ours: "refs/heads/feature", theirs: "refs/heads/main", checkConflicts: false, in: repo.url)
        #expect(rebase == GitBranchPreview(ahead: 2, behind: 1, mergeability: nil))
    }

    @Test("没有共同历史：识别为 unrelatedHistories；不存在的修订：计数报错、预判返回 unknown")
    func unrelatedAndInvalid() async throws {
        let repo = try await diverged()
        try await repo.git("switch", "--quiet", "--orphan", "island")
        try repo.write("island.txt", "alone\n")
        _ = try await repo.commitAll("island root")
        try await repo.checkout("main")

        #expect(await repo.client.mergeability(ours: "refs/heads/main", theirs: "refs/heads/island", in: repo.url) == .unrelatedHistories)
        #expect(await repo.client.mergeability(ours: "refs/heads/main", theirs: "refs/heads/nope", in: repo.url) == .unknown)
        #expect(await repo.client.mergeability(ours: "--help", theirs: "main", in: repo.url) == .unknown)
        await #expect(throws: GitError.self) {
            _ = try await repo.client.aheadBehind(ours: "refs/heads/main", theirs: "refs/heads/nope", in: repo.url)
        }
    }

    @Test("reflogContains：amend 已推送的提交后上游还在本地 reflog 里；别人推的提交不在")
    func reflogAfterRewrite() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "one\n")
        _ = try await repo.commitAll("first")
        try repo.write("a.txt", "two\n")
        let pushed = try await repo.commitAll("second")
        let remote = try await repo.addOriginAndPush()
        defer { _ = remote }

        try repo.write("a.txt", "two amended\n")
        try await repo.git(["commit", "--quiet", "--amend", "--all", "-m", "second (amended)"],
                           options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        #expect(try await repo.client.reflogContains(pushed, ref: "refs/heads/main", in: repo.url))

        // 别人在远端推了一个本地分支从没指向过的提交。
        try await repo.createBranch("someone-else", checkout: true)
        try repo.write("b.txt", "theirs\n")
        let foreign = try await repo.commitAll("someone else")
        try await repo.checkout("main")
        #expect(try await !repo.client.reflogContains(foreign, ref: "refs/heads/main", in: repo.url))
        #expect(try await !repo.client.reflogContains(pushed, ref: "refs/heads/missing", in: repo.url))
    }
}
