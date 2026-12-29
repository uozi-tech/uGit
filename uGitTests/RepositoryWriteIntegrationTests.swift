import Foundation
import Testing
import GitKit
@testable import uGit

/// App 层写操作的胶水：`RepositoryModel` 驱动真实 git（临时仓库，隔离用户配置）。
@Suite("RepositoryModel 写操作（真实 git）", .serialized)
@MainActor
struct RepositoryWriteIntegrationTests {
    /// 临时目录里的工作区 + 隔离的 HOME / 全局配置。
    final class Sandbox {
        let root: URL
        let repo: URL
        let environment: [String: String]
        let runner: GitRunner

        init() throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("uGitAppTests-\(UUID().uuidString)")
            root = base.resolvingSymlinksInPath()
            repo = root.appendingPathComponent("repo", isDirectory: true)
            let home = root.appendingPathComponent("home", isDirectory: true)
            try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            environment = [
                "HOME": home.path,
                "XDG_CONFIG_HOME": home.appendingPathComponent(".config").path,
                "GIT_CONFIG_GLOBAL": "/dev/null",
                "GIT_CONFIG_NOSYSTEM": "1",
                "GIT_AUTHOR_NAME": "uGit Tests", "GIT_AUTHOR_EMAIL": "tests@ugit.invalid",
                "GIT_COMMITTER_NAME": "uGit Tests", "GIT_COMMITTER_EMAIL": "tests@ugit.invalid",
            ]
            runner = GitRunner(environment: environment)
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        @discardableResult
        func git(_ arguments: String..., in directory: URL? = nil) async throws -> String {
            try await runner.run(arguments, in: directory ?? repo).trimmedStdout
        }

        func write(_ path: String, _ text: String) throws {
            let url = repo.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: url, atomically: true, encoding: .utf8)
        }

        func read(_ path: String) throws -> String {
            try String(contentsOf: repo.appendingPathComponent(path), encoding: .utf8)
        }

        func makeModel() -> RepositoryModel {
            let environment = GitEnvironment(defaults: UserDefaults(suiteName: "uGitTests-\(UUID().uuidString)")!)
            environment.additionalEnvironment = self.environment
            let broker = CredentialBroker(store: InMemoryCredentialStore(), helperPath: nil)
            return RepositoryModel(root: repo, environment: environment, credentials: broker)
        }
    }

    /// 等条件成立（最多 10 秒）。
    private func waitUntil(_ what: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            if ContinuousClock.now > deadline {
                Issue.record("timed out waiting for \(what)")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    private func waitIdle(_ model: RepositoryModel) async throws {
        try await waitUntil("activity to finish") { model.activity == nil }
        if let alert = model.alert { Issue.record("unexpected alert: \(alert.title) \(alert.message) \(alert.detail ?? "")") }
    }

    @Test("按行暂存 → 提交（带共同作者）→ 带着改动切分支")
    func stageCommitSwitch() async throws {
        let sandbox = try Sandbox()
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try sandbox.write("f.txt", "a\nb\nc\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "init")
        try await sandbox.git("branch", "other")
        try sandbox.write("f.txt", "A\nb\nC\n")

        let model = sandbox.makeModel()
        await model.start()
        defer { model.stop() }
        try await waitUntil("status") { model.changes.sections.contains { $0.kind == .unstaged } }

        let item = try #require(model.changes.sections.first { $0.kind == .unstaged }?.items.first)
        model.changes.select(item, repository: model.root, client: model.client)
        try await waitUntil("diff") {
            if case .loaded(.text) = model.changes.diff.state { return true }
            return false
        }
        guard case .loaded(.text(let layout)) = model.changes.diff.state else { return }
        // 只暂存 a → A 这一对。
        let ids = Set(layout.file.allChangeLineIDs.filter { id in
            layout.file.hunks[id.hunk].lines[id.line].text.lowercased() == "a"
        })
        model.applyLines(ids, action: .stage)
        try await waitIdle(model)
        #expect(try await sandbox.git("show", ":f.txt") == "A\nb\nc")

        // 提交：标题 + 共同作者。
        try await waitUntil("staged section") { model.changes.sections.contains { $0.kind == .staged } }
        model.changes.draft.summary = "改首行"
        model.changes.draft.coAuthors = [GitCoAuthor(name: "Co", email: "co@example.com")]
        #expect(model.canCommit)
        model.commit()
        try await waitIdle(model)
        #expect(model.changes.draft.isEmpty)
        let message = try await sandbox.git("log", "-1", "--format=%B")
        #expect(message == "改首行\n\nCo-authored-by: Co <co@example.com>")

        // 还剩 c → C 未暂存：带着它切到 other。
        try await waitUntil("refresh") { model.hasLocalChanges && model.status?.branch.oid != nil }
        model.switchBranch(to: .local("other"), changes: .bring)
        try await waitIdle(model)
        #expect(try await sandbox.git("symbolic-ref", "--short", "HEAD") == "other")
        #expect(try sandbox.read("f.txt") == "a\nb\nC\n")
        #expect(try await sandbox.git("stash", "list").isEmpty)
    }

    @Test("发布分支（push -u）后有上游；同步按钮的主操作随 ahead / behind 变化")
    func publishAndSyncAction() async throws {
        let sandbox = try Sandbox()
        let bare = sandbox.root.appendingPathComponent("remote.git", isDirectory: true)
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        try await sandbox.git("init", "--quiet", "--bare", "--initial-branch=main", in: bare)
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try await sandbox.git("remote", "add", "origin", bare.path)
        try sandbox.write("a.txt", "1\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "init")

        let model = sandbox.makeModel()
        await model.start()
        defer { model.stop() }
        try await waitUntil("remotes") { !model.remotes.isEmpty && model.status != nil }
        #expect(model.syncAction == .publish(remote: "origin"))

        model.push(force: false)
        try await waitIdle(model)
        try await waitUntil("upstream") { model.upstreamTarget != nil }
        #expect(model.upstreamTarget?.remote == "origin")
        #expect(model.upstreamTarget?.branch == "main")
        #expect(model.syncAction == .fetch)

        try sandbox.write("a.txt", "2\n")
        try await sandbox.git("commit", "--quiet", "-am", "second")
        model.refreshNow()
        try await waitUntil("ahead") { model.syncAction == .push(ahead: 1) }
        model.performSync(.push(ahead: 1))
        try await waitIdle(model)
        try await waitUntil("in sync") { model.syncAction == .fetch }
        model.fetch()
        try await waitIdle(model)
        #expect(model.lastFetchedAt != nil)
    }

    @Test("分叉：别人推了新提交时主按钮是「拉取 ↓n ↑m」；amend 已推送的提交后推荐强制推送")
    func divergedSyncAction() async throws {
        let sandbox = try Sandbox()
        let bare = sandbox.root.appendingPathComponent("remote.git", isDirectory: true)
        try FileManager.default.createDirectory(at: bare, withIntermediateDirectories: true)
        try await sandbox.git("init", "--quiet", "--bare", "--initial-branch=main", in: bare)
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try await sandbox.git("remote", "add", "origin", bare.path)
        try sandbox.write("a.txt", "1\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "init")
        try await sandbox.git("push", "--quiet", "-u", "origin", "main")

        // 另一个克隆往远端推一个提交，本地也提交一个：分叉，但不是本地改写造成的。
        let other = sandbox.root.appendingPathComponent("other", isDirectory: true)
        try await sandbox.git("clone", "--quiet", bare.path, other.path, in: sandbox.root)
        try "theirs\n".write(to: other.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await sandbox.git("add", "--all", in: other)
        try await sandbox.git("commit", "--quiet", "-m", "theirs", in: other)
        try await sandbox.git("push", "--quiet", "origin", "main", in: other)
        try sandbox.write("a.txt", "2\n")
        try await sandbox.git("commit", "--quiet", "-am", "ours")
        try await sandbox.git("fetch", "--quiet", "origin")

        let model = sandbox.makeModel()
        await model.start()
        defer { model.stop() }
        try await waitUntil("diverged") { model.syncAction == .pull(behind: 1, ahead: 1) }
        #expect(model.forcePushState == .available)

        // 回到远端的状态再改写已推送的提交：上游 tip 曾是本地分支的 tip（在 reflog 里），推荐强推。
        try await sandbox.git("reset", "--quiet", "--hard", "origin/main")
        try sandbox.write("b.txt", "theirs amended\n")
        try await sandbox.git("commit", "--quiet", "--amend", "-am", "theirs (amended)")
        model.refreshNow()
        try await waitUntil("force push recommended") { model.syncAction == .forcePush(ahead: 1) }
        #expect(model.forcePushState == .recommended)

        // 主按钮走确认框；确认后 --force-with-lease 推上去，回到同步。
        model.performSync(.forcePush(ahead: 1))
        let confirmation = try #require(model.confirmation)
        model.confirmation = nil
        confirmation.action()
        try await waitIdle(model)
        try await waitUntil("in sync after force push") { model.syncAction == .fetch }
        #expect(model.forcePushState == .notAvailable)
        #expect(try await sandbox.git("rev-parse", "main") == sandbox.git("rev-parse", "main", in: bare))
    }

    @Test("分支菜单：选分支对话框的预览、从默认分支更新、删除当前分支先切到默认分支")
    func branchMenuOperations() async throws {
        let sandbox = try Sandbox()
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try sandbox.write("a.txt", "base\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "base")
        try await sandbox.git("switch", "--quiet", "-c", "feature")
        try sandbox.write("f.txt", "feature\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "feature")
        try await sandbox.git("switch", "--quiet", "main")
        try sandbox.write("m.txt", "main 1\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "main 1")
        try sandbox.write("m.txt", "main 2\n")
        try await sandbox.git("commit", "--quiet", "-am", "main 2")
        try await sandbox.git("switch", "--quiet", "feature")

        let model = sandbox.makeModel()
        await model.start()
        defer { model.stop() }
        try await waitUntil("branches") { model.currentBranchName == "feature" && model.branches.count == 2 }
        let main = try #require(model.branches.first { $0.name == "main" })

        // 分支页右键 / 菜单都先进对话框（预选目标），不直接执行。
        model.chooseBranch(for: .merge, preselected: main)
        #expect(model.branchDialog == .chooseBranch(.merge, preselected: main))
        model.branchDialog = nil
        let preview = try await model.branchPreview(.merge, target: main)
        #expect(preview == GitBranchPreview(ahead: 1, behind: 2, mergeability: .clean))
        #expect(BranchOperationSummary.describe(.merge, preview: preview, current: "feature", target: "main").text == "将把 2 个提交合并进 feature，不会有冲突")

        // 从默认分支更新：把 main 合并进 feature。
        #expect(model.defaultBranch(hostingDefault: nil)?.name == "main")
        model.updateFromDefaultBranch(hostingDefault: nil)
        try await waitIdle(model)
        #expect(try sandbox.read("m.txt") == "main 2\n")
        #expect(try await sandbox.git("rev-list", "--count", "--merges", "HEAD") == "1")

        // 删除当前分支：先切到 main，再删（-D，feature 的合并提交没进 main）。
        try await waitUntil("refreshed") { model.headBranch?.name == "feature" && model.status?.branch.oid == model.headBranch?.sha }
        let feature = try #require(model.headBranch)
        model.deleteBranch(feature, force: true, alsoRemote: false, switchingTo: main)
        try await waitIdle(model)
        #expect(try await sandbox.git("symbolic-ref", "--short", "HEAD") == "main")
        #expect(try await sandbox.git("branch", "--list", "feature").isEmpty)
        try await waitUntil("on main") { model.currentBranchName == "main" }
        // 当前就是默认分支：不能「从默认分支更新」。
        #expect(!model.isDistinctFromCurrent(try #require(model.defaultBranch(hostingDefault: nil))))
    }

    @Test("批量删除分支：当前分支跳过，没合并的留下并报告，远端分支一起删")
    func deleteManyBranches() async throws {
        let sandbox = try Sandbox()
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try sandbox.write("a.txt", "a\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "base")
        for name in ["merged1", "merged2"] { try await sandbox.git("branch", name) }
        try await sandbox.git("switch", "--quiet", "-c", "unmerged")
        try await sandbox.git("commit", "--quiet", "--allow-empty", "-m", "extra")
        try await sandbox.git("switch", "--quiet", "main")
        let bare = sandbox.root.appendingPathComponent("remote.git").path
        try await sandbox.git("init", "--quiet", "--bare", bare)
        try await sandbox.git("remote", "add", "origin", bare)
        try await sandbox.git("push", "--quiet", "origin", "main", "merged1", "merged2")

        let model = sandbox.makeModel()
        await model.start()
        defer { model.stop() }
        try await waitUntil("branches") { model.branches.count == 7 && !model.remotes.isEmpty }
        let targets = model.branches.filter { !($0.isRemote && $0.name == "main") }
        #expect(model.deletableBranches(targets).filter(\.isHead).isEmpty)

        model.deleteBranches(targets, force: false)
        try await waitUntil("deleted") { model.activity == nil }
        #expect(model.alert?.detail?.hasPrefix("unmerged\n") == true)
        #expect(try await sandbox.git("branch", "--format=%(refname:short)") == "main\nunmerged")
        #expect(try await sandbox.git("ls-remote", "--heads", "origin").split(separator: "\n").count == 1)
        model.alert = nil

        try await waitUntil("refreshed") { model.branches.count == 3 }
        model.deleteBranches(model.branches.filter { $0.name == "unmerged" }, force: true)
        try await waitIdle(model)
        #expect(try await sandbox.git("branch", "--format=%(refname:short)") == "main")
    }

    @Test("合并冲突：状态条状态、选一边解决、提交合并")
    func mergeConflictFlow() async throws {
        let sandbox = try Sandbox()
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try sandbox.write("c.txt", "base\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "base")
        try await sandbox.git("switch", "--quiet", "-c", "feature")
        try sandbox.write("c.txt", "theirs\n")
        try await sandbox.git("commit", "--quiet", "-am", "theirs")
        try await sandbox.git("switch", "--quiet", "main")
        try sandbox.write("c.txt", "ours\n")
        try await sandbox.git("commit", "--quiet", "-am", "ours")

        let model = sandbox.makeModel()
        await model.start()
        defer { model.stop() }
        try await waitUntil("branches") { model.branches.contains { $0.name == "feature" } }
        let feature = try #require(model.branches.first { $0.name == "feature" && !$0.isRemote })
        model.merge(feature)
        try await waitIdle(model)
        try await waitUntil("merge state") { model.operationState?.kind == .merge }
        #expect(model.changes.draft.summary.contains("feature"))
        let conflict = try #require(model.changes.sections.first { $0.kind == .conflicted }?.items.first)

        model.resolveConflict(conflict, side: .theirs)
        try await waitIdle(model)
        try await waitUntil("resolved") { !model.changes.sections.contains { $0.kind == .conflicted } }
        #expect(try sandbox.read("c.txt") == "theirs\n")

        model.continueOperation()
        try await waitIdle(model)
        try await waitUntil("merge finished") { model.operationState == nil }
        #expect(try await sandbox.git("rev-list", "--count", "--merges", "HEAD") == "1")
    }

    // MARK: - 冲突标记感知（Q30）

    /// main 与 feature 各改 `c.txt` 的两处、`d.txt` 的一处，打开模型后合并 feature 停在冲突上（共 3 处冲突）。
    private func startConflictedMerge(_ sandbox: Sandbox) async throws -> RepositoryModel {
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try sandbox.write("c.txt", "1\nbase\n2\n3\n4\n5\n6\nbase\n7\n")
        try sandbox.write("d.txt", "base\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "base")
        try await sandbox.git("switch", "--quiet", "-c", "feature")
        try sandbox.write("c.txt", "1\ntheirs\n2\n3\n4\n5\n6\ntheirs\n7\n")
        try sandbox.write("d.txt", "theirs\n")
        try await sandbox.git("commit", "--quiet", "-am", "theirs")
        try await sandbox.git("switch", "--quiet", "main")
        try sandbox.write("c.txt", "1\nours\n2\n3\n4\n5\n6\nours\n7\n")
        try sandbox.write("d.txt", "ours\n")
        try await sandbox.git("commit", "--quiet", "-am", "ours")

        let model = sandbox.makeModel()
        await model.start()
        try await waitUntil("branches") { model.branches.contains { $0.name == "feature" } }
        let feature = try #require(model.branches.first { $0.name == "feature" && !$0.isRemote })
        model.merge(feature)
        try await waitIdle(model)
        try await waitUntil("merge state") { model.operationState?.kind == .merge }
        return model
    }

    @Test("冲突标记：外部改文件后进度自动更新（不手动刷新），「继续」先自动暂存再提交合并")
    func conflictMarkersDriveContinue() async throws {
        let sandbox = try Sandbox()
        let model = try await startConflictedMerge(sandbox)
        defer { model.stop() }

        try await waitUntil("markers counted") { model.changes.conflictSummary.regions == 3 }
        #expect(model.changes.conflictProgress(for: "c.txt") == .markers(2))
        #expect(model.changes.conflictProgress(for: "d.txt") == .markers(1))
        #expect(model.changes.conflictSummary.bannerText == "还有 2 个文件 · 3 处冲突")
        #expect(!model.canContinueOperation)
        #expect(!model.canCommit)
        // 还有标记时按「继续」不执行，只提示原因。
        model.continueOperation()
        #expect(model.activity == nil)
        #expect(model.operationState?.kind == .merge)

        // 像外部编辑器一样直接写文件：只靠 FSEvents → status 刷新 → 重数。
        try sandbox.write("c.txt", "1\nours\n2\n3\n4\n5\n6\ntheirs\n7\n")
        try await waitUntil("c.txt resolved") { model.changes.conflictProgress(for: "c.txt") == .markers(0) }
        #expect(model.changes.conflictSummary.bannerText == "还有 1 个文件 · 1 处冲突")
        #expect(!model.canContinueOperation)
        try sandbox.write("d.txt", "both\n")
        try await waitUntil("all resolved") { model.canContinueOperation }
        #expect(model.changes.conflictSummary.bannerText == "冲突已全部解决，可以继续")
        #expect(Set(model.changes.conflictSummary.readyPaths) == ["c.txt", "d.txt"])
        // 两个文件都还是未合并：没人手动「标记为已解决」。
        #expect(model.changes.sections.first { $0.kind == .conflicted }?.items.count == 2)

        model.continueOperation()
        try await waitIdle(model)
        try await waitUntil("merge finished") { model.operationState == nil }
        #expect(try await sandbox.git("rev-list", "--count", "--merges", "HEAD") == "1")
        #expect(try await sandbox.git("show", "HEAD:d.txt") == "both")
        #expect(try await sandbox.git("status", "--porcelain").isEmpty)
    }

    @Test("冲突标记：合并中从提交框提交，标记已清掉的文件先自动暂存")
    func conflictMarkersCommitFromEditor() async throws {
        let sandbox = try Sandbox()
        let model = try await startConflictedMerge(sandbox)
        defer { model.stop() }
        try await waitUntil("markers counted") { model.changes.conflictSummary.regions == 3 }

        try sandbox.write("c.txt", "1\nours\n2\n3\n4\n5\n6\nours\n7\n")
        try sandbox.write("d.txt", "ours\n")
        try await waitUntil("all resolved") { model.changes.conflictSummary.allReady }
        #expect(model.changes.draft.summary.contains("feature"))
        #expect(model.canCommit)

        model.commit()
        try await waitIdle(model)
        try await waitUntil("merge committed") { model.operationState == nil }
        #expect(try await sandbox.git("rev-list", "--count", "--merges", "HEAD") == "1")
        #expect(try await sandbox.git("status", "--porcelain").isEmpty)
    }

    @Test("冲突标记：还有标记时「标记为已解决」先确认，确认后照样暂存")
    func markResolvedWithMarkersAsksFirst() async throws {
        let sandbox = try Sandbox()
        let model = try await startConflictedMerge(sandbox)
        defer { model.stop() }
        try await waitUntil("markers counted") { model.changes.conflictSummary.regions == 3 }
        let item = try #require(model.changes.sections.first { $0.kind == .conflicted }?.items.first { $0.path == "c.txt" })

        model.markResolved([item])
        let confirmation = try #require(model.confirmation)
        #expect(confirmation.title == "文件里还有 2 处冲突标记，仍标记为已解决？")
        #expect(model.activity == nil)
        model.confirmation = nil
        confirmation.action()
        try await waitIdle(model)
        try await waitUntil("c.txt staged") {
            model.changes.sections.first { $0.kind == .conflicted }?.items.map(\.path) == ["d.txt"]
        }
        #expect(model.changes.conflictSummary.bannerText == "还有 1 个文件 · 1 处冲突")

        // 标记清掉的文件直接标记，不再确认。
        try sandbox.write("d.txt", "ours\n")
        try await waitUntil("d.txt ready") { model.changes.conflictProgress(for: "d.txt") == .markers(0) }
        let ready = try #require(model.changes.sections.first { $0.kind == .conflicted }?.items.first)
        model.markResolved([ready])
        #expect(model.confirmation == nil)
        try await waitIdle(model)
        try await waitUntil("no conflicts") { !model.changes.sections.contains { $0.kind == .conflicted } }
    }

    @Test("冲突标记：一边删除的冲突没有标记可数，要手动处理，「继续」不可用")
    func deleteModifyConflictNeedsDecision() async throws {
        let sandbox = try Sandbox()
        try await sandbox.git("init", "--quiet", "--initial-branch=main")
        try sandbox.write("gone.txt", "base\n")
        try await sandbox.git("add", "--all")
        try await sandbox.git("commit", "--quiet", "-m", "base")
        try await sandbox.git("switch", "--quiet", "-c", "feature")
        try await sandbox.git("rm", "--quiet", "gone.txt")
        try await sandbox.git("commit", "--quiet", "-m", "delete")
        try await sandbox.git("switch", "--quiet", "main")
        try sandbox.write("gone.txt", "ours\n")
        try await sandbox.git("commit", "--quiet", "-am", "modify")

        let model = sandbox.makeModel()
        await model.start()
        defer { model.stop() }
        try await waitUntil("branches") { model.branches.contains { $0.name == "feature" } }
        model.merge(try #require(model.branches.first { $0.name == "feature" && !$0.isRemote }))
        try await waitIdle(model)
        try await waitUntil("conflict") { model.changes.conflictSummary.files == 1 }
        #expect(model.changes.conflictProgress(for: "gone.txt") == .manual)
        #expect(model.changes.conflictSummary.bannerText == "还有 1 个文件需要处理")
        #expect(!model.canContinueOperation)
    }
}
