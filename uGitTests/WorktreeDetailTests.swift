import AppKit
import Foundation
import GitKit
import Testing
@testable import uGit

/// 工作树页详情的「提交」「图谱」、状态汇总与基准分支（真实 git，`UIFixture` 隔离配置）。
@Suite("工作树：提交、图谱与状态汇总")
struct WorktreeDetailTests {
    /// main：init → main 2；工作树 `feature-wt`（分支 feature，从 init 分出）：feature 1 → feature 2，另有一个未跟踪文件。
    struct Setup {
        var main: URL
        var linked: URL
        var mainHead: String
        var featureHead: String
    }

    static func makeSetup(_ fixture: UIFixture) async throws -> Setup {
        let main = try await fixture.makeRepository("main")
        try await fixture.commit(["a.txt": "a\n"], message: "init", in: main)
        let linked = main.deletingLastPathComponent().appendingPathComponent("feature-wt")
        try await fixture.git("worktree", "add", "--quiet", "-b", "feature", linked.path, in: main)
        try await fixture.commit(["f.txt": "1\n"], message: "feature 1", in: linked)
        try await fixture.commit(["f.txt": "2\n"], message: "feature 2", in: linked)
        try "x\n".write(to: linked.appendingPathComponent("untracked.txt"), atomically: true, encoding: .utf8)
        try await fixture.commit(["a.txt": "b\n"], message: "main 2", in: main)
        return Setup(main: main, linked: linked,
                     mainHead: try await fixture.git("rev-parse", "HEAD", in: main),
                     featureHead: try await fixture.git("rev-parse", "HEAD", in: linked))
    }

    // MARK: - WorktreeHistoryModel

    @Test("仅本分支是 <基准>..<HEAD>：只列工作树独有的提交；完整历史含基准上共同的祖先")
    func historyScopes() async throws {
        let fixture = try UIFixture()
        let setup = try await Self.makeSetup(fixture)
        let client = fixture.environment.client
        let model = WorktreeHistoryModel()

        model.load(.init(head: setup.featureHead, base: "refs/heads/main", scope: .unique), repository: setup.main, client: client, remoteNames: [])
        #expect(await UIProbe.waitUntil { model.hasLoaded })
        #expect(model.list.commits.map(\.subject) == ["feature 2", "feature 1"])
        #expect(model.reachedEnd)

        model.load(.init(head: setup.featureHead, base: "refs/heads/main", scope: .all), repository: setup.main, client: client, remoteNames: [])
        #expect(!model.hasLoaded, "换了请求应清空，不留旧范围的列表")
        #expect(await UIProbe.waitUntil { model.hasLoaded })
        #expect(model.list.commits.map(\.subject) == ["feature 2", "feature 1", "init"])

        // 没有基准：「仅本分支」按完整历史读。
        #expect(WorktreeHistoryModel.Request(head: "abc", base: nil, scope: .unique).range == "abc")
        #expect(WorktreeHistoryModel.Request(head: "abc", base: "refs/heads/main", scope: .unique).range == "refs/heads/main..abc")
    }

    @Test("分页：滚到底读下一页、追加不换代；同一请求重读保留选中")
    func historyPaging() async throws {
        let fixture = try UIFixture()
        let setup = try await Self.makeSetup(fixture)
        let client = fixture.environment.client
        let model = WorktreeHistoryModel(pageSize: 2)
        let request = WorktreeHistoryModel.Request(head: setup.featureHead, base: nil, scope: .all)

        model.load(request, repository: setup.main, client: client, remoteNames: [])
        #expect(await UIProbe.waitUntil { model.hasLoaded })
        #expect(model.list.count == 2 && !model.reachedEnd)
        let generation = model.list.generation
        model.loadMore()
        await model.waitForCurrentLoad()
        #expect(model.list.commits.map(\.subject) == ["feature 2", "feature 1", "init"])
        #expect(model.reachedEnd)
        #expect(model.list.generation == generation, "追加一页不该整表换代")

        model.select(sha: setup.featureHead)
        #expect(await UIProbe.waitUntil { model.detail.files.map(\.path) == ["f.txt"] })
        model.load(request, repository: setup.main, client: client, remoteNames: [])
        await model.waitForCurrentLoad()
        #expect(model.selectedSHA == setup.featureHead, "同一请求重读应保留选中")
        #expect(model.list.count == 3, "重读应一次取回已加载的条数")
    }

    // MARK: - WorktreeSummaryStore

    @Test("状态汇总：相对基准的领先落后、未提交改动、最后一次提交；目录不在时改动为 nil 而不是「没有」")
    func summaries() async throws {
        let fixture = try UIFixture()
        let setup = try await Self.makeSetup(fixture)
        let client = fixture.environment.client
        let worktrees = try await client.worktrees(in: setup.main)
        let store = WorktreeSummaryStore()
        store.refresh(worktrees, base: "refs/heads/main", root: setup.main, client: client)
        await store.waitUntilIdle()

        let linkedPath = try #require(worktrees.first { !$0.isMain }).path
        let feature = try #require(store.summary(for: linkedPath))
        #expect(feature.baseAheadBehind == .init(ahead: 2, behind: 1))
        #expect(feature.hasChanges == true)
        #expect(feature.changeCount == 1, "未跟踪文件也算一个")
        #expect(feature.lastCommitSubject == "feature 2")
        #expect(feature.upstream == nil && !feature.upstreamGone)
        let mainPath = try #require(worktrees.first { $0.isMain }).path
        let main = try #require(store.summary(for: mainPath))
        #expect(main.baseAheadBehind == .init(ahead: 0, behind: 0))
        #expect(main.hasChanges == false)
        #expect(store.pending.isEmpty)

        // 目录被删：status 读不了（nil），提交照样在主仓库读得到。
        try FileManager.default.removeItem(at: setup.linked)
        let after = try await client.worktrees(in: setup.main)
        store.refresh(after, base: "refs/heads/main", root: setup.main, client: client)
        await store.waitUntilIdle()
        let gone = try #require(store.summary(for: linkedPath))
        #expect(gone.hasChanges == nil)
        #expect(gone.baseAheadBehind == .init(ahead: 2, behind: 1))
    }

    @Test("图谱修订：HEAD 在前、基准在后、去重；一个也没有时为 nil")
    func graphRevisions() {
        #expect(WorktreeGraphScope.revisions(heads: ["a", "b", "a"], base: "refs/heads/main") == ["a", "b", "refs/heads/main"])
        #expect(WorktreeGraphScope.revisions(heads: ["a"], base: nil) == ["a"])
        #expect(WorktreeGraphScope.revisions(heads: [], base: nil) == nil)
    }

    @Test("行状态：未提交文件数 / ↑ / ↓ 各一列，0 和读不到都留空；说明文字写清相对哪个分支")
    func rowIndicator() {
        let busy = WorktreeRowIndicator(counts: .init(ahead: 2, behind: 1), baseName: "main", changeCount: 3)
        #expect(busy.changesText == "3" && busy.aheadText == "↑2" && busy.behindText == "↓1")
        #expect(busy.summary?.contains("相对 main 领先 2、落后 1") == true)
        #expect(busy.summary?.contains("3 个文件未提交") == true)
        let behindOnly = WorktreeRowIndicator(counts: .init(ahead: 0, behind: 4), baseName: "main", changeCount: 0)
        #expect(behindOnly.changesText == nil && behindOnly.aheadText == nil && behindOnly.behindText == "↓4")
        #expect(WorktreeRowIndicator(counts: .init(ahead: 0, behind: 0), baseName: "main", changeCount: 0).summary == nil)
        #expect(WorktreeRowIndicator(counts: nil, baseName: "main", changeCount: nil).summary == nil)

        // 列：整张列表都没有的列不占位，有的列每行都占（↓ 在同一竖线上）。
        let columns = WorktreeIndicatorColumns.of([behindOnly, WorktreeRowIndicator(changeCount: 2)])
        #expect(columns == WorktreeIndicatorColumns(changes: true, ahead: false, behind: true))
        #expect(WorktreeIndicatorColumns.of([]) == WorktreeIndicatorColumns())
    }

    @Test("生成的名字：agent-<十六进制>、纯十六进制、UUID 算；有意义的名字、短十六进制不算；缩短只留 7 位")
    func generatedNames() {
        #expect(WorktreeNaming.looksGenerated("agent-ad9f1a2b011a3fca5"))
        #expect(WorktreeNaming.looksGenerated("ad9f1a2b011a"))
        #expect(WorktreeNaming.looksGenerated("codex_task-1f2e3d4c5b"))
        #expect(WorktreeNaming.looksGenerated("3F2504E0-4F89-11D3-9A0C-0305E82C3301"))
        #expect(!WorktreeNaming.looksGenerated("markdown-tables"))
        #expect(!WorktreeNaming.looksGenerated("agent-a3f9"), "太短的十六进制可能是有意取的名字")
        #expect(!WorktreeNaming.looksGenerated("feature-deadbeef"), "不带数字的像单词")
        #expect(!WorktreeNaming.looksGenerated("fix-2-login-1234567"), "前面的段带数字，不像工具生成的")

        #expect(WorktreeNaming.shortName("agent-ad9f1a2b011a3fca5") == "agent-ad9f1a2")
        #expect(WorktreeNaming.shortName("agent-ad9f1a2") == "agent-ad9f1a2")
        #expect(WorktreeNaming.shortName("markdown-tables") == "markdown-tables")
        #expect(WorktreeNaming.shortName("3F2504E0-4F89-11D3-9A0C-0305E82C3301") == "3F2504E0")

        #expect(WorktreeNaming.branch("worktree-agent-ad9f1a2b011a3fca5", matches: "agent-ad9f1a2b011a3fca5", repository: "lumen"))
        #expect(WorktreeNaming.branch("Feature/Login", matches: "feature-login", repository: nil))
        #expect(WorktreeNaming.branch("feature/login", matches: "lumen-feature-login", repository: "lumen"), "uGit 默认目录名")
        #expect(!WorktreeNaming.branch("feature/markdown-tables", matches: "markdown-tables", repository: "lumen"))
    }

    @Test("默认位置：主工作树旁的 <仓库>-*、<仓库>-worktrees/、主工作树下的 .claude/worktrees 等；别处不是")
    func defaultLocations() {
        let main = "/w/lumen"
        #expect(WorktreeNaming.isInDefaultLocation("/w/lumen-feature-login", mainWorktree: main))
        #expect(WorktreeNaming.isInDefaultLocation("/w/lumen-worktrees/markdown-tables", mainWorktree: main))
        #expect(WorktreeNaming.isInDefaultLocation("/w/lumen/.claude/worktrees/agent-ad9f1a2b", mainWorktree: main))
        #expect(WorktreeNaming.isInDefaultLocation("/w/lumen/.worktrees/x", mainWorktree: main))
        #expect(!WorktreeNaming.isInDefaultLocation("/tmp/elsewhere/x", mainWorktree: main))
        #expect(!WorktreeNaming.isInDefaultLocation("/w/other-x", mainWorktree: main))
        #expect(!WorktreeNaming.isInDefaultLocation("/w/lumen/.claude/worktrees/a/b", mainWorktree: main), "只认约定目录的直接子目录")
    }

    @Test("列表行文字：生成的名字换成提交标题、副标题放缩短的名字；分支与名字相同时省略；分离显示短 SHA；别处才显示路径")
    func rowText() {
        let date = Date(timeIntervalSince1970: 1000)
        let main = "/w/lumen"
        let agent = GitWorktree(path: "/w/lumen/.claude/worktrees/agent-ad9f1a2b011a3fca5", head: "abcdef1234567",
                                branchRef: "refs/heads/worktree-agent-ad9f1a2b011a3fca5")
        let text = WorktreeRowText.make(agent, mainWorktree: main, lastCommitSubject: "fix: 表格列宽\n", lastCommitDate: date)
        #expect(text.title == "fix: 表格列宽" && text.titleIsCommitSubject)
        #expect(text.parts == [.name("agent-ad9f1a2"), .time(date)])

        // 读不到提交标题时退回名字。
        let noSubject = WorktreeRowText.make(agent, mainWorktree: main, lastCommitSubject: nil, lastCommitDate: nil)
        #expect(noSubject.title == "agent-ad9f1a2b011a3fca5" && !noSubject.titleIsCommitSubject && noSubject.parts.isEmpty)

        let feature = GitWorktree(path: "/elsewhere/markdown-tables", head: "1234567abc", branchRef: "refs/heads/feature/markdown-tables")
        let featureText = WorktreeRowText.make(feature, mainWorktree: main, lastCommitSubject: "feat: 表格", lastCommitDate: date)
        #expect(featureText.title == "markdown-tables")
        #expect(featureText.parts == [.branch("feature/markdown-tables"), .time(date), .path("/elsewhere/markdown-tables")])

        let same = GitWorktree(path: "/w/lumen-worktrees/login", head: "1234567abc", branchRef: "refs/heads/login")
        #expect(WorktreeRowText.make(same, mainWorktree: main, lastCommitSubject: "x", lastCommitDate: nil).parts.isEmpty)

        let detached = GitWorktree(path: "/w/lumen-review", head: "fedcba9876543")
        #expect(WorktreeRowText.make(detached, mainWorktree: main, lastCommitSubject: nil, lastCommitDate: date).parts
                == [.sha("fedcba9"), .time(date)])

        let mainWorktree = GitWorktree(path: main, head: "1234567abc", branchRef: "refs/heads/main", isMain: true)
        #expect(WorktreeRowText.make(mainWorktree, mainWorktree: main, lastCommitSubject: "x", lastCommitDate: nil).parts == [.branch("main")])
    }

    @Test("「相对基准」那句整话")
    func baseSentence() {
        #expect(WorktreeBaseSentence.text(base: "main", ahead: 14, behind: 28) == "领先 main 14 个、落后 28 个提交")
        #expect(WorktreeBaseSentence.text(base: "main", ahead: 0, behind: 0) == "与 main 相同")
    }

    // MARK: - RepositoryModel 接线

    @Test("各标签懒加载：概览只读「仅本分支」那份提交、不读图谱；切到「提交」「图谱」才读，范围与基准变了跟着换")
    func lazyTabs() async throws {
        let fixture = try UIFixture()
        let setup = try await Self.makeSetup(fixture)
        let repository = try await fixture.openRepository(setup.main)
        defer { repository.stop() }
        repository.ensureWorktreesLoaded()
        let page = repository.worktreesPage
        #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
        #expect(repository.worktreeBaseRef == "refs/heads/main")
        let linked = try #require(page.worktrees.first { !$0.isMain })
        page.selectedPath = linked.path
        repository.refreshWorktreeDetail()
        // 概览列领先基准的提交：读的就是「提交」标签（仅本分支）那一份，图谱不读。
        #expect(page.history.request == repository.worktreeHistoryRequest(for: linked))
        #expect(!page.graph.hasLoaded, "概览不该读图谱")
        #expect(await UIProbe.waitUntil { page.history.hasLoaded })
        #expect(page.history.list.commits.map(\.subject) == ["feature 2", "feature 1"])
        // 主工作树就在基准上：概览不读提交，留着的还是上一份。
        let main = try #require(page.mainWorktree)
        #expect(repository.worktreeOverviewHistoryRequest(for: main) == nil)

        page.detailTab = .commits
        repository.refreshWorktreeDetail()
        #expect(await UIProbe.waitUntil { page.history.hasLoaded })
        #expect(page.history.list.commits.map(\.subject) == ["feature 2", "feature 1"])

        page.commitScope = .all
        repository.refreshWorktreeDetail()
        #expect(await UIProbe.waitUntil { page.history.hasLoaded && page.history.list.count == 3 })
        // 范围是「完整历史」时那份不是「领先基准的提交」，概览不另读一遍。
        #expect(repository.worktreeOverviewHistoryRequest(for: linked) == nil)

        // 图谱：本工作树 = 它的 HEAD + 基准；所有工作树 = 全部 HEAD + 基准。
        page.detailTab = .graph
        repository.refreshWorktreeDetail()
        #expect(page.graph.revisions == [setup.featureHead, "refs/heads/main"])
        #expect(await UIProbe.waitUntil { page.graph.hasLoaded })
        #expect(Set(page.graph.snapshot.commits.map(\.subject)) == ["init", "main 2", "feature 1", "feature 2"])
        page.graphScope = .all
        repository.refreshWorktreeDetail()
        #expect(page.graph.revisions == [setup.mainHead, setup.featureHead, "refs/heads/main"])
        #expect(repository.graph.revisions.isEmpty, "工作树的图谱不该动图谱页的过滤")

        // 换基准：基准就是 feature 自己时，「仅本分支」没有提交，且认得出「就在基准上」。
        repository.setWorktreeBase("refs/heads/feature")
        #expect(repository.worktreeIsOnBase(linked))
        page.detailTab = .commits
        page.commitScope = .unique
        repository.refreshWorktreeDetail()
        #expect(await UIProbe.waitUntil { page.history.hasLoaded })
        #expect(page.history.list.count == 0)
        // 选的基准分支没了就回到默认分支。
        repository.setWorktreeBase("refs/heads/gone")
        #expect(repository.worktreeBaseRef == "refs/heads/main")
    }

    @Test("只读右键：图谱的行只有复制 / 定位类，芯片只有复制；没有检出、合并、还原")
    func readOnlyMenus() async throws {
        let fixture = try UIFixture()
        let setup = try await Self.makeSetup(fixture)
        let repository = try await fixture.openRepository(setup.main)
        defer { repository.stop() }
        let commit = try #require(try await fixture.environment.client.log(in: setup.main, range: setup.featureHead, limit: 1).first)
        let rowTitles = GraphMenus.readOnlyEntries(for: .commit(commit), repository: repository).map(\.title)
        #expect(rowTitles.contains("复制 SHA") && rowTitles.contains("在图谱中定位"))
        #expect(!rowTitles.contains { $0.contains("检出") || $0.contains("还原") || $0.contains("拣选") })
        let chip = GraphMenus.readOnlyEntries(for: .ref(.localBranch(name: "feature", isHead: false), commit), repository: repository)
        #expect(chip.map(\.title) == ["复制 feature"])

        // 行菜单就是历史页的引用类操作，逐项一致（标题、启用、分隔、动作都在）。
        let row = GraphMenus.readOnlyEntries(for: .commit(commit), repository: repository)
        let reference = HistoryMenus.referenceEntries(commit, repository: repository)
        #expect(row.map(\.title) == reference.map(\.title))
        #expect(row.map(\.enabled) == reference.map(\.enabled))
        #expect(row.map(\.isSeparator) == reference.map(\.isSeparator))
        #expect(row.allSatisfy { $0.isSeparator || $0.action != nil })
        let menu = GraphMenus.readOnlyMenu(for: .commit(commit), repository: repository)
        #expect(menu.items.map(\.title) == rowTitles)
        #expect(menu.items.allSatisfy { $0.isSeparatorItem || ($0.isEnabled && $0.action != nil && $0.target != nil) })
    }

    @Test("「在 uService 中打开」只给根目录有 .uservice 配置的工作树；运行时目录不算")
    func serviceConfigAction() async throws {
        let fixture = try UIFixture()
        let setup = try await Self.makeSetup(fixture)
        try Data("{}".utf8).write(to: setup.linked.appendingPathComponent("dev.uservice"))
        try FileManager.default.createDirectory(at: setup.main.appendingPathComponent(".dev.uservice"), withIntermediateDirectories: true)
        let window = fixture.makeWindowModel()
        window.open(path: setup.main.path)
        let repository = try #require(window.repository)
        defer { repository.stop() }
        repository.ensureWorktreesLoaded()
        let page = repository.worktreesPage
        #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
        func titles(_ worktree: GitWorktree) -> [String] {
            WorktreeActions.external(worktree, window: window, repository: repository).map(\.title)
        }
        let linked = try #require(page.worktrees.first { !$0.isMain })
        #expect(titles(linked) == ["在 Finder 中显示", "在编辑器中打开", "在终端中打开", "在 uService 中打开", "复制路径"])
        #expect(titles(try #require(page.mainWorktree)) == ["在 Finder 中显示", "在编辑器中打开", "在终端中打开", "复制路径"])
    }

    @Test("管理操作：锁定后菜单变解锁、不能移动；解锁后移动到新目录，仓库列表里的旧路径跟着换（别名保留）")
    func lockAndMove() async throws {
        let fixture = try UIFixture()
        let setup = try await Self.makeSetup(fixture)
        let window = fixture.makeWindowModel()
        _ = await fixture.library.add([setup.linked])
        let linkedItem = try #require(fixture.library.items.first { WorktreesModel.canonicalPath($0.path) == WorktreesModel.canonicalPath(setup.linked.path) })
        fixture.library.rename(path: linkedItem.path, alias: "功能分支")
        window.open(path: setup.main.path)
        let repository = try #require(window.repository)
        defer { repository.stop() }
        #expect(await UIProbe.waitUntil { repository.status != nil })
        repository.ensureWorktreesLoaded()
        let page = repository.worktreesPage
        #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
        func linked() -> GitWorktree? { page.worktrees.first { !$0.isMain } }
        let main = try #require(page.mainWorktree)
        #expect(WorktreeActions.manage(main, isCurrent: true, window: window, repository: repository).isEmpty, "主工作树没有管理操作")

        repository.lockWorktree(try #require(linked()), reason: "usb")
        #expect(await UIProbe.waitUntil { linked()?.lockReason == "usb" && !repository.isBusy })
        let locked = WorktreeActions.manage(try #require(linked()), isCurrent: false, window: window, repository: repository)
        #expect(locked.map(\.title) == ["解锁", "移动到…", "删除工作树…"])
        #expect(locked.first { $0.title == "移动到…" }?.enabled == false, "锁住的不能移动")

        repository.unlockWorktree(try #require(linked()))
        #expect(await UIProbe.waitUntil { linked()?.isLocked == false && !repository.isBusy })
        let destination = setup.main.deletingLastPathComponent().appendingPathComponent("feature-moved").path
        var moved: (String, String)?
        repository.moveWorktree(try #require(linked()), to: destination) { moved = ($0, $1) }
        #expect(await UIProbe.waitUntil { moved != nil && linked().map { WorktreesModel.canonicalPath($0.path) } == WorktreesModel.canonicalPath(destination) })
        let (from, to) = try #require(moved)
        await window.relocateRepository(from: from, to: to)
        let paths = fixture.library.items.map { WorktreesModel.canonicalPath($0.path) }
        #expect(paths.contains(WorktreesModel.canonicalPath(destination)))
        #expect(!paths.contains(WorktreesModel.canonicalPath(setup.linked.path)))
        #expect(fixture.library.items.first { WorktreesModel.canonicalPath($0.path) == WorktreesModel.canonicalPath(destination) }?.alias == "功能分支")
    }

    @Test("图谱的工作树芯片：只标别的工作树（不含本窗口、目录已不在的、裸仓库）；分支页标出在别的工作树里检出的分支")
    func worktreeTipsAndBranches() async throws {
        let fixture = try UIFixture()
        let setup = try await Self.makeSetup(fixture)
        let repository = try await fixture.openRepository(setup.main)
        defer { repository.stop() }
        var requested: [WorkspaceSection] = []
        repository.onRequestSection = { requested.append($0) }
        repository.ensureGraphLoaded()
        let page = repository.worktreesPage
        #expect(await UIProbe.waitUntil { page.worktrees.count == 2 }, "图谱页要顺带读工作树列表")
        #expect(page.summaries.pending.isEmpty && page.summaries.summaries.isEmpty, "只进图谱页不该跑各工作树的 status")
        #expect(page.graphTips[setup.featureHead].map(\.name) == ["feature-wt"])
        #expect(page.graphTips[setup.mainHead].isEmpty, "本窗口的工作树不挂芯片")

        let gone = GitWorktree(path: "/nowhere/gone", head: "abc", branchRef: "refs/heads/x", prunableReason: "")
        let bare = GitWorktree(path: "/nowhere/bare", isMain: true, isBare: true)
        #expect(GraphWorktreeTips.build([gone, bare], excluding: setup.main).tips.isEmpty)

        // 分支页：feature 在别的工作树里检出，主操作换成去看那个工作树；main 是本窗口的，不标。
        let feature = try #require(repository.branches.first { $0.name == "feature" })
        let main = try #require(repository.branches.first { $0.name == "main" })
        #expect(repository.worktreeCheckingOut(feature)?.displayName == "feature-wt")
        #expect(repository.worktreeCheckingOut(main) == nil)
        let actions = BranchActions.actions(repository: repository, branch: feature)
        #expect(actions.first?.title == "在工作树「feature-wt」中查看")
        #expect(!actions.contains { $0.title == "切换到此分支" })
        actions.first?.run()
        #expect(requested == [.worktrees])
        #expect(WorktreesModel.canonicalPath(page.selectedPath ?? "") == WorktreesModel.canonicalPath(setup.linked.path))

        // 工作树芯片的菜单与双击：去工作树页。
        let commit = try #require(try await fixture.environment.client.log(in: setup.main, range: setup.featureHead, limit: 1).first)
        let tip = try #require(page.graphTips[setup.featureHead].first)
        let titles = GraphMenus.entries(for: .worktree(tip, commit), repository: repository).map(\.title)
        #expect(titles == ["在工作树页查看「feature-wt」", "复制工作树路径"])
        page.selectedPath = nil
        GraphMenus.activate(.worktree(tip, commit), repository: repository)
        #expect(page.selectedPath == tip.path && requested == [.worktrees, .worktrees])
    }

    @Test("列表排序与筛选：主工作树总在最前；最近提交新的在前、读不到的排最后；只看有改动的")
    func listOrder() {
        func worktree(_ name: String, main: Bool = false) -> GitWorktree {
            GitWorktree(path: "/w/\(name)", head: name, isMain: main)
        }
        let list = [worktree("root", main: true), worktree("b"), worktree("a"), worktree("c")]
        let dates: [String: Date] = ["b": Date(timeIntervalSince1970: 100), "c": Date(timeIntervalSince1970: 300)]
        let changed: Set<String> = ["a", "c"]
        func names(_ order: WorktreeListOrder, only: Bool = false) -> [String] {
            WorktreesModel.visible(list, order: order, onlyWithChanges: only,
                                   lastCommit: { dates[$0.displayName] },
                                   hasChanges: { changed.contains($0.displayName) ? true : ($0.displayName == "b" ? false : nil) })
                .map(\.displayName)
        }
        #expect(names(.git) == ["root", "b", "a", "c"])
        #expect(names(.name) == ["root", "a", "b", "c"])
        #expect(names(.recentCommit) == ["root", "c", "b", "a"])
        #expect(names(.git, only: true) == ["a", "c"], "主工作树没改动（读不到也算没有）时筛掉")
    }

    @Test("基准分支面板：「全部」项可以换标题或去掉")
    func basePanelSections() {
        let branches = [GitBranch(refName: "refs/heads/main", name: "main", kind: .local, sha: "a", isHead: true)]
        #expect(BranchFilterPanel.sections(branches: branches, query: "", allTitle: "默认分支（main）").first?.first?.title == "默认分支（main）")
        #expect(BranchFilterPanel.sections(branches: branches, query: "", allTitle: nil).first?.first?.refName == "refs/heads/main")
    }
}
