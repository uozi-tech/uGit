import Foundation
import GitKit
import SwiftData
import Testing
@testable import uGit

@Suite("仓库列表：工作树挂在主仓库下")
struct WorktreeGroupingTests {
    private func item(_ path: String, gitDir: String, common: String, alias: String? = nil) -> RepositoryListItem {
        RepositoryListItem(path: path, alias: alias, lastOpenedAt: nil, sortOrder: 0, remoteURL: nil, gitDirectory: gitDir, commonDirectory: common)
    }

    @Test("nested：linked worktree 紧跟在主仓库后面、缩进一级；hidden 时仍隐藏；没有主仓库的 linked 照常显示")
    func nested() {
        let main = item("/w/repo", gitDir: "/w/repo/.git", common: "/w/repo/.git")
        let b = item("/w/repo-b", gitDir: "/w/repo/.git/worktrees/b", common: "/w/repo/.git")
        let a = item("/w/repo-a", gitDir: "/w/repo/.git/worktrees/a", common: "/w/repo/.git")
        let orphan = item("/w/zz-other", gitDir: "/w/other/.git/worktrees/x", common: "/w/other/.git")
        let plain = item("/w/plain", gitDir: "/w/plain/.git", common: "/w/plain/.git")

        let nested = RepositoryGrouping.groups(for: [main, b, a, orphan, plain], worktreeDisplay: .nested)
        #expect(nested.count == 1)
        #expect(nested[0].items.map(\.item.path) == ["/w/plain", "/w/repo", "/w/repo-a", "/w/repo-b", "/w/zz-other"])
        #expect(nested[0].items.map(\.depth) == [0, 0, 1, 1, 0])

        let hidden = RepositoryGrouping.groups(for: [main, b, a, orphan, plain], worktreeDisplay: .hidden)
        #expect(hidden[0].items.map(\.item.path) == ["/w/plain", "/w/repo", "/w/zz-other"])
        #expect(hidden[0].items.allSatisfy { $0.depth == 0 })
    }

    @Test("显示方式存在私有 defaults 里，换了立刻重算分组")
    func persisted() throws {
        let fixture = try UIFixture()
        let library = fixture.library
        #expect(library.worktreeDisplay == .hidden)
        library.worktreeDisplay = .nested
        #expect(fixture.defaults.string(forKey: RepositoryLibrary.worktreeDisplayKey) == "nested")
        let reopened = RepositoryLibrary(context: fixture.container.mainContext, environment: fixture.environment, defaults: fixture.defaults)
        #expect(reopened.worktreeDisplay == .nested)
    }
}

/// 工作树页的数据与写操作（真实仓库）。
@Suite("工作树")
struct WorktreeModelTests {
    @Test("新建（新分支）→ 列表出现 → 打开即加入仓库库 → 删除后从库里移除；prune 清掉目录已删的")
    func lifecycle() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("app")
        try await fixture.commit(["a.txt": "1\n"], message: "one", in: url)
        let window = fixture.makeWindowModel()
        window.open(path: url.path)
        let repository = try #require(window.repository)
        #expect(await UIProbe.waitUntil { repository.layout != nil })
        window.selectSection(.worktrees)
        #expect(await UIProbe.waitUntil { repository.worktreesPage.hasLoaded })
        #expect(repository.worktreesPage.worktrees.count == 1)
        #expect(repository.worktreesPage.mainWorktree.map { WorktreesModel.isSame($0, as: url) } == true)

        // 默认路径：<父目录>/<仓库>-<分支>。
        repository.presentAddWorktree(branch: "feature/x")
        guard case .addWorktree(var draft) = repository.dialog else {
            Issue.record("没弹出新建工作树对话框")
            return
        }
        #expect(WorktreesModel.canonicalPath(draft.path) == WorktreesModel.canonicalPath(url.deletingLastPathComponent().appendingPathComponent("app-feature-x").path),
                "\(draft.path) / main \(repository.worktreesPage.mainWorktree?.path ?? "-")")
        repository.dialog = nil

        draft.openAfterCreate = true
        var opened: String?
        repository.addWorktree(draft) { opened = $0 }
        #expect(await UIProbe.waitUntil { opened != nil && repository.activity == nil })
        // 负载重时列表可能先读到「目录已登记、HEAD 还没写」的中间态（分支名为空），等下一次刷新补齐。
        #expect(await UIProbe.waitUntil {
            repository.worktreesPage.worktrees.count == 2
                && repository.worktreesPage.worktrees.contains { $0.isLinked && $0.branchName == "feature/x" }
        })
        let linked = try #require(repository.worktreesPage.worktrees.first { $0.isLinked })
        #expect(linked.branchName == "feature/x")

        // 打开：加入仓库库并在本窗口打开。
        await window.openDirectory(linked.url)
        let resolved = linked.url.resolvingSymlinksInPath().path
        #expect(window.library.items.contains { $0.path == resolved })
        #expect(window.repository?.root.path == resolved)

        // 回到主仓库删除它。
        window.open(path: url.path)
        let main = try #require(window.repository)
        window.selectSection(.worktrees)
        #expect(await UIProbe.waitUntil { main.worktreesPage.worktrees.count == 2 })
        var removed: String?
        main.removeWorktree(linked, force: false) { path in
            removed = path
            window.forgetRepository(path: path)
        }
        #expect(await UIProbe.waitUntil { removed != nil && main.activity == nil })
        #expect(await UIProbe.waitUntil { main.worktreesPage.worktrees.count == 1 })
        #expect(!window.library.items.contains { $0.path == resolved }, "\(window.library.items.map(\.path)) / \(removed ?? "-")")

        // prune：目录被手动删掉的工作树。
        let gone = url.deletingLastPathComponent().appendingPathComponent("app-gone").path
        try await fixture.git("worktree", "add", "--quiet", "-b", "gone", gone, in: url)
        try FileManager.default.removeItem(atPath: gone)
        main.worktreesPage.reload(repository: main.root, client: main.client)
        #expect(await UIProbe.waitUntil { main.worktreesPage.hasPrunable })
        main.pruneWorktrees()
        #expect(await UIProbe.waitUntil { !main.worktreesPage.hasPrunable && main.worktreesPage.worktrees.count == 1 })
        main.stop()
    }

    @Test("新建失败（分支已被别的工作树检出）：弹提示框带 git 原始输出，列表不变")
    func addFailure() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("dup")
        try await fixture.commit(["a.txt": "1\n"], message: "one", in: url)
        let repository = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        await repository.start()
        defer { repository.stop() }
        var draft = WorktreeDraft()
        draft.mode = .existingBranch
        draft.branch = "main"
        draft.path = url.deletingLastPathComponent().appendingPathComponent("dup-main").path
        repository.addWorktree(draft) { _ in Issue.record("不应打开") }
        #expect(await UIProbe.waitUntil { repository.alert != nil })
        #expect(repository.alert?.title == "新建工作树失败")
        #expect(repository.alert?.detail?.isEmpty == false || repository.alert?.message.contains("main") == true)
    }
}

/// 本地 git config 编辑器（真实仓库）。
@Suite("配置编辑器")
struct ConfigEditorTests {
    private func open(_ fixture: UIFixture) async throws -> (RepositoryModel, URL) {
        let url = try await fixture.makeRepository("cfg")
        let repository = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        await repository.start()
        repository.loadConfigEditor()
        #expect(repository.configEditor.hasLoaded)
        await repository.configEditor.waitForValidation()
        return (repository, url)
    }

    @Test("语法错误：编辑器显示 git 的报错；保存被拦下，原文件不动")
    func invalidDoesNotOverwrite() async throws {
        let fixture = try UIFixture()
        let (repository, _) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor
        let file = try #require(editor.fileURL)
        let original = try Data(contentsOf: file)
        #expect(!editor.isDirty)

        editor.text += "\n[broken\n"
        await editor.waitForValidation()
        guard case .invalid(let message) = editor.validation else {
            Issue.record("应判为语法错误：\(editor.validation)")
            return
        }
        #expect(message.contains("config"))
        #expect(editor.isDirty)

        repository.saveConfig()
        #expect(await UIProbe.waitUntil { repository.alert != nil && repository.activity == nil })
        #expect(repository.alert?.title == "保存配置失败")
        #expect(repository.alert?.message.contains("原文件未改动") == true)
        #expect(try Data(contentsOf: file) == original)
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: file.deletingLastPathComponent().path).filter { $0.hasPrefix("config.ugit-") }
        #expect(leftovers.isEmpty)
    }

    @Test("合法修改：保存后 git 读得到，草稿变干净")
    func validSaves() async throws {
        let fixture = try UIFixture()
        let (repository, url) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor
        editor.text += "[ugit]\n\tm4 = yes\n"
        await editor.waitForValidation()
        repository.saveConfig()
        #expect(await UIProbe.waitUntil { repository.activity == nil && !editor.isDirty })
        #expect(repository.alert == nil)
        #expect(try await fixture.git("config", "--get", "ugit.m4", in: url) == "yes")
    }

    @Test("表单：user.name / remote 的修改由 git 写进草稿，保存后生效")
    func formEdits() async throws {
        let fixture = try UIFixture()
        let (repository, url) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor
        let error = await editor.apply([
            .set(key: "user.name", value: "Form User"),
            .set(key: "remote.origin.url", value: "https://example.invalid/o.git"),
            .set(key: "remote.origin.fetch", value: "+refs/heads/*:refs/remotes/origin/*"),
        ])
        #expect(error == nil)
        await editor.waitForValidation()
        #expect(editor.value("user.name") == "Form User")
        #expect(editor.remotes == [ConfigEditorModel.Remote(name: "origin", url: "https://example.invalid/o.git")])
        #expect(editor.text.contains("[remote \"origin\"]"))

        repository.saveConfig()
        #expect(await UIProbe.waitUntil { repository.activity == nil && !editor.isDirty })
        #expect(try await fixture.git("config", "--get", "user.name", in: url) == "Form User")
        #expect(try await fixture.git("remote", in: url) == "origin")

        // 草稿有语法错误时表单修改被拒，给出原因。
        editor.text += "\n[oops\n"
        let refused = await editor.apply([.set(key: "user.email", value: "x@y")])
        #expect(refused?.contains("语法错误") == true)
    }

    @Test("打开后被外部修改：保存不覆盖，标记外部修改；重新载入后可以保存")
    func externalModification() async throws {
        let fixture = try UIFixture()
        let (repository, url) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor
        try await fixture.git("config", "external.key", "1", in: url)
        editor.text += "[mine]\n\tkey = 2\n"
        repository.saveConfig()
        #expect(await UIProbe.waitUntil { repository.alert != nil && repository.activity == nil })
        #expect(editor.externallyModified)
        #expect(try await fixture.git("config", "--get", "external.key", in: url) == "1")
        #expect((try? await fixture.git("config", "--get", "mine.key", in: url)) == nil)

        editor.load(layout: repository.layout, client: repository.client, force: true)
        #expect(!editor.externallyModified && !editor.isDirty)
        #expect(editor.text.contains("external"))
    }

    @Test("linked worktree：编辑的是主仓库公共目录里的 config")
    func linkedWorktree() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("main")
        try await fixture.commit(["a.txt": "1\n"], message: "one", in: url)
        let linked = url.deletingLastPathComponent().appendingPathComponent("main-wt")
        try await fixture.git("worktree", "add", "--quiet", "-b", "wt", linked.path, in: url)
        let repository = RepositoryModel(root: linked, environment: fixture.environment, credentials: fixture.credentials)
        await repository.start()
        defer { repository.stop() }
        repository.loadConfigEditor()
        let file = try #require(repository.configEditor.fileURL)
        #expect(file.resolvingSymlinksInPath() == url.appendingPathComponent(".git/config").resolvingSymlinksInPath())
    }
}
