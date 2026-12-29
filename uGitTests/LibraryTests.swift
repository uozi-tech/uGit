import Foundation
import Testing
import GitKit
import SwiftData
@testable import uGit

@Suite("仓库分组")
struct RepositoryGroupingTests {
    private func item(_ path: String, remote: String? = nil, alias: String? = nil, opened: Double? = nil, gitDir: String? = nil, common: String? = nil) -> RepositoryListItem {
        RepositoryListItem(path: path, alias: alias, lastOpenedAt: opened.map(Date.init(timeIntervalSince1970:)), sortOrder: 0, remoteURL: remote, gitDirectory: gitDir, commonDirectory: common)
    }

    @Test("按 owner 分组（非 github.com 带主机和端口），其余按父目录；owner 组在前")
    func grouping() {
        let groups = RepositoryGrouping.groups(for: [
            item("/w/a", remote: "git@github.com:octo/a.git"),
            item("/w/b", remote: "https://github.com/octo/b"),
            item("/w/c", remote: "http://gitea.local:3000/team/c.git"),
            item("/w/local1"),
            item("/x/local2"),
        ])
        // owner 组按「主机:owner」排序：gitea.local < github.com。
        #expect(groups.map(\.label) == ["gitea.local:3000: team", "octo", "/w", "/x"])
        #expect(groups[1].items.map(\.item.name) == ["a", "b"])
    }

    @Test("同目录组内重名需要消歧；别名优先作显示名")
    func disambiguation() {
        let groups = RepositoryGrouping.groups(for: [
            item("/w/one/app", alias: "App"),
            item("/w/one/app2", alias: "App"),
            item("/w/one/zeta"),
        ])
        #expect(groups.count == 1)
        #expect(groups[0].items.map(\.needsDisambiguation) == [true, true, false])
    }

    @Test("主 worktree 在列表里时隐藏它的 linked worktree")
    func worktrees() {
        let main = item("/w/repo", gitDir: "/w/repo/.git", common: "/w/repo/.git")
        let linked = item("/w/repo-feature", gitDir: "/w/repo/.git/worktrees/repo-feature", common: "/w/repo/.git")
        let orphan = item("/w/other-feature", gitDir: "/w/other/.git/worktrees/x", common: "/w/other/.git")
        let visible = RepositoryGrouping.hidingLinkedWorktrees([main, linked, orphan])
        #expect(visible.map(\.path) == ["/w/repo", "/w/other-feature"])
    }

    @Test("多于 7 个时加「最近」组，取最近打开的前 5 个")
    func recentGroup() {
        let items = (0..<9).map { item("/w/r\($0)", opened: Double($0)) }
        let groups = RepositoryGrouping.groups(for: items)
        #expect(groups.first?.kind == .recent)
        #expect(groups.first?.items.map(\.item.name) == ["r8", "r7", "r6", "r5", "r4"])
    }
}

@Suite("⌘K 过滤")
struct RepositorySwitcherFilterTests {
    private let items = [
        RepositoryListItem(path: "/w/uGit", lastOpenedAt: Date(timeIntervalSince1970: 10), sortOrder: 0),
        RepositoryListItem(path: "/w/uTable", lastOpenedAt: Date(timeIntervalSince1970: 30), sortOrder: 1),
        RepositoryListItem(path: "/w/uTerm", lastOpenedAt: nil, sortOrder: 2),
        RepositoryListItem(path: "/w/legacy-git-tools", alias: "Tools", lastOpenedAt: Date(timeIntervalSince1970: 20), sortOrder: 3),
    ]

    @Test("空查询按最近打开排序，没打开过的在后")
    func emptyQuery() {
        #expect(RepositorySwitcherFilter.results(for: "", in: items).map(\.name) == ["uTable", "legacy-git-tools", "uGit", "uTerm"])
    }

    @Test("前缀 > 包含 > 子序列；不区分大小写")
    func ranking() {
        #expect(RepositorySwitcherFilter.results(for: "ug", in: items).map(\.name).first == "uGit")
        // 同为「包含」时按最近打开排序。
        #expect(RepositorySwitcherFilter.results(for: "GIT", in: items).map(\.name) == ["legacy-git-tools", "uGit"])
        #expect(RepositorySwitcherFilter.results(for: "utb", in: items).map(\.name) == ["uTable"])
        #expect(RepositorySwitcherFilter.results(for: "tools", in: items).map(\.name) == ["legacy-git-tools"])
        #expect(RepositorySwitcherFilter.results(for: "zzz", in: items).isEmpty)
    }

    @Test("下拉面板搜索：只留命中的仓库，去掉空组和「最近」组；空查询原样返回")
    func filterGroups() {
        let many = (0..<9).map { i in
            RepositoryListItem(path: "/w/team-\(i % 2)/repo-\(i)", lastOpenedAt: Date(timeIntervalSince1970: Double(i)), sortOrder: i)
        }
        let groups = RepositoryGrouping.groups(for: many)
        #expect(groups.first?.kind == .recent)
        #expect(RepositorySwitcherFilter.filter(groups, query: "  ") == groups)
        let filtered = RepositorySwitcherFilter.filter(groups, query: "repo-3")
        #expect(filtered.count == 1)
        #expect(filtered.first?.kind != .recent)
        #expect(filtered.first?.items.map(\.item.name) == ["repo-3"])
        #expect(RepositorySwitcherFilter.filter(groups, query: "zzz").isEmpty)
    }

    @Test("完全相同排在前缀之前；路径只认连续子串，不做子序列")
    func exactAndPathMatching() {
        let items = [
            RepositoryListItem(path: "/w/uterm-next", lastOpenedAt: Date(timeIntervalSince1970: 50), sortOrder: 0),
            RepositoryListItem(path: "/w/uTerm", lastOpenedAt: nil, sortOrder: 1),
            // 路径里能凑出 u…t…e…r…m 的子序列，但没有连续的「uterm」。
            RepositoryListItem(path: "/Users/term/store-admin", lastOpenedAt: Date(timeIntervalSince1970: 60), sortOrder: 2),
            RepositoryListItem(path: "/Users/uterm/mysql", lastOpenedAt: Date(timeIntervalSince1970: 70), sortOrder: 3),
        ]
        #expect(RepositorySwitcherFilter.results(for: "uTerm", in: items).map(\.name) == ["uTerm", "uterm-next", "mysql"])
    }

    @Test("下拉面板搜索：组按组内最好的命中排序，组内按命中排序")
    func filterGroupsRanked() {
        let items = [
            RepositoryListItem(path: "/w/a/old-uterm", lastOpenedAt: Date(timeIntervalSince1970: 3), sortOrder: 0),
            RepositoryListItem(path: "/w/a/uterm-next", lastOpenedAt: Date(timeIntervalSince1970: 2), sortOrder: 1),
            RepositoryListItem(path: "/w/a/store-admin", lastOpenedAt: Date(timeIntervalSince1970: 1), sortOrder: 2),
            RepositoryListItem(path: "/w/b/uTerm", lastOpenedAt: nil, sortOrder: 3),
        ]
        let filtered = RepositorySwitcherFilter.filter(RepositoryGrouping.groups(for: items), query: "uterm")
        #expect(filtered.map(\.kind) == [.folder("/w/b"), .folder("/w/a")])
        #expect(filtered.map { $0.items.map(\.item.name) } == [["uTerm"], ["uterm-next", "old-uterm"]])
    }

    @Test("同一仓库出现在「最近」与所属组时，列表行身份不同（懒列表里不撞 id、不画成空白行）")
    func rowIdentityIncludesGroup() {
        let many = (0..<9).map { i in
            RepositoryListItem(path: "/w/team/repo-\(i)", lastOpenedAt: Date(timeIntervalSince1970: Double(i)), sortOrder: i)
        }
        let groups = RepositoryGrouping.groups(for: many)
        let ids = groups.flatMap { group in group.items.map { $0[groupID: group.id] } }
        #expect(Set(ids).count == ids.count)
        #expect(Set(groups.flatMap { $0.items.map(\.id) }).count < ids.count, "前提：确有仓库同时出现在两个组")
    }
}

@Suite("工作区扫描")
struct WorkspaceScannerTests {
    @Test("遇到 .git 停止下钻、跳过忽略目录与隐藏目录、遵守深度上限")
    func scan() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScanTests-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let fm = FileManager.default
        func dir(_ path: String) throws { try fm.createDirectory(at: root.appendingPathComponent(path), withIntermediateDirectories: true) }
        func file(_ path: String) throws {
            try dir((path as NSString).deletingLastPathComponent)
            try Data().write(to: root.appendingPathComponent(path))
        }
        try dir("a/.git")
        try dir("a/nested/.git")                   // 仓库里的仓库：不再下钻
        try file("b/worktree/.git")                // .git 是文件（linked worktree）
        try dir("c/node_modules/pkg/.git")         // 忽略表
        try dir("c/.hidden/repo/.git")             // 隐藏目录
        try dir("c/vendor/bundle/gem/.git")        // vendor/bundle
        try dir("d/1/2/3/4/5/6/deep/.git")         // 深度 8，超过上限 6
        try dir("e/1/2/3/4/ok/.git")               // 深度 6

        let found = try WorkspaceScanner().scanSynchronously(root)
        let marker = root.lastPathComponent + "/"
        let relative = found.map { url -> String in
            guard let range = url.path.range(of: marker) else { return url.path }
            return String(url.path[range.upperBound...])
        }
        #expect(relative == ["a", "b/worktree", "e/1/2/3/4/ok"])
    }

    @Test("取消时抛 CancellationError")
    func cancellation() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("ScanCancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        for index in 0..<200 {
            try FileManager.default.createDirectory(at: root.appendingPathComponent("d\(index)/x"), withIntermediateDirectories: true)
        }
        let task = Task { try WorkspaceScanner().scanSynchronously(root) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
    }
}

@Suite("仓库库（SwiftData，内存）")
struct RepositoryLibraryTests {
    /// 用真实 git 建一个仓库（与用户配置隔离）。
    private func makeRepository(in parent: URL, name: String, remote: String? = nil) async throws -> URL {
        let url = parent.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: url.appendingPathComponent("sub"), withIntermediateDirectories: true)
        let runner = GitRunner(environment: ["GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1", "HOME": parent.path])
        _ = try await runner.run(["init", "--quiet"], in: url)
        if let remote { _ = try await runner.run(["remote", "add", "origin", remote], in: url) }
        return url
    }

    @Test("添加：校验、按根目录去重、缓存 remote；改名、移除、最近打开")
    func addRenameRemove() async throws {
        let parent = FileManager.default.temporaryDirectory.appendingPathComponent("LibraryTests-\(UUID().uuidString)").resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: parent) }
        let repoA = try await makeRepository(in: parent, name: "alpha", remote: "git@github.com:octo/alpha.git")
        let repoB = try await makeRepository(in: parent, name: "beta")
        let notRepo = parent.appendingPathComponent("plain")
        try FileManager.default.createDirectory(at: notRepo, withIntermediateDirectories: true)

        let container = try RepositoryLibrary.makeContainer(inMemory: true)
        let library = RepositoryLibrary(context: container.mainContext, environment: GitEnvironment(defaults: UserDefaults(suiteName: UUID().uuidString)!))

        let first = await library.add([repoA.appendingPathComponent("sub"), repoB, notRepo, repoA])
        #expect(first.added.count == 2)
        #expect(first.invalid == [notRepo.path])
        #expect(library.items.count == 2)
        let alpha = try #require(library.items.first { $0.name == "alpha" })
        #expect(alpha.remoteURL == "git@github.com:octo/alpha.git")
        #expect(alpha.gitDirectory == alpha.commonDirectory)

        let second = await library.add([repoB])
        #expect(second.added.isEmpty)
        #expect(second.existing.count == 1)

        library.rename(path: alpha.path, alias: "  Alpha App ")
        #expect(library.item(forPath: alpha.path)?.title == "Alpha App")
        library.rename(path: alpha.path, alias: "")
        #expect(library.item(forPath: alpha.path)?.alias == nil)

        library.markOpened(path: alpha.path, at: Date(timeIntervalSince1970: 100))
        #expect(library.mostRecentlyOpened?.path == alpha.path)

        library.remove(path: alpha.path)
        #expect(library.items.map(\.name) == ["beta"])
        #expect(library.groups.count == 1)
    }
}
