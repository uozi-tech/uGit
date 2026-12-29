import Foundation
import GitKit
import Testing
@testable import uGit

/// U1：提交说明草稿按仓库路径持久化——切仓库、关窗、⌘Q 都不丢，提交成功才清。
@Suite("提交说明草稿持久化")
struct CommitDraftStoreTests {
    private func makeDefaults() -> (UserDefaults, String) {
        let suite = "uGitTests.drafts.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    private let rootA = URL(fileURLWithPath: "/tmp/uGitDraftTests/alpha", isDirectory: true)
    private let rootB = URL(fileURLWithPath: "/tmp/uGitDraftTests/beta", isDirectory: true)

    @Test("flush 同步写出，新的存储从同一个域读回")
    func roundTrip() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CommitDraftStore(defaults: defaults, saveDelay: .seconds(60))
        let snapshot = CommitDraftStore.Snapshot(summary: "修复登录", body: "细节\n第二行",
                                                 coAuthors: [GitCoAuthor(name: "Ann", email: "ann@example.com")])
        store.update(snapshot, for: rootA)
        #expect(store.hasPendingWrites)
        #expect(defaults.data(forKey: DefaultsKey.commitDrafts) == nil, "攒批期间不该已经写出")
        store.flush()
        #expect(!store.hasPendingWrites)

        let reloaded = CommitDraftStore(defaults: defaults)
        #expect(reloaded.snapshot(for: rootA) == snapshot)
        #expect(reloaded.snapshot(for: rootB) == nil)
        // 同一路径的不同写法落到同一条。
        #expect(reloaded.snapshot(for: URL(fileURLWithPath: "/tmp/uGitDraftTests/x/../alpha")) == snapshot)
    }

    @Test("编辑攒批：saveDelay 之后自动写出")
    @MainActor
    func debouncedSave() async {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CommitDraftStore(defaults: defaults, saveDelay: .milliseconds(40))
        store.update(.init(summary: "a", body: "", coAuthors: []), for: rootA)
        store.update(.init(summary: "ab", body: "", coAuthors: []), for: rootA)
        let written = await UIProbe.waitUntil(timeout: .seconds(10)) { defaults.data(forKey: DefaultsKey.commitDrafts) != nil }
        #expect(written)
        #expect(CommitDraftStore(defaults: defaults).snapshot(for: rootA)?.summary == "ab")
    }

    @Test("清空草稿即删除记录；最后一条删掉后键也删掉")
    func clearingRemoves() {
        let (defaults, suite) = makeDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = CommitDraftStore(defaults: defaults)
        store.update(.init(summary: "x", body: "", coAuthors: []), for: rootA)
        store.flush()
        store.update(nil, for: rootA)
        store.flush()
        #expect(defaults.object(forKey: DefaultsKey.commitDrafts) == nil)
    }

    @Test("CommitDraft：从 HEAD / MERGE_MSG 读来的说明、空草稿都不持久化；restore 不回写")
    @MainActor
    func persistableSnapshot() {
        let draft = CommitDraft()
        var edits: [CommitDraftStore.Snapshot?] = []
        draft.onEdit = { edits.append($0.persistableSnapshot) }

        draft.summary = "  "
        #expect(edits.last! == nil)
        draft.summary = "标题"
        #expect(edits.last??.summary == "标题")

        draft.loadedFromHead = true
        #expect(edits.last! == nil)
        draft.reset()
        draft.loadedFromMerge = true
        draft.summary = "Merge branch 'x'"
        #expect(edits.last! == nil)

        draft.reset()
        let count = edits.count
        draft.restore(.init(summary: "恢复的", body: "正文", coAuthors: [GitCoAuthor(name: "B", email: "b@example.com")]))
        #expect(edits.count == count, "restore 不该触发持久化回调")
        #expect(draft.summary == "恢复的")
        #expect(draft.showsCoAuthors)
    }

    @Test("切仓库再切回：写了一半的标题、正文、共同作者都还在")
    @MainActor
    func survivesRepositorySwitch() async throws {
        let fixture = try UIFixture()
        let store = fixture.makeDraftStore()
        let alpha = try await fixture.makeRepository("alpha")
        let beta = try await fixture.makeRepository("beta")
        let window = fixture.makeWindowModel(drafts: store)
        _ = await fixture.library.add([alpha, beta])

        window.open(path: alpha.path)
        let first = try #require(window.repository)
        first.changes.draft.summary = "写了一半的标题"
        first.changes.draft.body = "正文"
        first.changes.draft.coAuthors = [GitCoAuthor(name: "Ann", email: "ann@example.com")]

        window.open(path: beta.path)
        #expect(window.repository?.changes.draft.isEmpty == true, "别的仓库不该带上这份草稿")
        window.open(path: alpha.path)
        let draft = try #require(window.repository?.changes.draft)
        #expect(draft.summary == "写了一半的标题")
        #expect(draft.body == "正文")
        #expect(draft.coAuthors.map(\.email) == ["ann@example.com"])
        window.closeRepository()

        // 关仓库时已同步写出：另一个存储（相当于重启后）读得到。
        #expect(CommitDraftStore(defaults: fixture.defaults).snapshot(for: alpha)?.summary == "写了一半的标题")
    }

    @Test("提交成功后才清掉草稿")
    @MainActor
    func clearedAfterCommit() async throws {
        let fixture = try UIFixture()
        let store = fixture.makeDraftStore()
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "1\n"], message: "init", in: url)
        try "2\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "a.txt", in: url)
        // 提交要有作者身份：隔离的 git 没有全局配置，写进仓库配置。
        try await fixture.git("config", "user.name", "uGit Tests", in: url)
        try await fixture.git("config", "user.email", "tests@ugit.invalid", in: url)

        let model = try await fixture.openRepository(url, drafts: store)
        defer { model.stop() }
        #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .staged } })
        model.changes.draft.summary = "改成 2"
        store.flush()
        #expect(store.snapshot(for: url)?.summary == "改成 2")

        model.commit()
        #expect(await UIProbe.waitUntil { model.activity == nil && model.changes.draft.isEmpty })
        store.flush()
        #expect(store.snapshot(for: url) == nil)
        #expect(CommitDraftStore(defaults: fixture.defaults).snapshot(for: url) == nil)
    }
}
