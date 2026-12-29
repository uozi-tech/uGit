import Foundation
import GitKit
import Testing
import UControlKit
@testable import uGit

/// `cleanup-apply` / `cleanup-log` / `cleanup-undo`（docs/branch-cleanup.md §3、§5）：复核、审阅面板、
/// 归档、清理记录与恢复。执行原语本身在 GitKit 的 `GitCleanupApplyTests`。
@Suite("命令行 cleanup-apply", .serialized)
@MainActor
struct ControlCleanupApplyTests {
    /// 仓库里：`done` 已合并（safe），`wip` 有独有提交（keep），`project-wt` 是干净的 linked worktree（分支 `parked`），
    /// `project-dirty` 是分离在 main 上、带未提交改动与未跟踪文件的工作树（review）。
    private struct Prepared {
        var clean: URL
        var dirty: URL
    }

    private func prepare(_ harness: ControlHarness) async throws -> Prepared {
        harness.enable(writes: true)
        let fixture = harness.fixture
        let repo = harness.repository
        try await fixture.git("switch", "--quiet", "-c", "done", in: repo)
        try await fixture.commit(["done.txt": "d\n"], message: "done change", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        try await fixture.git("merge", "--quiet", "--no-ff", "--no-edit", "done", in: repo)
        try await fixture.git("switch", "--quiet", "-c", "wip", in: repo)
        try await fixture.commit(["wip.txt": "w\n"], message: "wip change", in: repo)
        try await fixture.git("switch", "--quiet", "main", in: repo)
        let clean = fixture.scratch.appendingPathComponent("project-wt", isDirectory: true)
        try await fixture.git("worktree", "add", "--quiet", "-b", "parked", clean.path, in: repo)
        let dirty = fixture.scratch.appendingPathComponent("project-dirty", isDirectory: true)
        try await fixture.git("worktree", "add", "--quiet", "--detach", dirty.path, "main", in: repo)
        try "edited\n".write(to: dirty.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: dirty.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try "draft\n".write(to: dirty.appendingPathComponent("notes/new.txt"), atomically: true, encoding: .utf8)
        return Prepared(clean: clean, dirty: dirty)
    }

    private func scan(_ harness: ControlHarness) async throws -> ControlCleanupRepository {
        let response = await harness.send(ControlRequest(id: "scan", action: .cleanupScan, repository: harness.path))
        return try #require(response.cleanup?.repositories.first)
    }

    private func selection(_ repository: ControlCleanupRepository, _ id: String) throws -> ControlCleanupSelection {
        let item = try #require(repository.items.first { $0.id == id }, "\(id)")
        return ControlCleanupSelection(repository: repository.path, base: repository.base, id: item.id, token: item.token)
    }

    private func worktreeID(_ repository: ControlCleanupRepository, _ url: URL) throws -> String {
        let item = try #require(repository.items.first {
            $0.kind == "worktree" && GitClient.canonicalPath($0.path ?? "") == GitClient.canonicalPath(url.path)
        })
        return item.id
    }

    private func apply(_ harness: ControlHarness, _ selections: [ControlCleanupSelection]) async -> ControlResponse {
        await harness.send(ControlRequest(id: "apply", action: .cleanupApply, repository: harness.path, timeout: 30,
                                          cleanupItems: selections))
    }

    private func branchExists(_ harness: ControlHarness, _ name: String) async throws -> Bool {
        try await !harness.git("branch", "--list", name).isEmpty
    }

    private func result(_ response: ControlResponse, _ id: String) throws -> ControlCleanupResult {
        try #require(response.cleanupApply?.results.first { $0.id == id }, "\(id)")
    }

    @Test("全是「可清理」且允许免确认：不弹面板直接删，写清理记录，undo 按记录恢复")
    func autoApplySafeAndUndo() async throws {
        let harness = try await ControlHarness()
        _ = try await prepare(harness)
        harness.autoApplySafe = true
        let repository = try await scan(harness)
        let sha = try #require(repository.items.first { $0.id == "branch:refs/heads/done" }?.sha)

        let response = await apply(harness, [try selection(repository, "branch:refs/heads/done")])
        #expect(response.ok, "\(response.message)")
        #expect(response.code == "applied")
        #expect(response.cleanupApply?.reviewed == false)
        let deleted = try result(response, "branch:refs/heads/done")
        #expect(deleted.status == "deleted")
        #expect(deleted.sha == sha)
        #expect(try await !branchExists(harness, "done"))
        #expect(harness.cleanups.pending.isEmpty)

        let log = await harness.send(ControlRequest(id: "log", action: .cleanupLog, repository: harness.path))
        let entry = try #require(log.cleanupLog?.first)
        #expect(entry.id == deleted.logEntry)
        #expect(entry.kind == "branch")
        #expect(entry.name == "done")
        #expect(entry.sha == sha)
        #expect(entry.reasons == ["merged_ancestor"])

        let undo = await harness.send(ControlRequest(id: "undo", action: .cleanupUndo, entries: [entry.id]))
        #expect(undo.cleanupApply?.results.first?.status == "restored", "\(undo)")
        #expect(try await harness.git("rev-parse", "done") == sha)
        let again = await harness.send(ControlRequest(id: "undo2", action: .cleanupUndo, entries: [entry.id]))
        #expect(again.cleanupApply?.results.first?.status == "refused")
        #expect(harness.cleanupStore.entries().first?.restoredAt != nil)
    }

    @Test("带 requireReview：即使允许免确认，「可清理」项也要弹面板，取消后什么都不删")
    func requireReviewOverridesAutoApply() async throws {
        let harness = try await ControlHarness()
        _ = try await prepare(harness)
        harness.autoApplySafe = true
        let ping = await harness.send(ControlRequest(id: "ping", action: .ping))
        #expect(ping.app?.capabilities?.contains("cleanup-require-review") == true)
        let repository = try await scan(harness)
        let selections = [try selection(repository, "branch:refs/heads/done")]

        let task = Task {
            await harness.send(ControlRequest(id: "apply", action: .cleanupApply, repository: harness.path, timeout: 30,
                                              cleanupItems: selections, requireReview: true))
        }
        let pending = try #require(await harness.waitForPendingCleanup())
        #expect(try await branchExists(harness, "done"))
        harness.cleanups.reject(pending.id)
        let response = await task.value
        #expect(response.code == "cleanup_rejected")
        #expect(response.cleanupApply?.reviewed == true)
        #expect(try await branchExists(harness, "done"))
    }

    @Test("默认弹审阅：只删勾选的项，工作树先删、它检出的分支随后删，没勾的报 skipped")
    func reviewPanelSelection() async throws {
        let harness = try await ControlHarness()
        let prepared = try await prepare(harness)
        let repository = try await scan(harness)
        let worktree = try worktreeID(repository, prepared.clean)
        let selections = [
            try selection(repository, "branch:refs/heads/done"),
            try selection(repository, worktree),
            try selection(repository, "branch:refs/heads/parked"),
        ]

        let task = Task { await apply(harness, selections) }
        let pending = try #require(await harness.waitForPendingCleanup())
        #expect(pending.items.map(\.item.id) == selections.map(\.id))
        #expect(pending.items.first?.item.verdict == "safe")
        let keep = Set(pending.items.filter { $0.item.id != "branch:refs/heads/done" }.map(\.id))
        harness.cleanups.approve(pending.id, selected: keep)
        let response = await task.value

        #expect(response.ok, "\(response.message)")
        #expect(response.cleanupApply?.reviewed == true)
        #expect(try result(response, "branch:refs/heads/done").status == "skipped")
        #expect(try result(response, worktree).status == "deleted")
        #expect(try result(response, "branch:refs/heads/parked").status == "deleted")
        #expect(!FileManager.default.fileExists(atPath: prepared.clean.path))
        #expect(try await branchExists(harness, "done"))
        #expect(try await !branchExists(harness, "parked"))
        #expect(try await !harness.git("worktree", "list").contains("project-wt"))

        // 面板没有随「清理」消失：执行完换成结果汇总，与命令行收到的结果一致，点「完成」才关。
        let panel = try #require(harness.cleanups.sessions.first { $0.id == pending.id })
        guard case .finished(let summary) = panel.phase else {
            Issue.record("面板应停在「已完成」，实际 \(panel.phase)")
            return
        }
        #expect(summary.deleted == 2)
        #expect(summary.branches == 1)
        #expect(summary.worktrees == 1)
        #expect(summary.skipped == 1)
        #expect(summary.problemCount == 0)
        #expect(summary.logEntries.count == 1)
        let doneKey = try #require(pending.items.first { $0.item.id == "branch:refs/heads/done" }?.id)
        #expect(summary.outcomes[doneKey] == .skipped)
        #expect(pending.items.filter { $0.id != doneKey }.allSatisfy { summary.outcomes[$0.id] == .deleted })
        #expect(CleanupReviewText.headline(summary) == "已清理 2 项（分支 1、工作树 1）")
        #expect(harness.cleanups.pending.isEmpty, "已完成的面板不再算「等待确认」，下一次 cleanup apply 不会被 cleanup_pending 挡住")
        #expect(harness.cleanups.applyProgress[pending.id] == nil)
        #expect(!harness.cleanups.holdsRelaunch)
        harness.cleanups.dismiss(pending.id)
        #expect(harness.cleanups.sessions.isEmpty)
    }

    @Test("用户取消：cleanup_rejected，什么都不删")
    func rejected() async throws {
        let harness = try await ControlHarness()
        _ = try await prepare(harness)
        let repository = try await scan(harness)
        let done = try selection(repository, "branch:refs/heads/done")
        let task = Task { await apply(harness, [done]) }
        let pending = try #require(await harness.waitForPendingCleanup())
        harness.cleanups.reject(pending.id)
        let response = await task.value
        #expect(harness.cleanups.sessions.isEmpty, "取消直接关面板，不留结果页")
        #expect(response.code == "cleanup_rejected")
        #expect(response.cleanupApply?.decision == "rejected")
        #expect(try result(response, "branch:refs/heads/done").status == "skipped")
        #expect(try await branchExists(harness, "done"))
        #expect(harness.cleanupStore.entries().isEmpty)
    }

    @Test("复核：保留项、过期 token、找不到的项、没带上工作树的检出分支直接给结果，不弹面板")
    func verification() async throws {
        let harness = try await ControlHarness()
        _ = try await prepare(harness)
        let repository = try await scan(harness)
        var stale = try selection(repository, "branch:refs/heads/done")
        stale.token = "0000000000000000"
        let response = await apply(harness, [
            try selection(repository, "branch:refs/heads/wip"),
            stale,
            ControlCleanupSelection(repository: repository.path, id: "branch:refs/heads/nope", token: "x"),
            try selection(repository, "branch:refs/heads/parked"),
        ])
        #expect(response.code == "nothing")
        #expect(response.cleanupApply?.decision == "nothing")
        #expect(try result(response, "branch:refs/heads/wip").status == "refused")
        #expect(try result(response, "branch:refs/heads/done").status == "stale")
        #expect(try result(response, "branch:refs/heads/nope").status == "missing")
        let parked = try result(response, "branch:refs/heads/parked")
        #expect(parked.status == "refused")
        #expect(parked.message?.contains("工作树") == true)
        #expect(harness.cleanups.pending.isEmpty)
        #expect(try await branchExists(harness, "done"))
    }

    @Test("等用户确认期间分支又动了：执行前重扫复核，报 stale 不删")
    func staleAfterApproval() async throws {
        let harness = try await ControlHarness()
        _ = try await prepare(harness)
        let repository = try await scan(harness)
        let done = try selection(repository, "branch:refs/heads/done")
        let task = Task { await apply(harness, [done]) }
        let pending = try #require(await harness.waitForPendingCleanup())
        try await harness.git("branch", "-f", "done", "wip")
        harness.cleanups.approve(pending.id, selected: Set(pending.items.map(\.id)))
        let response = await task.value
        #expect(try result(response, "branch:refs/heads/done").status == "stale")
        #expect(try await branchExists(harness, "done"))
    }

    @Test("需确认的工作树：未提交改动与未跟踪文件先归档（补丁 + 文件 + 恢复说明），再删目录")
    func archiveDirtyWorktree() async throws {
        let harness = try await ControlHarness()
        let prepared = try await prepare(harness)
        let repository = try await scan(harness)
        let id = try worktreeID(repository, prepared.dirty)
        let dirty = try #require(repository.items.first { $0.id == id })
        #expect(dirty.verdict == "review")
        #expect(dirty.reasons.contains("uncommitted_unlanded"))

        harness.autoApplySafe = true  // review 项照旧要确认
        let chosen = try selection(repository, id)
        let task = Task { await apply(harness, [chosen]) }
        let pending = try #require(await harness.waitForPendingCleanup())
        harness.cleanups.approve(pending.id, selected: Set(pending.items.map(\.id)))
        let response = await task.value

        let removed = try result(response, id)
        #expect(removed.status == "deleted", "\(removed)")
        let archive = URL(fileURLWithPath: try #require(removed.archive), isDirectory: true)
        #expect(archive.path.hasPrefix(harness.cleanupStore.directory.path))
        let patch = try String(contentsOf: archive.appendingPathComponent("changes.patch"), encoding: .utf8)
        #expect(patch.contains("+edited"))
        #expect(try String(contentsOf: archive.appendingPathComponent("untracked/notes/new.txt"), encoding: .utf8) == "draft\n")
        #expect(try String(contentsOf: archive.appendingPathComponent("README.txt"), encoding: .utf8).contains("git apply"))
        #expect(!FileManager.default.fileExists(atPath: prepared.dirty.path))

        let entry = try #require(harness.cleanupStore.entries().first)
        #expect(entry.kind == "worktree")
        #expect(entry.archive == archive.path)
        let undo = await harness.send(ControlRequest(id: "undo", action: .cleanupUndo, entries: [entry.id]))
        #expect(undo.cleanupApply?.results.first?.status == "unsupported")
        #expect(undo.cleanupApply?.results.first?.message?.contains(archive.path) == true)
    }

    @Test("孤儿历史（需确认）：删前打 bundle 放进归档，记录里留着 bundle 位置")
    func orphanBundle() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        try await harness.git("switch", "--quiet", "--orphan", "split")
        try harness.write("s.txt", "s\n")
        try await harness.git("add", "s.txt")
        try await harness.fixture.git("commit", "--quiet", "-m", "split root", in: harness.repository)
        try await harness.git("switch", "--quiet", "main")
        let repository = try await scan(harness)
        let split = try #require(repository.items.first { $0.id == "branch:refs/heads/split" })
        #expect(split.verdict == "review")
        #expect(split.reasons.contains("orphan_history"))

        let chosen = try selection(repository, split.id)
        let task = Task { await apply(harness, [chosen]) }
        let pending = try #require(await harness.waitForPendingCleanup())
        harness.cleanups.approve(pending.id, selected: Set(pending.items.map(\.id)))
        let removed = try result(await task.value, split.id)
        #expect(removed.status == "deleted", "\(removed)")
        let bundle = try #require(removed.archive)
        #expect(bundle.hasSuffix("split.bundle"))
        #expect(try await harness.git("bundle", "list-heads", bundle).contains("refs/heads/split"))
        #expect(try await !branchExists(harness, "split"))
        #expect(harness.cleanupStore.entries().first?.archive == bundle)
    }

    @Test("远端分支：只清「可清理」的，经 --force-with-lease 从远端删；记录能把它推回去")
    func remoteBranches() async throws {
        let harness = try await ControlHarness()
        _ = try await prepare(harness)
        let origin = try harness.fixture.makeDirectory("origin.git")
        try await harness.fixture.git("init", "--quiet", "--bare", "--initial-branch=main", in: origin)
        try await harness.git("remote", "add", "origin", origin.path)
        try await harness.git("push", "--quiet", "origin", "main", "done")
        try await harness.git("switch", "--quiet", "--orphan", "split")
        try harness.write("s.txt", "s\n")
        try await harness.git("add", "s.txt")
        try await harness.fixture.git("commit", "--quiet", "-m", "split", in: harness.repository)
        try await harness.git("push", "--quiet", "origin", "split")
        try await harness.git("switch", "--quiet", "-f", "main")
        let doneSHA = try await harness.git("rev-parse", "done")

        let response = await harness.send(ControlRequest(id: "scan", action: .cleanupScan, repository: harness.path, includeRemote: true))
        let repository = try #require(response.cleanup?.repositories.first)
        #expect(repository.base == "origin/main")
        let remoteDone = try #require(repository.items.first { $0.id == "branch:refs/remotes/origin/done" })
        #expect(remoteDone.verdict == "safe")
        #expect(repository.items.first { $0.id == "branch:refs/remotes/origin/split" }?.verdict == "review")

        harness.autoApplySafe = true
        let applied = await apply(harness, [
            try selection(repository, "branch:refs/remotes/origin/done"),
            try selection(repository, "branch:refs/remotes/origin/split"),
        ])
        #expect(try result(applied, "branch:refs/remotes/origin/done").status == "deleted", "\(applied)")
        #expect(try result(applied, "branch:refs/remotes/origin/split").status == "refused")
        #expect(try await harness.fixture.git("branch", "--list", "done", in: origin).isEmpty)
        #expect(try await !harness.fixture.git("branch", "--list", "split", in: origin).isEmpty)

        let entry = try #require(harness.cleanupStore.entries().first)
        #expect(entry.kind == "remote_branch")
        #expect(entry.name == "origin/done")
        #expect(entry.remote == "origin")
        let undo = await harness.send(ControlRequest(id: "undo", action: .cleanupUndo, entries: [entry.id]))
        #expect(undo.cleanupApply?.results.first?.status == "restored", "\(undo)")
        #expect(try await harness.fixture.git("rev-parse", "done", in: origin) == doneSHA)
    }

    @Test("孤儿目录：约定目录里没登记的目录列为需确认，确认后移到废纸篓；别的仓库保留")
    func orphanDirectory() async throws {
        let harness = try await ControlHarness()
        harness.enable(writes: true)
        let container = harness.repository.appendingPathComponent(".claude/worktrees", isDirectory: true)
        try FileManager.default.createDirectory(at: container.appendingPathComponent("leftover"), withIntermediateDirectories: true)
        try "notes\n".write(to: container.appendingPathComponent("leftover/notes.md"), atomically: true, encoding: .utf8)
        try await harness.fixture.git("init", "--quiet", container.appendingPathComponent("other").path, in: harness.repository)

        let repository = try await scan(harness)
        let leftover = try #require(repository.items.first { $0.kind == "directory" && ($0.path ?? "").hasSuffix("/leftover") })
        #expect(leftover.verdict == "review")
        #expect(leftover.directoryKind == "leftover")
        #expect(leftover.entryCount == 1)
        let other = try #require(repository.items.first { $0.kind == "directory" && ($0.path ?? "").hasSuffix("/other") })
        #expect(other.verdict == "keep")
        #expect(other.reasons == ["other_repository"])

        let chosen = try selection(repository, leftover.id)
        let task = Task { await apply(harness, [chosen]) }
        let pending = try #require(await harness.waitForPendingCleanup())
        #expect(pending.items.first?.item.kind == "directory")
        harness.cleanups.approve(pending.id, selected: Set(pending.items.map(\.id)))
        let removed = try result(await task.value, leftover.id)
        #expect(removed.status == "deleted", "\(removed)")
        let trashed = try #require(removed.archive)
        #expect(trashed.hasPrefix(harness.fixture.scratch.appendingPathComponent("Trash").path))
        #expect(FileManager.default.fileExists(atPath: trashed + "/notes.md"))
        #expect(!FileManager.default.fileExists(atPath: container.appendingPathComponent("leftover").path))

        let entry = try #require(harness.cleanupStore.entries().first)
        #expect(entry.kind == "directory")
        let undo = await harness.send(ControlRequest(id: "undo", action: .cleanupUndo, entries: [entry.id]))
        #expect(undo.cleanupApply?.results.first?.status == "unsupported")
        #expect(undo.cleanupApply?.results.first?.message?.contains("废纸篓") == true)
    }

    @Test("清理记录的存储：追加、恢复标记、新的在前，读不懂的行跳过；过期归档会被删")
    func store() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("cleanup-store-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = CleanupStore(directory: directory)
        func entry(_ id: String) -> CleanupStore.Entry {
            CleanupStore.Entry(id: id, date: Date(timeIntervalSince1970: 1_900_000_000), repository: "/r", repositoryTitle: "r",
                               kind: "branch", name: id, sha: "abc", verdict: "safe", reasons: ["merged_ancestor"])
        }
        try store.append([entry("a"), entry("b")])
        try Data("not json\n".utf8).append(to: store.logURL)
        try store.markRestored("a", at: Date(timeIntervalSince1970: 1_900_000_100))
        let entries = store.entries()
        #expect(entries.map(\.id) == ["b", "a"])
        #expect(entries.last?.restoredAt == Date(timeIntervalSince1970: 1_900_000_100))

        let old = store.archiveDirectory(repository: "/r", title: "r/x", date: Date(timeIntervalSince1970: 1_000_000))
        #expect(old.deletingLastPathComponent().lastPathComponent.hasPrefix("r_x-"))
        try FileManager.default.createDirectory(at: old, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1_000_000)], ofItemAtPath: old.path)
        let fresh = store.archiveDirectory(repository: "/r", title: "r/x", date: Date())
        try FileManager.default.createDirectory(at: fresh, withIntermediateDirectories: true)
        store.pruneArchives()
        #expect(!FileManager.default.fileExists(atPath: old.path))
        #expect(FileManager.default.fileExists(atPath: fresh.path))
    }
}

private extension Data {
    func append(to url: URL) throws {
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: self)
    }
}
