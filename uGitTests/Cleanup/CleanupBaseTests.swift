import Foundation
import GitKit
import Testing
@testable import uGit

/// 清理的基准怎么定（docs/branch-cleanup.md §2）：自动规则、托管平台的默认分支、只有一个候选、定不下来时不猜、
/// 用户给仓库选的基准、仓库还没有提交。
@Suite("清理基准")
@MainActor
struct CleanupBaseTests {
    /// 主分支叫 dev 的仓库（没有 main / master）：`feature` 已合进 dev，`wip` 有独有提交。
    /// `pushTo` 给了就加 origin，并推送 `pushed` 里的分支（不写 origin/HEAD，和手动 `remote add` 的仓库一样）。
    private func makeDevRepository(_ fixture: UIFixture, name: String = "service", pushed: [String] = []) async throws -> URL {
        let repo = fixture.scratch.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        try await fixture.git("init", "--quiet", "--initial-branch=dev", in: repo)
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: repo)
        try await fixture.git("switch", "--quiet", "-c", "feature", in: repo)
        try await fixture.commit(["feature.txt": "f\n"], message: "feature", in: repo)
        try await fixture.git("switch", "--quiet", "dev", in: repo)
        try await fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "feature", in: repo)
        try await fixture.git("switch", "--quiet", "-c", "wip", in: repo)
        try await fixture.commit(["wip.txt": "w\n"], message: "wip", in: repo)
        try await fixture.git("switch", "--quiet", "dev", in: repo)
        if !pushed.isEmpty {
            let origin = try fixture.makeDirectory("\(name)-origin.git")
            try await fixture.git("init", "--quiet", "--bare", in: origin)
            try await fixture.git("remote", "add", "origin", origin.path, in: repo)
            for branch in pushed { try await fixture.git("push", "--quiet", "origin", branch, in: repo) }
        }
        return repo
    }

    private func scan(_ fixture: UIFixture, _ repo: URL, _ configure: (inout CleanupScanService.Options) -> Void = { _ in })
        async -> CleanupScanService.Report {
        var options = CleanupScanService.Options()
        configure(&options)
        return await CleanupScanService.scan(CleanupScanService.Target(path: repo.path, title: repo.lastPathComponent),
                                             options: options, client: fixture.environment.client, fetch: CleanupScanService.noFetch)
    }

    private func item(_ report: CleanupScanService.Report, _ name: String) throws -> GitBranchCleanupItem {
        try #require(report.scan?.branches.first { $0.branch.displayName == name }, "\(name)")
    }

    @Test("候选不止一个、没有 origin/HEAD / main / master：不猜，报「还没定基准」并给出候选（优先的 remote 在前）")
    func ambiguousIsUnresolved() async throws {
        let fixture = try UIFixture()
        let repo = try await makeDevRepository(fixture, pushed: ["dev", "feature", "wip"])
        let report = await scan(fixture, repo)
        #expect(report.scan == nil)
        #expect(report.failureReason == .baseUnresolved(missingChoice: nil))
        #expect(report.failure?.contains("--base") == true)
        #expect(report.baseSource == nil)
        #expect(Set(report.baseCandidates) == ["origin/dev", "origin/feature", "origin/wip", "dev", "feature", "wip"])
        // 像主干的（dev）在前、远端与本地挨着；其余优先的 remote 在前（`CleanupBaseCandidates`）。
        #expect(Array(report.baseCandidates.prefix(2)) == ["origin/dev", "dev"])
        #expect(report.baseCandidateTrunkCount == 2)
        #expect(report.baseCandidates.dropFirst(2).prefix(2).allSatisfy { $0.hasPrefix("origin/") })
        // 命令行：error 里有 --base 的提示，另给机器读的 errorCode 与候选。
        let snapshot = ControlCleanup.snapshot(report)
        #expect(snapshot.errorCode == "base_unresolved")
        #expect(snapshot.baseCandidates?.contains("origin/dev") == true)
    }

    @Test("origin/HEAD 指向的分支、托管平台的默认分支都能定基准；托管平台只在没有 origin/HEAD 时查")
    func remoteHeadAndHosting() async throws {
        let fixture = try UIFixture()
        let repo = try await makeDevRepository(fixture, pushed: ["dev", "feature", "wip"])

        let asked = LookupProbe()
        let hosting = await scan(fixture, repo) { $0.defaultBranchLookup = asked.lookup("dev") }
        #expect(hosting.scan?.base == "origin/dev")
        #expect(hosting.baseSource == .hosting)
        #expect(hosting.defaultBranch == "dev")
        #expect(asked.count == 1)
        #expect(try item(hosting, "feature").verdict == .safe)
        #expect(try item(hosting, "dev").reasons.contains(.protectedDefault))

        // 托管平台说的分支本地没有：照样定不下来。
        let unknown = await scan(fixture, repo) { $0.defaultBranchLookup = LookupProbe().lookup("trunk") }
        #expect(unknown.failureReason == .baseUnresolved(missingChoice: nil))

        try await fixture.git("symbolic-ref", "refs/remotes/origin/HEAD", "refs/remotes/origin/dev", in: repo)
        let probe = LookupProbe()
        let head = await scan(fixture, repo) { $0.defaultBranchLookup = probe.lookup("feature") }
        #expect(head.scan?.base == "origin/dev")
        #expect(head.baseSource == .remoteHead)
        #expect(probe.count == 0)
        #expect(ControlCleanup.snapshot(head).baseSource == "remote_head")
    }

    @Test("只有一个候选时直接用：远端只有一个分支，或者没有 remote 时本地只有一个分支")
    func onlyCandidate() async throws {
        let fixture = try UIFixture()
        let repo = try await makeDevRepository(fixture, pushed: ["dev"])
        let report = await scan(fixture, repo)
        #expect(report.scan?.base == "origin/dev")
        #expect(report.baseSource == .onlyCandidate)

        let single = try await fixture.makeRepository("single")
        try await fixture.commit(["a.txt": "a\n"], message: "a", in: single)
        try await fixture.git("branch", "-m", "main", "trunk", in: single)
        let local = await scan(fixture, single)
        #expect(local.scan?.base == "trunk")
        #expect(local.baseSource == .onlyCandidate)
    }

    @Test("用户选的基准：照它扫；基准自己的分支和自动认出的默认分支都保护；选的基准没了报出来，不悄悄换")
    func chosenBase() async throws {
        let fixture = try UIFixture()
        let repo = try await makeDevRepository(fixture, pushed: ["dev", "feature", "wip"])
        // 另有一个已经合进 dev 的 main：按约定它是默认分支，用户另选 dev 当基准时它也要保护。
        try await fixture.git("branch", "main", "feature", in: repo)
        let key = RepositoryAccess.normalized(repo.path)

        let chosen = await scan(fixture, repo) { $0.baseOverrides = [key: "origin/dev"] }
        #expect(chosen.scan?.base == "origin/dev")
        #expect(chosen.baseSource == .chosen)
        #expect(try item(chosen, "dev").reasons.contains(.protectedDefault))
        #expect(try item(chosen, "main").verdict == .keep)
        #expect(try item(chosen, "main").reasons.first == .protectedDefault)
        #expect(try item(chosen, "feature").verdict == .safe)

        // 不带选择时按约定用 main（行为同以前）。
        #expect(await scan(fixture, repo).scan?.base == "main")

        let missing = await scan(fixture, repo) { $0.baseOverrides = [key: "origin/gone"] }
        #expect(missing.failureReason == .baseUnresolved(missingChoice: "origin/gone"))
        #expect(missing.failure?.contains("origin/gone") == true)

        // 命令行的 --base 优先于窗口里的选择。
        let explicit = await scan(fixture, repo) { $0.base = "dev"; $0.baseOverrides = [key: "origin/gone"] }
        #expect(explicit.scan?.base == "dev")
        #expect(explicit.baseSource == .explicit)
    }

    @Test("仓库还没有提交：不算扫描失败，没有可清理的项")
    func noCommits() async throws {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("empty")
        try "x\n".write(to: repo.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        let report = await scan(fixture, repo)
        #expect(report.failureReason == .noCommits)
        #expect(report.scan == nil)
        #expect(ControlCleanup.snapshot(report).errorCode == "no_commits")
    }

    @Test("选择存进偏好：按规范化的仓库路径，清掉回到自动")
    func choicesPersist() throws {
        let suite = "uGitTests.cleanupBases.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let choices = CleanupBaseChoices(defaults: defaults)
        choices.set("origin/dev", for: "/tmp/repo/")
        #expect(CleanupBaseChoices(defaults: defaults).base(for: "/tmp/repo") == "origin/dev")
        #expect(defaults.dictionary(forKey: DefaultsKey.cleanupBases) as? [String: String] == [RepositoryAccess.normalized("/tmp/repo"): "origin/dev"])
        choices.set("  ", for: "/tmp/repo")
        #expect(choices.base(for: "/tmp/repo") == nil)
        #expect(defaults.object(forKey: DefaultsKey.cleanupBases) == nil)
    }
}

/// 记下托管平台默认分支被查了几次。
nonisolated private final class LookupProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var calls = 0
    var count: Int { lock.withLock { calls } }

    func lookup(_ answer: String?) -> CleanupDefaultBranchLookup {
        CleanupDefaultBranchLookup { [self] _, _ in
            lock.withLock { calls += 1 }
            return answer
        }
    }
}
