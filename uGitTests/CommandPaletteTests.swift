import Foundation
import GitKit
import Testing
@testable import uGit

@Suite("⌘K 搜索：打分与分组")
struct CommandPaletteSearchTests {
    private func entry(_ group: CommandPaletteGroup, _ title: String, keys: [CommandPaletteKey]? = nil) -> CommandPaletteEntry {
        CommandPaletteEntry(group: group, key: title, title: title, symbol: "doc", action: .section("changes"),
                            keys: keys ?? [CommandPaletteKey(title, weight: 3)])
    }

    private func score(_ query: String, _ text: String, mode: CommandPaletteKey.Mode = .normal) -> Int {
        CommandPaletteSearch.score(Array(query.lowercased().utf8), asciiQuery: query.allSatisfy(\.isASCII),
                                   in: CommandPaletteKey(text, weight: 1, mode: mode))
    }

    @Test("档位：完全相同 > 前缀 > 词首 > 包含 > 子序列；不区分大小写；不匹配为 0")
    func tiers() {
        let exact = score("main", "Main")
        let prefix = score("main", "main-old")
        let word = score("main", "feature/main")
        let contains = score("main", "remains")
        let subsequence = score("mn", "main")
        #expect(exact > prefix)
        #expect(prefix > word)
        #expect(word > contains)
        #expect(contains > subsequence)
        #expect(subsequence > 0)
        #expect(score("xyz", "main") == 0)
        #expect(score("mainline", "main") == 0, "查询比文字长时不匹配")
    }

    @Test("sha 只认前缀；子序列只给两个字符以上的 ASCII 查询")
    func prefixOnlyAndSubsequence() {
        let sha = "3f9a2c1d00000000000000000000000000000000"
        #expect(score("3f9a", sha, mode: .prefixOnly) > 0)
        #expect(score("9a2c", sha, mode: .prefixOnly) == 0)
        #expect(score("m", "xmx") > 0, "单字符仍可包含匹配")
        #expect(score("登录", "修复登录问题") > 0)
        #expect(score("修问", "修复登录问题") == 0, "非 ASCII 不做子序列（字节级子序列会误配）")
    }

    @Test("仓库路径只认连续子串：长路径里凑得出子序列也不算命中")
    func contiguousRepositoryPath() {
        let path = "~/workspace/hub/git.example.com/team/store-admin"
        #expect(score("uterm", path) > 0, "普通模式下是子序列")
        #expect(score("uterm", path, mode: .contiguous) == 0)
        #expect(score("store", path, mode: .contiguous) > 0)
        let repos = CommandPaletteSource.repositoryEntries([
            RepositoryListItem(path: "/Users/term/store-admin", sortOrder: 0),
            RepositoryListItem(path: "/w/uTerm", sortOrder: 1),
        ], currentPath: nil)
        #expect(CommandPaletteSearch.search("uterm", in: [repos], unlimited: [.repositories])?.flat.map(\.title) == ["uTerm"])
    }

    @Test("每组按得分取前几名、同分保持原顺序；组按最高分排序，同分按固定顺序")
    func grouping() throws {
        let branches = (0..<20).map { entry(.branches, "feature-\($0)") }
        let commits = [entry(.commits, "add feature flag"), entry(.commits, "Feature")]
        let results = try #require(CommandPaletteSearch.search("feature", in: [branches, commits]))
        #expect(results.sections.map(\.group) == [.commits, .branches], "完全相同的提交标题得分最高，提交组排前")
        #expect(results.sections[1].entries.count == CommandPaletteGroup.branches.limit)
        #expect(results.sections[1].entries.map(\.title).prefix(3) == ["feature-0", "feature-1", "feature-2"])
        #expect(results.flat.first?.title == "Feature")
        #expect(results.sections[0].entries.map(\.title) == ["Feature", "add feature flag"])
    }

    @Test("不受上限的组（没打开仓库时的仓库）全部列出；空查询为空结果；没有命中时为空")
    func unlimitedAndEmpty() throws {
        let repos = (0..<30).map { entry(.repositories, "repo\($0)") }
        let all = try #require(CommandPaletteSearch.search("repo", in: [repos], unlimited: [.repositories]))
        #expect(all.flat.count == 30)
        let limited = try #require(CommandPaletteSearch.search("repo", in: [repos]))
        #expect(limited.flat.count == CommandPaletteGroup.repositories.limit)
        #expect(CommandPaletteSearch.search("  ", in: [repos])?.flat.isEmpty == true)
        #expect(CommandPaletteSearch.search("zzz", in: [repos])?.sections.isEmpty == true)
    }

    @Test("文件：文件名命中优先，同档时路径短的在前")
    func filesPreferNameAndShortPaths() throws {
        let files = ["src/deep/nested/folder/App.swift", "App.swift", "docs/app-notes.md", "Sources/Mapping.swift"]
            .map(CommandPaletteIndex.fileEntry)
        let results = try #require(CommandPaletteSearch.search("app", in: [files]))
        #expect(results.flat.compactMap { if case .showFile(let path) = $0.action { path } else { nil } }.prefix(3) == ["App.swift", "docs/app-notes.md", "src/deep/nested/folder/App.swift"])
        #expect(results.flat.first?.subtitle == nil, "仓库根目录下的文件没有目录说明")
        #expect(results.flat.map(\.title).last == "Mapping.swift")
    }

    @Test("提交：标题、sha 前缀、作者都能搜")
    func commitKeys() throws {
        let commit = GitCommitSummary(sha: "abc1234def" + String(repeating: "0", count: 30), authorName: "Alice",
                                      date: Date(timeIntervalSince1970: 0), subject: "修复登录问题")
        let entries = [CommandPaletteIndex.commitEntry(commit)]
        #expect(CommandPaletteSearch.search("abc12", in: [entries])?.flat.count == 1)
        #expect(CommandPaletteSearch.search("登录", in: [entries])?.flat.count == 1)
        #expect(CommandPaletteSearch.search("alice", in: [entries])?.flat.count == 1)
        #expect(CommandPaletteSearch.search("1234d", in: [entries])?.flat.isEmpty == true, "sha 不做中间匹配")
        #expect(entries[0].action == .showCommit(sha: commit.sha))
    }

    @Test("大仓库：6 万候选一次搜索只留每组上限内的结果（结构判据）")
    func largeCorpus() throws {
        let files = (0..<20_000).map { CommandPaletteIndex.fileEntry("Sources/Module\($0 % 50)/File\($0).swift") }
        let commits = (0..<39_000).map {
            CommandPaletteIndex.commitEntry(GitCommitSummary(sha: String(format: "%040x", $0), authorName: "dev\($0 % 7)",
                                                             date: Date(timeIntervalSince1970: Double($0)), subject: "change \($0)"))
        }
        let results = try #require(CommandPaletteSearch.search("file12", in: [files, commits]))
        #expect(results.sections.allSatisfy { $0.entries.count <= $0.group.limit })
        #expect(results.flat.first?.title == "File12.swift")
    }
}

@Suite("⌘K 候选：分支与默认列表")
@MainActor
struct CommandPaletteSourceTests {
    @Test("分支：当前分支在前且只定位不切换；被跟踪 / 有同名本地分支的远端分支不重复列出")
    func branches() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "1\n"], message: "init", in: url)
        try await fixture.git("branch", "feature", in: url)
        try await fixture.git("update-ref", "refs/remotes/origin/main", "HEAD", in: url)
        try await fixture.git("update-ref", "refs/remotes/origin/topic", "HEAD", in: url)
        try await fixture.git("remote", "add", "origin", "https://example.invalid/repo.git", in: url)
        let repository = try await fixture.openRepository(url)
        defer { repository.stop(); _ = fixture }
        #expect(await UIProbe.waitUntil { repository.branches.count >= 4 })

        let entries = CommandPaletteSource.branchEntries(repository)
        #expect(entries.first?.action == .showCurrentBranch(refName: "refs/heads/main"))
        #expect(entries.first?.isCurrent == true)
        #expect(entries.contains { $0.action == .switchLocalBranch(name: "feature") })
        #expect(entries.contains { $0.action == .checkoutRemoteBranch(remote: "origin", branch: "topic") })
        #expect(!entries.contains { $0.title == "origin/main" }, "origin/main 有同名本地分支，由 main 代表")
    }

    @Test("空查询：没打开仓库只列全部仓库；打开了仓库列最近仓库、分支和命令（不含不可用的推送）")
    func defaults() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "1\n"], message: "init", in: url)
        try await fixture.git("branch", "feature", in: url)
        let repository = try await fixture.openRepository(url)
        defer { repository.stop(); _ = fixture }
        #expect(await UIProbe.waitUntil { repository.branches.count >= 2 })

        let repos = CommandPaletteSource.repositoryEntries(
            (0..<8).map { RepositoryListItem(path: "/w/r\($0)", lastOpenedAt: Date(timeIntervalSince1970: Double($0)), sortOrder: $0) },
            currentPath: "/w/r7")
        #expect(repos.first?.isCurrent == true, "最近打开的在前")

        let none = CommandPaletteSource.defaultResults(repositories: repos, repository: nil)
        #expect(none.sections.map(\.group) == [.repositories])
        #expect(none.flat.count == 8)

        let open = CommandPaletteSource.defaultResults(repositories: repos, repository: repository)
        #expect(open.sections.map(\.group) == [.repositories, .branches, .commands])
        #expect(open.sections[0].entries.count == 5)
        #expect(open.sections[1].entries.map(\.title) == ["feature"])
        let commands = open.sections[2].entries.map(\.action)
        #expect(commands.contains(.section("history")))
        #expect(commands.contains(.command(.newBranch)))
        #expect(!commands.contains(.command(.push)), "没有远端时不列推送")
    }

    @Test("索引：读出跟踪文件与当前分支的提交（顺序同历史页），未跟踪文件由更改页补")
    func index() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "1\n", "docs/guide.md": "g\n"], message: "first", in: url)
        try await fixture.commit(["a.txt": "2\n"], message: "second", in: url)
        try "u\n".write(to: url.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
        let repository = try await fixture.openRepository(url)
        defer { repository.stop(); _ = fixture }

        repository.paletteIndex.refresh(repository: repository.root, client: repository.client,
                                        stamp: CommandPaletteIndex.Stamp(status: repository.status))
        await repository.paletteIndex.waitUntilLoaded()
        let snapshot = try #require(repository.paletteIndex.snapshot)
        #expect(snapshot.files.map(\.action) == [.showFile(path: "a.txt"), .showFile(path: "docs/guide.md")])
        #expect(snapshot.commits.map(\.title) == ["second", "first"])
        #expect(snapshot.commitPositions.count == 2)
        #expect(await UIProbe.waitUntil { !CommandPaletteSource.untrackedFileEntries(repository).isEmpty })
        #expect(CommandPaletteSource.untrackedFileEntries(repository).map(\.action) == [.showFile(path: "new.txt")])

        // 之后的后台刷新（未跟踪文件、改内容）不动 HEAD 和暂存区的路径：再要不重读（快照对象不变）。
        try "3\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        repository.refreshNow()
        #expect(await UIProbe.waitUntil { repository.status?.entries.contains { $0.path == "a.txt" } == true })
        repository.paletteIndex.refresh(repository: repository.root, client: repository.client,
                                        stamp: CommandPaletteIndex.Stamp(status: repository.status))
        #expect(!repository.paletteIndex.isLoading)
        #expect(repository.paletteIndex.snapshot === snapshot)
    }

    @Test("索引的重读条件：HEAD 或暂存区的路径集合变了才重读；只改内容、未跟踪文件不算")
    func indexStamp() {
        func status(_ oid: String?, _ entries: [GitStatusEntry]) -> GitStatus {
            GitStatus(branch: GitBranchStatus(oid: oid, head: .branch("main")), entries: entries)
        }
        let clean = CommandPaletteIndex.Stamp(status: status("a1", []))
        let edited = CommandPaletteIndex.Stamp(status: status("a1", [
            GitStatusEntry(kind: .ordinary, path: "a.txt", index: .modified, worktree: .modified),
            GitStatusEntry(kind: .untracked, path: "new.txt", index: .untracked, worktree: .untracked),
        ]))
        #expect(edited == clean, "改内容（含已暂存的修改）与未跟踪文件不改变 ls-files")

        let added = CommandPaletteIndex.Stamp(status: status("a1", [
            GitStatusEntry(kind: .ordinary, path: "new.txt", index: .added, worktree: .unmodified),
        ]))
        #expect(added != clean)
        #expect(added.indexPaths == ["new.txt"])
        let renamed = CommandPaletteIndex.Stamp(status: status("a1", [
            GitStatusEntry(kind: .renamed(similarity: 100), path: "b.txt", originalPath: "a.txt", index: .renamed, worktree: .unmodified),
        ]))
        #expect(renamed.indexPaths == ["b.txt", "a.txt"])
        let conflicted = CommandPaletteIndex.Stamp(status: status("a1", [
            GitStatusEntry(kind: .unmerged(.bothAdded), path: "m.txt", index: .added, worktree: .added),
        ]))
        #expect(conflicted.indexPaths == ["m.txt"])
        #expect(CommandPaletteIndex.Stamp(status: status("b2", [])) != clean, "HEAD 变了（提交、切分支）")
    }

    @Test("后台搜索：候选多时不在主线程同步过滤，结果回来前保留旧结果；↩ 前等它回来")
    func backgroundSearch() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["alpha.txt": "1\n", "beta.txt": "2\n"], message: "init", in: url)
        try fixture.seed([url.path])
        let window = fixture.makeWindowModel()
        window.open(path: url.path)
        defer { window.closeRepository(); _ = fixture }
        let repository = try #require(window.repository)
        // 整套并行刚开始时几十个仓库同时在刷新，首轮可能要排半分钟。
        #expect(await UIProbe.waitUntil(timeout: .seconds(90)) { repository.lastRefreshedAt != nil })

        let palette = CommandPaletteModel(window: window, hosting: nil, synchronousLimit: 0)
        await repository.paletteIndex.waitUntilLoaded()
        palette.indexDidChange()
        #expect(!palette.isSearching, "空查询直接出默认列表，不走后台")
        let before = palette.results.flat.map(\.id)
        #expect(!before.isEmpty, "空查询有默认列表")

        palette.update(query: "beta")
        #expect(palette.isSearching, "候选超过同步上限时走后台")
        #expect(palette.results.flat.map(\.id) == before, "新结果回来前不清空")
        let entry = await palette.confirm()
        #expect(entry?.action == .showFile(path: "beta.txt"))
        #expect(!palette.isSearching)
    }
}
