import Foundation
import GitKit
import Testing
@testable import uGit

/// M6：子模块与 LFS 的 App 层——识别（refs 刷新时读）、更改页提示与行菜单、diff 区的专门展示、更新 / 打开子模块、
/// LFS 没装时的提示。真实 git（`UIFixture` 的包装放开了 `protocol.file.allow`，本地路径能当子模块 URL）。
@Suite("子模块与 LFS（App 层）", .serialized)
@MainActor
struct SubmoduleLFSTests {
    private func waitIdle(_ model: RepositoryModel) async throws {
        let done = await UIProbe.waitUntil(timeout: .seconds(20)) { model.activity == nil }
        #expect(done, "操作没有结束：\(model.activity?.title ?? "")")
        if let alert = model.alert { Issue.record("unexpected alert: \(alert.title) \(alert.message) \(alert.detail ?? "")") }
    }

    /// 父仓库带一个子模块 `vendor/lib`，再克隆一份（克隆里的子模块未初始化）。返回克隆的路径。
    private func clonedParent(_ fixture: UIFixture) async throws -> URL {
        let library = try await fixture.makeRepository("lib")
        try await fixture.commit(["lib.txt": "1\n"], message: "lib 1", in: library)
        let parent = try await fixture.makeRepository("parent")
        try await fixture.commit(["README": "parent\n"], message: "parent", in: parent)
        try await fixture.git("submodule", "add", "--quiet", library.path, "vendor/lib", in: parent)
        try await fixture.git("commit", "--quiet", "--no-verify", "--no-gpg-sign", "-m", "add submodule", in: parent)
        let clone = parent.deletingLastPathComponent().appendingPathComponent("clone")
        try await fixture.git("clone", "--quiet", parent.path, clone.path, in: parent.deletingLastPathComponent())
        return clone
    }

    @Test("克隆后子模块未初始化：提示更新、打开前先要求更新；更新后就绪并能打开为仓库")
    func submoduleUpdateAndOpen() async throws {
        let fixture = try UIFixture()
        let url = try await clonedParent(fixture)
        let model = try await fixture.openRepository(url)
        defer { model.stop() }
        let recorder = NoticeRecorder()
        model.onNotice = { text, _ in recorder.texts.append(text) }
        var opened: [URL] = []
        model.onOpenRepository = { opened.append($0) }

        #expect(await UIProbe.waitUntil { model.submodules.map(\.path) == ["vendor/lib"] })
        #expect(model.submodules.first?.state == .uninitialized)
        #expect(model.submodulesNeedingUpdate.count == 1)
        #expect(WorkspaceNoticesView.submoduleText(model.submodulesNeedingUpdate).contains("尚未初始化"))

        model.openSubmodule(path: "vendor/lib")
        #expect(opened.isEmpty)
        #expect(recorder.texts.last?.contains("尚未初始化") == true)

        model.updateSubmodules()
        try await waitIdle(model)
        #expect(await UIProbe.waitUntil { model.submodules.first?.state == .current })
        #expect(model.submodulesNeedingUpdate.isEmpty)
        #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("vendor/lib/lib.txt").path))

        model.openSubmodule(path: "vendor/lib")
        #expect(opened.map(\.lastPathComponent) == ["lib"])
    }

    @Test("子模块指向的提交变了：更改页行菜单有「打开子模块」，diff 区认出是子模块（旧 → 新、dirty）")
    func submoduleChangeRowAndDiff() async throws {
        let fixture = try UIFixture()
        let url = try await clonedParent(fixture)
        let model = try await fixture.openRepository(url)
        defer { model.stop() }
        model.updateSubmodules()
        try await waitIdle(model)

        let sub = url.appendingPathComponent("vendor/lib")
        try await fixture.commit(["lib.txt": "2\n"], message: "lib 2", in: sub)
        try "dirty\n".write(to: sub.appendingPathComponent("lib.txt"), atomically: true, encoding: .utf8)
        model.refreshNow()
        #expect(await UIProbe.waitUntil { model.submodules.first?.state == .outOfSync })
        #expect(WorkspaceNoticesView.submoduleText(model.submodulesNeedingUpdate).contains("不在父仓库记录的提交上"))

        let item = try #require(model.changes.sections.flatMap(\.items).first { $0.path == "vendor/lib" })
        let titles = ChangeRowActions.actions(repository: model, item: item).map(\.title)
        #expect(titles.contains("打开子模块"))
        #expect(titles.contains("更新子模块到记录的提交"))

        model.changes.select(item, repository: model.root, client: model.client)
        // 加载时由 DiffSubmoduleClassifier 认出来（DiffContent.submodule），不再是那几行文本。
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) {
            if case .loaded(.submodule) = model.changes.diff.state { return true }
            return false
        })
        guard case .loaded(.submodule(let change)) = model.changes.diff.state else {
            Issue.record("没有认出子模块 diff：\(model.changes.diff.state)")
            return
        }
        #expect(change.path == "vendor/lib")
        #expect(change.oldSHA != nil && change.newSHA != nil && change.oldSHA != change.newSHA)
        #expect(change.isDirty)
        #expect(DiffSubmodulePlaceholder.summary(change).contains("-dirty"))
        #expect(model.changes.diff.state.textLayout == nil, "子模块不该再当文本 diff（也就没有按行操作栏）")
    }

    @Test("classifier：LFS 指针给占位、普通文本不误判；LFS 没装时更改页提示")
    func lfsDetectionAndHint() async throws {
        let oid = String(repeating: "c", count: 64)
        let lfs = try #require(try GitDiffParser.parse("""
        diff --git a/big.bin b/big.bin
        new file mode 100644
        index 0000000..1111111
        --- /dev/null
        +++ b/big.bin
        @@ -0,0 +1,3 @@
        +version https://git-lfs.github.com/spec/v1
        +oid sha256:\(oid)
        +size 2048

        """).first)
        guard case .placeholder(let info) = DiffLFSClassifier.content(for: lfs) else {
            Issue.record("LFS 指针应给占位")
            return
        }
        #expect(info == DiffLFSClassifier.placeholder(path: "big.bin", old: nil, new: GitLFSPointer(oid: oid, size: 2048)))
        #expect(info.title == "Git LFS 对象")
        #expect(info.monospacedLines.count == 1 && info.monospacedLines[0].hasPrefix("新  cccccccccccccccc…"))
        #expect(DiffSubmoduleClassifier.content(for: lfs) == nil)
        let plain = try #require(try GitDiffParser.parse("diff --git a/x b/x\nindex 1..2 100644\n--- a/x\n+++ b/x\n@@ -1 +1 @@\n-a\n+b\n").first)
        #expect(DiffLFSClassifier.content(for: plain) == nil)
        #expect(DiffSubmoduleClassifier.content(for: plain) == nil)

        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("lfs")
        try await fixture.commit([".gitattributes": "*.bin filter=lfs diff=lfs merge=lfs -text\n", "a.txt": "a\n"], message: "attrs", in: url)
        let model = try await fixture.openRepository(url)
        defer { model.stop() }
        #expect(await UIProbe.waitUntil { model.usesLFS })
        // 本机装没装 git-lfs 由真实环境决定；这里把检查结果钉成「没装」看提示。
        #expect(await UIProbe.waitUntil { model.lfsInstalled != nil })
        model.lfsInstalled = false
        #expect(model.lfsMissing)
        model.lfsInstalled = true
        #expect(!model.lfsMissing)
    }

    /// LFS 指针文本（不用装 git-lfs：classifier 只看内容）。
    static func lfsPointer(_ char: Character, size: Int) -> String {
        "version https://git-lfs.github.com/spec/v1\noid sha256:\(String(repeating: char, count: 64))\nsize \(size)\n"
    }

    @Test("classifier 顺序：LFS 管着的 .png 在仓库里只是指针，显示 LFS 说明而不是解不出的图片")
    func lfsBeforeImage() async throws {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("lfs-png")
        try await fixture.commit(["logo.png": Self.lfsPointer("a", size: 100)], message: "init", in: repo)
        try Self.lfsPointer("b", size: 200).write(to: repo.appendingPathComponent("logo.png"), atomically: true, encoding: .utf8)
        let slot = DiffSlot(preferences: DiffPreferences(defaults: fixture.defaults))
        slot.load(DiffLoader.Request(repository: repo, target: .workingTree, paths: ["logo.png"]), client: fixture.environment.client)
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { !slot.isLoading })
        guard case .loaded(.placeholder(let info)) = slot.state else {
            Issue.record("应显示 LFS 说明：\(slot.state)")
            return
        }
        #expect(info.title == "Git LFS 对象")
        #expect(info.monospacedLines.count == 2)
    }

    @Test("储藏页也跑 classifier：stash 里的 LFS 指针改动显示 LFS 说明，普通文件照旧是文本")
    func stashUsesClassifiers() async throws {
        let fixture = try UIFixture()
        let repo = try await fixture.makeRepository("lfs-stash")
        try await fixture.commit(["big.bin": Self.lfsPointer("a", size: 100), "a.txt": "a\n"], message: "init", in: repo)
        try Self.lfsPointer("b", size: 200).write(to: repo.appendingPathComponent("big.bin"), atomically: true, encoding: .utf8)
        try "A\n".write(to: repo.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("stash", "push", "--quiet", "-m", "wip", in: repo)
        let model = try await fixture.openRepository(repo)
        defer { model.stop() }
        #expect(await UIProbe.waitUntil { model.stashes.count == 1 })
        let entry = try #require(model.stashes.first)
        let page = model.stashPage
        page.select(entry, repository: model.root, client: model.client)
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { page.files.count == 2 })

        page.selectFile("big.bin")
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) {
            if case .loaded(.placeholder) = page.diff.state { return true }
            return false
        })
        if case .loaded(.placeholder(let info)) = page.diff.state {
            #expect(info.title == "Git LFS 对象")
            #expect(info.monospacedLines.count == 2)
        }
        page.selectFile("a.txt")
        #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { page.diff.state.textLayout?.file.path == "a.txt" })
        #expect(page.diff.request == nil, "储藏页仍是一次读出的 diff，不逐文件重跑 git diff")
    }

    @Test("状态栏阶段名：LFS 进度翻成中文")
    func lfsPhaseNames() throws {
        #expect(ActivityPhaseNames.name("Downloading LFS objects") == "下载 LFS 对象")
        #expect(ActivityPhaseNames.name("Checking out LFS objects") == "检出 LFS 对象")
        let progress = try #require(GitLFSProgressLine.parse("download 1/2 512/1024 big.bin")).progress
        #expect(ActivityPhaseNames.name(progress.line.phase) == "下载 LFS 对象")
    }
}
