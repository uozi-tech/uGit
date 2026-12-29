import Foundation
import GitKit
import Testing
@testable import uGit

/// M6：历史页操作的 App 层（`RepositoryModel` 驱动真实 git，隔离用户配置）：reset 三种模式与撤销、改写历史
/// （reword / squash / reorder）与撤销、已推送警告、拣选到其他分支、多选比较、tag 删除与推送、取消如实报告。
@Suite("历史操作（App 层，真实 git）", .serialized)
@MainActor
struct HistoryOperationsTests {
    private func waitIdle(_ model: RepositoryModel) async throws {
        let done = await UIProbe.waitUntil(timeout: .seconds(15)) { model.activity == nil }
        #expect(done, "操作没有结束：\(model.activity?.title ?? "")")
        if let alert = model.alert { Issue.record("unexpected alert: \(alert.title) \(alert.message) \(alert.detail ?? "")") }
    }

    /// 建仓库：一串提交（每个提交改一个独立文件），打开并加载历史。返回模型与 sha（旧 → 新）。
    private func repository(_ fixture: UIFixture, commits names: [String]) async throws -> (RepositoryModel, [String]) {
        let url = try await fixture.makeRepository("repo-\(UUID().uuidString.prefix(6))")
        var shas: [String] = []
        for name in names {
            try await fixture.commit(["\(name).txt": "\(name)\n"], message: name, in: url)
            shas.append(try await fixture.git("rev-parse", "HEAD", in: url))
        }
        let model = try await fixture.openRepository(url)
        model.ensureHistoryLoaded()
        #expect(await UIProbe.waitUntil { model.history.commits.count == names.count })
        return (model, shas)
    }

    private func subjects(_ fixture: UIFixture, _ model: RepositoryModel) async throws -> [String] {
        try await fixture.git("log", "--format=%s", "--reverse", in: model.root).split(separator: "\n").map(String.init)
    }

    private func head(_ fixture: UIFixture, _ model: RepositoryModel) async throws -> String {
        try await fixture.git("rev-parse", "HEAD", in: model.root)
    }

    private func notices(_ model: RepositoryModel) -> NoticeRecorder {
        let recorder = NoticeRecorder()
        model.onNotice = { text, _ in recorder.texts.append(text) }
        model.onActionNotice = { text, action in
            recorder.texts.append(text)
            recorder.actions.append(action)
        }
        return recorder
    }

    // MARK: - reset

    @Test("reset：soft / mixed 一次确认、hard 两次确认且先把改动存进储藏；状态栏撤销回到原 HEAD")
    func resetModesAndUndo() async throws {
        let fixture = try UIFixture()
        let (model, shas) = try await repository(fixture, commits: ["a", "b", "c"])
        defer { model.stop() }
        let recorder = notices(model)
        let target = try #require(model.history.commits.first { $0.sha == shas[0] })

        // soft
        model.requestReset(to: target, mode: .soft)
        try #require(model.confirmation).action()
        try await waitIdle(model)
        #expect(try await head(fixture, model) == shas[0])
        #expect(try await fixture.git("diff", "--cached", "--name-only", in: model.root).split(separator: "\n").sorted() == ["b.txt", "c.txt"])
        // 撤销 soft：HEAD 回来、暂存区回到原样（没有多余的已暂存改动）。
        guard case .undoHistory(let softUndo) = try #require(recorder.actions.last) else { Issue.record("没有撤销按钮"); return }
        model.undoHistoryChange(softUndo)
        try await waitIdle(model)
        #expect(try await head(fixture, model) == shas[2])
        #expect(try await fixture.git("status", "--porcelain", in: model.root) == "")

        // hard：先确认两次；工作区的改动进储藏。
        try "dirty\n".write(to: model.root.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        model.refreshNow()
        #expect(await UIProbe.waitUntil { model.hasTrackedChanges })
        model.requestReset(to: target, mode: .hard)
        let first = try #require(model.confirmation)
        #expect(first.message.contains("储藏"))
        first.action()
        let second = try #require(model.confirmation)
        #expect(second.title.contains("再确认"))
        #expect(second.message.contains("reflog"))
        model.confirmation = nil
        second.action()
        try await waitIdle(model)
        #expect(try await head(fixture, model) == shas[0])
        #expect(try await fixture.git("status", "--porcelain", in: model.root) == "")
        #expect(try await fixture.git("stash", "list", "--format=%s", in: model.root).contains("uGit: 硬重置到"))
        #expect(recorder.texts.last?.contains("储藏") == true)

        // 撤销 hard（reset --keep）。
        guard case .undoHistory(let hardUndo) = try #require(recorder.actions.last) else { Issue.record("没有撤销按钮"); return }
        model.undoHistoryChange(hardUndo)
        try await waitIdle(model)
        #expect(try await head(fixture, model) == shas[2])

        // 过期的撤销：提示去 reflog，不动仓库。
        model.undoHistoryChange(hardUndo)
        #expect(recorder.texts.last?.contains("reflog") == true)
    }

    @Test("撤销前仓库又变了（之后又提交）：不撤，提示原 HEAD")
    func undoRefusesAfterNewCommit() async throws {
        let fixture = try UIFixture()
        let (model, shas) = try await repository(fixture, commits: ["a", "b"])
        defer { model.stop() }
        let recorder = notices(model)
        let target = try #require(model.history.commits.last)
        model.reset(to: target, mode: .mixed)
        try await waitIdle(model)
        try await fixture.commit(["x.txt": "x\n"], message: "later", in: model.root)
        guard case .undoHistory(let id) = try #require(recorder.actions.last) else { return }
        model.undoHistoryChange(id)
        try await waitIdle(model)
        #expect(try await fixture.git("log", "-1", "--format=%s", in: model.root) == "later")
        #expect(recorder.texts.last?.contains(String(shas[1].prefix(7))) == true)
    }

    // MARK: - 改写历史

    @Test("reword：弹窗 → 保存 → 说明改了；撤销回到原提交")
    func rewordAndUndo() async throws {
        let fixture = try UIFixture()
        let (model, shas) = try await repository(fixture, commits: ["a", "b", "c"])
        defer { model.stop() }
        let recorder = notices(model)
        let middle = try #require(model.history.commits.first { $0.sha == shas[1] })
        model.requestReword(middle)
        #expect(await UIProbe.waitUntil { model.dialog == .reword(middle) })
        model.dialog = nil
        model.reword(middle, message: "b（改过）")
        try await waitIdle(model)
        #expect(try await subjects(fixture, model) == ["a", "b（改过）", "c"])

        guard case .undoHistory(let id) = try #require(recorder.actions.last) else { return }
        model.undoHistoryChange(id)
        try await waitIdle(model)
        #expect(try await head(fixture, model) == shas[2])
    }

    @Test("squash：预填的说明从旧到新拼起来；合成后只剩一个提交")
    func squash() async throws {
        let fixture = try UIFixture()
        let (model, _) = try await repository(fixture, commits: ["base", "one", "two"])
        defer { model.stop() }
        let selected = Array(model.history.commits.prefix(2))  // two, one（新 → 旧）
        model.requestSquash(selected)
        #expect(await UIProbe.waitUntil { model.dialog != nil })
        guard case .squash(let commits, let message) = try #require(model.dialog) else { Issue.record("不是 squash 弹窗"); return }
        #expect(message == "one\n\ntwo")
        model.dialog = nil
        model.squash(commits, message: "one + two")
        try await waitIdle(model)
        #expect(try await subjects(fixture, model) == ["base", "one + two"])
    }

    @Test("reorder：拖到上方的锚点换算；没变序的拖动不执行；执行后顺序改变")
    func reorder() async throws {
        let fixture = try UIFixture()
        let (model, shas) = try await repository(fixture, commits: ["base", "one", "two"])
        defer { model.stop() }
        let commits = model.history.commits  // two, one, base
        // 放在第 0 行上方 = 变成最新；把 one 拖到最上面。
        #expect(CommitTableView.Coordinator.anchor(above: 0, in: commits) == nil)
        #expect(CommitTableView.Coordinator.anchor(above: 2, in: commits) == shas[1])
        #expect(!model.canReorder([shas[1]], before: shas[2]))   // 原位（放回自己上面那行的下方）
        #expect(model.canReorder([shas[1]], before: nil))
        model.requestReorder([shas[1]], before: nil)
        var reordered = false
        for _ in 0..<200 where !reordered {
            let current = try await subjects(fixture, model)
            reordered = model.activity == nil && current == ["base", "two", "one"]
            if !reordered { try await Task.sleep(for: .milliseconds(50)) }
        }
        #expect(reordered)
        try await waitIdle(model)
    }

    @Test("改写已推送的提交：先警告，确认后才执行")
    func publishedWarning() async throws {
        let fixture = try UIFixture()
        let (model, shas) = try await repository(fixture, commits: ["a", "b"])
        defer { model.stop() }
        let bare = try await fixture.makeRepository("bare-\(UUID().uuidString.prefix(6))")
        try await fixture.git("config", "core.bare", "true", in: bare)
        try await fixture.git("remote", "add", "origin", bare.path, in: model.root)
        try await fixture.git("push", "--quiet", "-u", "origin", "main", in: model.root)
        let commit = try #require(model.history.commits.first { $0.sha == shas[1] })
        model.requestReword(commit)
        #expect(await UIProbe.waitUntil { model.confirmation != nil })
        let confirmation = try #require(model.confirmation)
        #expect(confirmation.title.contains("已推送"))
        #expect(model.dialog == nil)
        model.confirmation = nil
        confirmation.action()
        #expect(model.dialog == .reword(commit))
    }

    @Test("拣选到其他分支：先切过去、拣选、留在那里；撤销回到那个分支原来的 HEAD")
    func cherryPickToBranch() async throws {
        let fixture = try UIFixture()
        let (model, shas) = try await repository(fixture, commits: ["base", "feature work"])
        defer { model.stop() }
        try await fixture.git("branch", "target", shas[0], in: model.root)
        model.refreshNow()
        #expect(await UIProbe.waitUntil { model.branches.contains { $0.name == "target" } })
        let recorder = notices(model)
        let commit = try #require(model.history.commits.first)
        model.requestCherryPick([commit], onto: "target")
        try #require(model.confirmation).action()
        try await waitIdle(model)
        #expect(try await fixture.git("branch", "--show-current", in: model.root) == "target")
        #expect(try await fixture.git("log", "-1", "--format=%s", in: model.root) == "feature work")
        guard case .undoHistory(let id) = try #require(recorder.actions.last) else { return }
        model.undoHistoryChange(id)
        try await waitIdle(model)
        #expect(try await head(fixture, model) == shas[0])

        // 已经在目标分支上的提交：不拣选，提示。
        model.requestCherryPick([commit], onto: "main")
        #expect(model.confirmation != nil)
        try await fixture.git("switch", "--quiet", "main", in: model.root)
        model.refreshNow()
        #expect(await UIProbe.waitUntil { model.currentBranchName == "main" })
        model.requestCherryPick([commit], onto: "main")
        try #require(model.confirmation).action()
        try await waitIdle(model)
        #expect(recorder.texts.last?.contains("已在 main 上") == true)
    }

    @Test("拖到分支上：读拖拽会话里的提交，走同一个确认")
    func dropOntoBranch() async throws {
        let fixture = try UIFixture()
        let (model, _) = try await repository(fixture, commits: ["base", "work"])
        defer { model.stop() }
        #expect(!model.dropCommits(onto: "main"))   // 没在拖
        CommitDragSession.shared.begin([try #require(model.history.commits.first)], repository: model.root)
        defer { CommitDragSession.shared.end() }
        #expect(model.dropCommits(onto: "main"))
        #expect(model.confirmation?.title.contains("拣选到 main") == true)
        // 别的仓库拖来的不收。
        CommitDragSession.shared.begin([try #require(model.history.commits.first)], repository: URL(fileURLWithPath: "/elsewhere"))
        model.confirmation = nil
        #expect(!model.dropCommits(onto: "main"))
    }

    // MARK: - 多选比较

    @Test("多选比较：区间 / 两点 / 三点的改动文件；回到单选恢复详情")
    func compare() async throws {
        let fixture = try UIFixture()
        let (model, shas) = try await repository(fixture, commits: ["a", "b", "c"])
        defer { model.stop() }
        let history = model.history
        history.select(shas: [shas[0], shas[2]], repository: model.root, client: model.client)
        #expect(history.selectedSHA == nil)
        #expect(history.selectedSHAs == [shas[2], shas[0]])   // 列表顺序：新 → 旧
        #expect(await UIProbe.waitUntil { history.comparison?.files != nil })
        // 区间：a（根）到 c，从空树算起：三个文件。
        #expect(Set(history.comparison?.files?.map(\.path) ?? []) == ["a.txt", "b.txt", "c.txt"])
        #expect(await UIProbe.waitUntil { if case .loaded = history.diff.state { true } else { false } })

        history.setCompareMode(.twoDot, repository: model.root, client: model.client)
        #expect(await UIProbe.waitUntil { history.comparison?.mode == .twoDot && history.comparison?.files != nil })
        #expect(Set(history.comparison?.files?.map(\.path) ?? []) == ["b.txt", "c.txt"])

        history.setCompareMode(.threeDot, repository: model.root, client: model.client)
        #expect(await UIProbe.waitUntil { history.comparison?.mode == .threeDot && history.comparison?.files != nil })
        #expect(Set(history.comparison?.files?.map(\.path) ?? []) == ["b.txt", "c.txt"])

        history.select(shas: [shas[1]], repository: model.root, client: model.client)
        #expect(history.comparison == nil)
        #expect(history.selectedSHA == shas[1])
        #expect(await UIProbe.waitUntil { history.detail?.files.map(\.path) == ["b.txt"] })
    }

    // MARK: - tag

    @Test("tag：推送单个 / 全部、只删远端、删本地 + 远端（本地裸仓库当 remote）")
    func tags() async throws {
        let fixture = try UIFixture()
        let (model, _) = try await repository(fixture, commits: ["a"])
        defer { model.stop() }
        let bare = try await fixture.makeRepository("bare-\(UUID().uuidString.prefix(6))")
        try await fixture.git("config", "core.bare", "true", in: bare)
        try await fixture.git("remote", "add", "origin", bare.path, in: model.root)
        try await fixture.git("push", "--quiet", "-u", "origin", "main", in: model.root)
        try await fixture.git("tag", "v1", in: model.root)
        try await fixture.git("tag", "-a", "v2", "-m", "two", in: model.root)
        model.refreshNow()
        #expect(await UIProbe.waitUntil { model.tags.count == 2 && model.defaultRemote == "origin" })
        func remoteTags() async throws -> [String] {
            try await fixture.git("tag", "--list", in: bare).split(separator: "\n").map(String.init).sorted()
        }
        let v1 = try #require(model.tags.first { $0.name == "v1" })
        model.pushTag(v1)
        try await waitIdle(model)
        #expect(try await remoteTags() == ["v1"])
        model.pushAllTags()
        try await waitIdle(model)
        #expect(try await remoteTags() == ["v1", "v2"])

        model.confirmDeleteRemoteTag(v1)
        try #require(model.confirmation).action()
        try await waitIdle(model)
        #expect(try await remoteTags() == ["v2"])
        #expect(model.tags.contains { $0.name == "v1" })

        let v2 = try #require(model.tags.first { $0.name == "v2" })
        model.deleteTag(v2, alsoRemote: true)
        try await waitIdle(model)
        #expect(try await remoteTags().isEmpty)
        #expect(await UIProbe.waitUntil { !model.tags.contains { $0.name == "v2" } })

        // 菜单项：有远端时给推送与只删远端。
        let titles = TagActions.actions(repository: model, tag: v1).map(\.title)
        #expect(titles.contains("推送到 origin"))
        #expect(titles.contains("仅删除 origin 上的此 tag…"))
    }

    // MARK: - 纯函数

    @Test("重排是否改变顺序；squash 说明拼法；改写错误文案")
    func pureHelpers() {
        let commits = ["c", "b", "a"].map(CommitFactory.commit)  // 新 → 旧
        // before X = 排到 X 的更旧一侧；b 本来就紧挨在 c 的更旧一侧。
        #expect(!RepositoryModel.reorderChangesOrder(["b"], before: "c", in: commits))
        #expect(RepositoryModel.reorderChangesOrder(["b"], before: "a", in: commits))
        #expect(RepositoryModel.reorderChangesOrder(["b"], before: nil, in: commits))
        #expect(!RepositoryModel.reorderChangesOrder(["c"], before: nil, in: commits))
        #expect(RepositoryModel.reorderChangesOrder(["c"], before: "b", in: commits))
        #expect(!RepositoryModel.reorderChangesOrder(["c"], before: "c", in: commits))
        #expect(RepositoryModel.squashMessage(commits) == "subject a\n\nsubject b\n\nsubject c")
        #expect(RepositoryModel.rewriteErrorMessage(.containsMergeCommits("1234567890")).contains("1234567"))
    }

    @Test("U31：取消后如实报告——拉取到一半、获取完成、推送已完成、什么都没发生")
    func cancellationReports() {
        let before = SyncSnapshot(head: "h1", upstream: "origin/main", ahead: 1, behind: 0)
        // 拉取：取消时已获取、没合并。
        var after = SyncSnapshot(head: "h1", upstream: "origin/main", ahead: 1, behind: 3)
        #expect(RepositoryModel.describeCancellation(kind: .pull, before: before, after: after).text.contains("3 个新提交已获取，尚未合并"))
        // 拉取：停在合并中途。
        after.operation = .merge(GitMergeInfo(head: "x", message: nil))
        let merging = RepositoryModel.describeCancellation(kind: .pull, before: before, after: after)
        #expect(merging.text.contains("合并未完成"))
        #expect(merging.kind == .warning)
        // 拉取：取消时已经合并完。
        #expect(RepositoryModel.describeCancellation(kind: .pull, before: before, after: SyncSnapshot(head: "h2", upstream: "origin/main", ahead: 1, behind: 0))
            .text.contains("已经完成"))
        // 什么都没变。
        #expect(RepositoryModel.describeCancellation(kind: .pull, before: before, after: before).text.contains("没有获取到新内容"))
        #expect(RepositoryModel.describeCancellation(kind: .fetch, before: before, after: before).text.contains("没有更新"))
        #expect(RepositoryModel.describeCancellation(kind: .fetch, before: before, after: SyncSnapshot(head: "h1", ahead: 1, behind: 2))
            .text.contains("落后 2"))
        // 推送：取消时 ahead 已经归零 = 推完了。
        #expect(RepositoryModel.describeCancellation(kind: .push, before: before, after: SyncSnapshot(head: "h1", ahead: 0, behind: 0))
            .text.contains("推送已经完成"))
        #expect(RepositoryModel.describeCancellation(kind: .push, before: before, after: before).text.contains("远端没有更新"))
    }
}

/// 收集状态栏提示。
@MainActor
final class NoticeRecorder {
    var texts: [String] = []
    var actions: [WindowModel.Notice.Action] = []
}
