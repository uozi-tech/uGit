import Foundation
import GitGraphKit
import GitKit
import Testing
@testable import uGit

/// Git Graph 的数据层：分批加载、增量布局、搜索、按分支过滤、refs 变化后的重读（真实临时仓库）。
@Suite("图谱数据")
struct GraphModelTests {
    /// main：c1…c6；side 从 c2 分出：s1、s2；tag v1 在 c3。
    private func makeRepository(_ fixture: UIFixture) async throws -> URL {
        let url = try await fixture.makeRepository("graph")
        try await fixture.commit(["a.txt": "1\n"], message: "c1", in: url)
        try await fixture.commit(["a.txt": "2\n"], message: "c2", in: url)
        try await fixture.git("branch", "side", in: url)
        try await fixture.commit(["a.txt": "3\n"], message: "c3", in: url)
        try await fixture.git("tag", "v1", in: url)
        try await fixture.git("checkout", "--quiet", "side", in: url)
        try await fixture.commit(["s.txt": "1\n"], message: "s1 side work", in: url)
        try await fixture.commit(["s.txt": "2\n"], message: "s2 side work", in: url)
        try await fixture.git("checkout", "--quiet", "main", in: url)
        for index in 4...6 {
            try await fixture.commit(["a.txt": "\(index)\n"], message: "c\(index)", in: url)
        }
        return url
    }

    private func source(_ fixture: UIFixture, _ url: URL) -> GraphModel.Source {
        GraphModel.Source(repository: url, client: fixture.environment.client, remoteNames: [])
    }

    @Test("分批：第一批 + 追加，追加时 generation 不变、布局与一次性布局逐行相同")
    func batches() async throws {
        let fixture = try UIFixture()
        let url = try await makeRepository(fixture)
        let model = GraphModel(batchSize: 3)
        model.reload(source(fixture, url))
        #expect(await UIProbe.waitUntil { model.hasLoaded && !model.isLoading })
        #expect(model.snapshot.rowCount == 3)
        #expect(!model.reachedEnd)
        let firstGeneration = model.snapshot.generation

        while !model.reachedEnd {
            let before = model.snapshot.rowCount
            model.loadMore()
            #expect(await UIProbe.waitUntil { !model.isLoading })
            #expect(model.snapshot.rowCount > before || model.reachedEnd)
            #expect(model.snapshot.generation == firstGeneration, "追加批次不应整表替换")
            #expect(model.snapshot.firstAffectedRow <= before)
        }
        #expect(model.snapshot.rowCount == 8)
        #expect(model.loadedCount == 8)
        // 增量布局 == 一次性布局。
        let full = GraphLayout.build(model.snapshot.commits.map(GraphModel.input))
        #expect(model.snapshot.layout == full)
        #expect(Set(model.snapshot.commits.map(\.subject)) == ["c1", "c2", "c3", "c4", "c5", "c6", "s1 side work", "s2 side work"])
        // 两条分支：至少两个泳道；side 的提交连续出现（topo 序）。
        #expect(model.snapshot.layout.columnCount >= 2)
    }

    @Test("搜索：只在已加载的提交里找，命中的单独布局；清空后恢复")
    func search() async throws {
        let fixture = try UIFixture()
        let url = try await makeRepository(fixture)
        let model = GraphModel(batchSize: 100)
        model.reload(source(fixture, url))
        #expect(await UIProbe.waitUntil { model.hasLoaded && !model.isLoading })
        let all = model.snapshot.rowCount

        await model.applySearch("side work")
        #expect(model.isSearching)
        #expect(model.snapshot.commits.map(\.subject) == ["s2 side work", "s1 side work"])
        #expect(model.snapshot.layout.rowCount == 2)

        // 引用名也能搜到（tag v1 在 c3）。
        await model.applySearch("v1")
        #expect(model.snapshot.commits.map(\.subject) == ["c3"])

        await model.applySearch("")
        #expect(model.snapshot.rowCount == all)

        // 搜索框的防抖路径。
        // 不用十六进制字母组成的词：SHA 里也可能含有。
        model.setSearchText("  S2 SIDE ")
        #expect(await UIProbe.waitUntil { model.snapshot.rowCount == 1 })
        #expect(model.snapshot.commits.first?.subject == "s2 side work")
    }

    @Test("重读与搜索交错：发布出去的行与布局始终出自同一个搜索词，最后一次搜索生效")
    func searchRacesReload() async throws {
        let fixture = try UIFixture()
        let url = try await makeRepository(fixture)
        let model = GraphModel(batchSize: 100)
        model.reload(source(fixture, url))
        #expect(await UIProbe.waitUntil { model.hasLoaded && !model.isLoading })
        let all = model.snapshot.rowCount

        // 搜索算到一半来了重读、重读读到一半又清空搜索：都不能把「side work」的布局配上全部的行。
        for query in ["side work", "", "v1", ""] {
            model.reload(source(fixture, url))
            async let search: Void = model.applySearch(query)
            model.reload(source(fixture, url))
            await search
            #expect(await UIProbe.waitUntil { !model.isLoading })
            #expect(model.snapshot.commits.count == model.snapshot.layout.rowCount, "query=\(query)")
            #expect(model.appliedSearch == query)
        }
        #expect(model.snapshot.rowCount == all)
    }

    @Test("翻页与搜索交错：行与布局逐行对应，翻到的提交一条不少")
    func searchRacesLoadMore() async throws {
        let fixture = try UIFixture()
        let url = try await makeRepository(fixture)
        let model = GraphModel(batchSize: 2)
        model.reload(source(fixture, url))
        #expect(await UIProbe.waitUntil { model.hasLoaded && !model.isLoading })

        for query in ["side work", "", "v1", ""] {
            model.loadMore()
            async let search: Void = model.applySearch(query)
            await search
            #expect(await UIProbe.waitUntil { !model.isLoading })
            #expect(model.appliedSearch == query)
            #expect(model.snapshot.layout == GraphLayout.build(model.snapshot.commits.map(GraphModel.input)), "query=\(query)")
        }
        #expect(model.reachedEnd)
        #expect(model.loadedCount == 8)
        #expect(model.snapshot.rowCount == 8)
        await model.applySearch("side work")
        #expect(model.snapshot.commits.map(\.subject) == ["s2 side work", "s1 side work"])
    }

    @Test("按分支过滤：只给该分支及其全部祖先（由 git 计算，不受已加载批次限制）")
    func branchFilter() async throws {
        let fixture = try UIFixture()
        let url = try await makeRepository(fixture)
        let model = GraphModel(batchSize: 2)
        model.reload(source(fixture, url))
        #expect(await UIProbe.waitUntil { model.hasLoaded && !model.isLoading })

        model.setBranchFilter("refs/heads/side")
        #expect(await UIProbe.waitUntil { model.hasLoaded && !model.isLoading })
        while !model.reachedEnd {
            model.loadMore()
            #expect(await UIProbe.waitUntil { !model.isLoading })
        }
        #expect(model.snapshot.commits.map(\.subject) == ["s2 side work", "s1 side work", "c2", "c1"])

        model.setBranchFilter(nil)
        #expect(await UIProbe.waitUntil { model.hasLoaded && !model.isLoading && model.snapshot.rowCount == 2 })
    }

    @Test("refs 变化后的重读：提交序列没变就不整表替换；有新提交才替换，选中保留")
    func reloadAfterRefsChange() async throws {
        let fixture = try UIFixture()
        let url = try await makeRepository(fixture)
        let model = GraphModel(batchSize: 100)
        let source = source(fixture, url)
        model.reload(source)
        #expect(await UIProbe.waitUntil { model.hasLoaded && !model.isLoading })
        let generation = model.snapshot.generation
        let c3 = try #require(model.snapshot.commits.first { $0.subject == "c3" })
        model.select(sha: c3.sha)
        #expect(await UIProbe.waitUntil { !model.detail.isLoading && model.detail.files.count == 1 })
        #expect(model.detail.files.first?.path == "a.txt")

        model.reload(source)
        #expect(await UIProbe.waitUntil { !model.isLoading })
        #expect(model.snapshot.generation == generation)

        try await fixture.commit(["a.txt": "7\n"], message: "c7", in: url)
        model.reload(source)
        #expect(await UIProbe.waitUntil { !model.isLoading && model.snapshot.rowCount == 9 })
        #expect(model.snapshot.generation == generation + 1)
        #expect(model.snapshot.commits.first?.subject == "c7")
        #expect(model.selectedSHA == c3.sha)
    }

    @Test("GitCommit → 布局输入：四类引用、当前分支 tip、跳过 origin/HEAD 与 stash")
    func inputConversion() {
        let signature = GitSignature(name: "A", email: "a@x", date: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        let commit = GitCommit(sha: "abc", parents: ["p1", "p2"], author: signature, committer: signature, refs: [
            .localBranch(name: "main", isHead: true),
            .remoteBranch(remote: "origin", branch: "main"),
            .remoteBranch(remote: "origin", branch: "HEAD"),
            .tag("v2"),
            .other("refs/stash"),
        ], subject: "Merge", body: "")
        let input = GraphModel.input(commit)
        #expect(input.isCurrentBranchTip)
        #expect(input.parents == ["p1", "p2"])
        #expect(input.refs.map(\.kind) == [.head, .remote, .tag])
        #expect(input.refs.map(\.fullName) == ["refs/heads/main", "refs/remotes/origin/main", "refs/tags/v2"])
        #expect(input.summary == "Merge" && input.authorName == "A")

        let detached = GitCommit(sha: "d", parents: [], author: signature, committer: signature, refs: [.detachedHead], subject: "", body: "")
        #expect(GraphModel.input(detached).isCurrentBranchTip)
        #expect(GraphModel.input(detached).refs.first?.kind == .headRef)
    }
}

@Suite("图谱分支过滤下拉")
struct BranchFilterPanelTests {
    private let branches = [
        GitBranch(refName: "refs/heads/main", name: "main", kind: .local, sha: ""),
        GitBranch(refName: "refs/heads/claude/focused-lehmann", name: "claude/focused-lehmann", kind: .local, sha: ""),
        GitBranch(refName: "refs/remotes/origin/HEAD", name: "HEAD", kind: .remote("origin"), sha: ""),
        GitBranch(refName: "refs/remotes/origin/claude/focused-lehmann", name: "claude/focused-lehmann", kind: .remote("origin"), sha: ""),
    ]

    @Test("空查询：全部分支 / 本地 / 远端三段，远端去掉 HEAD")
    func emptyQuery() {
        let sections = BranchFilterPanel.sections(branches: branches, query: "")
        #expect(sections.map { $0.map(\.title) } == [["全部分支"], ["main", "claude/focused-lehmann"], ["origin/claude/focused-lehmann"]])
        #expect(sections[0][0].refName == nil)
    }

    @Test("搜索：不区分大小写包含；不列「全部分支」；空段去掉")
    func search() {
        #expect(BranchFilterPanel.sections(branches: branches, query: "LEHMANN").map { $0.map(\.title) }
            == [["claude/focused-lehmann"], ["origin/claude/focused-lehmann"]])
        #expect(BranchFilterPanel.sections(branches: branches, query: " main ").map { $0.map(\.title) } == [["main"]])
        #expect(BranchFilterPanel.sections(branches: branches, query: "zzz").isEmpty)
    }
}
