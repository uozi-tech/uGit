import Foundation
import Testing
@testable import GitKit

@Suite("清理判定（纯函数）")
struct GitCleanupClassifierTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var policy: GitCleanupPolicy {
        GitCleanupPolicy(base: "origin/main", defaultBranch: "main", protectedBranchPatterns: ["release/*"], now: now)
    }

    private func branch(_ name: String, sha: String = "abc", tracking: GitBranch.Tracking = .none, age: TimeInterval = 30 * 24 * 3600) -> GitBranch {
        GitBranch(refName: "refs/heads/\(name)", name: name, kind: .local, sha: sha, tracking: tracking, committerDate: now.addingTimeInterval(-age))
    }

    private func classify(_ branch: GitBranch, _ landing: GitCommitLanding, hosting: GitCleanupHostingSignal? = nil) -> (GitCleanupVerdict, [GitCleanupReason]) {
        let result = GitCleanupClassifier.classify(branch: branch, landing: landing, baseRefs: ["refs/remotes/origin/main"], policy: policy, hosting: hosting)
        return (result.verdict, result.reasons)
    }

    @Test("三种合并证据都是可清理")
    func landedIsSafe() {
        #expect(classify(branch("a"), .mergedAncestor) == (.safe, [.mergedAncestor]))
        #expect(classify(branch("a"), .patchEquivalent) == (.safe, [.patchEquivalent]))
        #expect(classify(branch("a"), .contentInBase) == (.safe, [.contentInBase]))
    }

    @Test("有独有提交：默认保留；上游已删升到需确认；孤儿历史需确认；拿不到证据保留")
    func unmerged() {
        let unique = GitCommitLanding.unique(commits: ["c1"], count: 1)
        #expect(classify(branch("a"), unique) == (.keep, [.uniqueCommits]))
        #expect(classify(branch("a", tracking: .gone), unique) == (.review, [.uniqueCommits, .upstreamGone]))
        #expect(classify(branch("a"), .orphan) == (.review, [.orphanHistory]))
        #expect(classify(branch("a"), .unknown) == (.keep, [.evidenceUnavailable]))
    }

    @Test("PR 已合并且 head 就是 tip 才算；之后又有提交仍保留")
    func pullRequestMerged() {
        let unique = GitCommitLanding.unique(commits: ["c1"], count: 1)
        #expect(classify(branch("a", sha: "ABC"), unique, hosting: .init(mergedPullRequestHead: "abc")) == (.safe, [.pullRequestMerged]))
        #expect(classify(branch("a", sha: "def"), unique, hosting: .init(mergedPullRequestHead: "abc")) == (.keep, [.uniqueCommits]))
    }

    @Test("另外按默认分支保护的名字（用户另选了基准时，自动认出的默认分支照旧保护）")
    func extraProtectedDefaults() {
        var policy = self.policy
        policy.defaultBranch = "dev"
        policy.protectedDefaultNames = ["dev", "main"]
        for name in ["dev", "main"] {
            let result = GitCleanupClassifier.classify(branch: branch(name), landing: .mergedAncestor, baseRefs: [], policy: policy, hosting: nil)
            #expect(result.verdict == .keep)
            #expect(result.reasons == [.protectedDefault, .mergedAncestor])
        }
        let other = GitCleanupClassifier.classify(branch: branch("feature"), landing: .mergedAncestor, baseRefs: [], policy: policy, hosting: nil)
        #expect(other.verdict == .safe)
    }

    @Test("保护优先：默认分支、base、模式、open PR 都保留，并保留证据")
    func protections() {
        #expect(classify(branch("main"), .mergedAncestor) == (.keep, [.protectedDefault, .mergedAncestor]))
        #expect(classify(branch("release/1.0"), .mergedAncestor) == (.keep, [.protectedPattern, .mergedAncestor]))
        // 默认分支同时匹配模式：只记一个保护原因。
        var both = policy
        both.protectedBranchPatterns = ["main", "dev"]
        let main = GitCleanupClassifier.classify(branch: branch("main"), landing: .mergedAncestor, baseRefs: [], policy: both, hosting: nil)
        #expect(main.reasons == [.protectedDefault, .mergedAncestor])
        let remoteDev = GitBranch(refName: "refs/remotes/origin/dev", name: "dev", kind: .remote("origin"), sha: "x")
        let dev = GitCleanupClassifier.classify(branch: remoteDev, landing: .mergedAncestor, baseRefs: [], policy: both, hosting: nil)
        #expect(dev.verdict == .keep)
        #expect(dev.reasons == [.protectedPattern, .mergedAncestor])
        #expect(classify(branch("a"), .mergedAncestor, hosting: .init(hasOpenPullRequest: true)) == (.keep, [.openPullRequest, .mergedAncestor]))
        let remoteBase = GitBranch(refName: "refs/remotes/origin/main", name: "main", kind: .remote("origin"), sha: "x")
        #expect(classify(remoteBase, .mergedAncestor).0 == .keep)
    }

    @Test("最近有提交只作附加信息，可清理的不加")
    func recentActivity() {
        let unique = GitCommitLanding.unique(commits: ["c1"], count: 1)
        #expect(classify(branch("a", age: 3600), unique) == (.keep, [.uniqueCommits, .recentActivity]))
        #expect(classify(branch("a", age: 3600), .mergedAncestor) == (.safe, [.mergedAncestor]))
    }

    private func worktree(main: Bool = false, locked: Bool = false, prunable: Bool = false) -> GitWorktree {
        GitWorktree(path: "/tmp/wt", head: "abc", branchRef: "refs/heads/a", isMain: main,
                    lockReason: locked ? "" : nil, prunableReason: prunable ? "gone" : nil)
    }

    private func classify(_ worktree: GitWorktree, _ landing: GitCommitLanding?, _ files: GitWorktreeFiles?, protections: [GitCleanupReason] = [], inUse: Bool = false) -> (GitCleanupVerdict, [GitCleanupReason]) {
        let result = GitCleanupClassifier.classify(worktree: worktree, landing: landing, files: files, branchProtections: protections, hosting: nil, inUse: inUse)
        return (result.verdict, result.reasons)
    }

    @Test("工作树：主工作树、锁定、正在用保留；失效可清理")
    func worktreeStates() {
        #expect(classify(worktree(main: true), nil, nil) == (.keep, [.mainWorktree]))
        #expect(classify(worktree(locked: true, prunable: true), nil, nil) == (.keep, [.locked]))
        #expect(classify(worktree(prunable: true), nil, nil) == (.safe, [.prunable]))
        #expect(classify(worktree(), .mergedAncestor, GitWorktreeFiles(), inUse: true) == (.keep, [.inUse]))
    }

    @Test("工作树：提交已合并时按未提交内容分档")
    func worktreeFiles() {
        #expect(classify(worktree(), .mergedAncestor, GitWorktreeFiles()) == (.safe, [.mergedAncestor]))
        #expect(classify(worktree(), .mergedAncestor, GitWorktreeFiles(ignored: ["node_modules/"])) == (.safe, [.mergedAncestor, .ignoredOnly]))
        #expect(classify(worktree(), .mergedAncestor, GitWorktreeFiles(trackedChanges: ["a"], landing: .landed)) == (.safe, [.mergedAncestor, .uncommittedLanded]))
        #expect(classify(worktree(), .mergedAncestor, GitWorktreeFiles(trackedChanges: ["a"], landing: .unlanded)) == (.review, [.mergedAncestor, .uncommittedUnlanded]))
        #expect(classify(worktree(), .mergedAncestor, GitWorktreeFiles(untracked: ["x"], landing: .unknown)) == (.review, [.mergedAncestor, .evidenceUnavailable]))
        #expect(classify(worktree(), .unique(commits: ["c"], count: 1), GitWorktreeFiles(trackedChanges: ["a"], landing: .unlanded)) == (.keep, [.uniqueCommits, .uncommittedUnlanded]))
        #expect(classify(worktree(), .mergedAncestor, GitWorktreeFiles(), protections: [.openPullRequest]) == (.keep, [.openPullRequest, .mergedAncestor]))
    }

    @Test("结论取最大值的顺序")
    func verdictOrder() {
        #expect(GitCleanupVerdict.safe < .review)
        #expect(GitCleanupVerdict.review < .keep)
        #expect(max(GitCleanupVerdict.safe, .keep) == .keep)
    }

    @Test("cherry 输出解析")
    func parseCherry() {
        let parsed = GitCleanupScanner.parseCherry("+ aaa\n- bbb\n+ ccc\nnoise\n")
        #expect(parsed.unique == ["aaa", "ccc"])
        #expect(parsed.equivalent == 1)
        #expect(GitCleanupScanner.parseCherry("").unique.isEmpty)
    }

    @Test("指纹：内容不同就不同，分段边界算进去")
    func token() {
        #expect(GitCleanupToken.make(["a", "b"]) == GitCleanupToken.make(["a", "b"]))
        #expect(GitCleanupToken.make(["ab", "c"]) != GitCleanupToken.make(["a", "bc"]))
        #expect(GitCleanupToken.make(["a"]).count == 16)
    }

    @Test("孤儿目录：别的仓库保留，正在用的保留，空目录可清理，有内容的需确认")
    func directories() {
        #expect(GitCleanupClassifier.classify(directory: .otherRepository, inUse: false) == (.keep, [.otherRepository]))
        #expect(GitCleanupClassifier.classify(directory: .otherRepository, inUse: true).verdict == .keep)
        #expect(GitCleanupClassifier.classify(directory: .leftover, inUse: true) == (.keep, [.orphanDirectory, .inUse]))
        #expect(GitCleanupClassifier.classify(directory: .empty, inUse: false) == (.safe, [.orphanDirectory]))
        #expect(GitCleanupClassifier.classify(directory: .leftover, inUse: false) == (.review, [.orphanDirectory]))
        #expect(GitCleanupClassifier.classify(directory: .staleCheckout, inUse: false) == (.review, [.orphanDirectory]))
    }

    @Test("原因码是命令行 JSON 的一部分：值钉住")
    func reasonCodes() {
        #expect(GitCleanupReason.allCases.map(\.rawValue) == [
            "merged_ancestor", "patch_equivalent", "content_in_base", "pr_merged",
            "unique_commits", "orphan_history", "upstream_gone", "recent_activity",
            "prunable", "ignored_only", "uncommitted_landed", "uncommitted_unlanded",
            "protected_default", "protected_pattern", "current_head", "checked_out", "main_worktree",
            "locked", "open_pr", "in_use", "evidence_unavailable", "orphan_directory", "other_repository",
        ])
        #expect(GitCleanupVerdict.allCases.map(\.rawValue) == ["safe", "review", "keep"])
    }
}
