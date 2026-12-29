import AppKit
import GitKit
import HostingKit
import SwiftUI
import UAppKitBridge
import XCTest
@testable import uGit

/// 界面成本普查：把各个列表 / 长文本界面在典型与最坏规模下挂起来，量「主线程为一次更新花了多少 CPU」。
///
/// 平时跳过；设 `UI_COST_SURVEY=1`（xcodebuild 用 `TEST_RUNNER_UI_COST_SURVEY=1`）才跑，只打印、不断言毫秒。
/// 用 Release（`-configuration Release ENABLE_TESTABILITY=YES`）量，Debug 的数偏大。
///
/// 量的是主线程 CPU 时间（`CLOCK_THREAD_CPUTIME_ID`）：从触发更新到界面静下来，含 SwiftUI 在之后几轮 runloop 里的
/// 更新、布局与绘制，不含等待；再减去同样时长什么都不做的底数。不开无障碍树（开了每次更新会多算一份）。
nonisolated final class UICostSurveyTests: XCTestCase {
    @MainActor
    final class Stage {
        let window: UIProbe.Window
        let mountCost: Double
        private var idle = 0.0

        init(_ view: some View, size: NSSize) async {
            window = UIProbe.makeWindow(size: size, placement: .transparentOnScreen)
            let start = Self.cpu()
            window.contentView = NSHostingView(rootView: view)
            window.makeKeyAndOrderFront(nil)
            await Self.flush(window)
            await UIProbe.settle(400)
            mountCost = Self.cpu() - start
            await measureIdle()
        }

        /// 重新量底数（挂上以后还在后台加载的页面，等静下来再量一次）。
        func measureIdle() async {
            var samples: [Double] = []
            for _ in 0..<5 {
                let start = Self.cpu()
                await Self.flush(window)
                await UIProbe.settle(40)
                samples.append(Self.cpu() - start)
            }
            idle = samples.sorted()[2]
        }

        static func cpu() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000 }

        static func flush(_ window: NSWindow) async {
            window.contentView?.layoutSubtreeIfNeeded()
            window.contentView?.displayIfNeeded()
        }

        /// 每一轮做一次 `action`，返回扣掉底数后的主线程 CPU 毫秒（从小到大排好）。
        func cost(_ rounds: Int = 12, _ action: (Int) -> Void) async -> [Double] {
            var result: [Double] = []
            for round in 0..<rounds {
                let start = Self.cpu()
                action(round)
                await Self.flush(window)
                await UIProbe.settle(40)
                result.append(max(Self.cpu() - start - idle, 0))
            }
            return result.sorted()
        }

        func scrollViews() -> [NSScrollView] { UIProbe.views(of: NSScrollView.self, in: window.contentView!) }

        /// 最高的、左边缘在 `range` 里的滚动视图滚 `rounds` 次、每次 `step` 点。
        func scroll(in range: ClosedRange<CGFloat> = 0...10_000, rounds: Int = 40, step: CGFloat = 160) async -> [Double] {
            guard let list = scrollViews().filter({ range.contains($0.convert($0.bounds, to: nil).minX) })
                .max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return [] }
            let clip = list.contentView
            return await cost(rounds) { round in
                clip.scroll(to: NSPoint(x: 0, y: CGFloat(round + 1) * step))
                list.reflectScrolledClipView(clip)
            }
        }

        func close() { UIProbe.close(window) }
    }

    @MainActor
    private func report(_ name: String, _ count: Int, _ stage: Stage?, _ values: [(String, [Double])]) {
        var line = "[survey] \(name) n=\(count)"
        if let stage { line += String(format: " mount=%.1f", stage.mountCost) }
        for (key, sorted) in values where !sorted.isEmpty {
            line += String(format: " | %@ p50=%.1f max=%.1f", key, sorted[sorted.count / 2], sorted.last!)
        }
        print(line)
    }

    private func requireEnabled() throws {
        guard ProcessInfo.processInfo.environment["UI_COST_SURVEY"] != nil else { throw XCTSkip("设 UI_COST_SURVEY=1 才跑") }
    }

    override func setUp() async throws {
        try requireEnabled()
        // 跑飞了自己停（要 `-test-timeouts-enabled YES`）。
        executionTimeAllowance = 180
        try await MainActor.run {
            guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕") }
        }
    }

    // MARK: 仓库夹具

    /// `files` 个未跟踪文件（100 个一个目录）。
    @MainActor
    private func changesRepository(_ fixture: UIFixture, files: Int) async throws -> RepositoryModel {
        let url = try await fixture.makeRepository("changes-\(files)")
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
        try writeFiles(files, in: url)
        let model = try await fixture.openRepository(url)
        _ = await UIProbe.waitUntil(timeout: .seconds(60)) { model.changes.totalCount == files }
        XCTAssertEqual(model.changes.totalCount, files)
        return model
    }

    private func writeFiles(_ files: Int, in url: URL) throws {
        for index in 0..<files {
            let file = url.appendingPathComponent(String(format: "src/module-%05d/file-%05d.swift", index / 100, index))
            if index % 100 == 0 {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            FileManager.default.createFile(atPath: file.path, contents: Data("let x = \(index)\n".utf8))
        }
    }

    /// `local` 个本地分支、`remote` 个远端分支、`tags` 个 tag（直接写 packed-refs）。
    @MainActor
    private func refsRepository(_ fixture: UIFixture, local: Int, remote: Int, tags: Int) async throws -> RepositoryModel {
        let url = try await fixture.makeRepository("refs-\(local)-\(remote)")
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
        try await fixture.git("remote", "add", "origin", "https://git.example.com/jacky/repo.git", in: url)
        let head = try await fixture.git("rev-parse", "HEAD", in: url).trimmingCharacters(in: .whitespacesAndNewlines)
        var packed = "# pack-refs with: peeled fully-peeled sorted \n"
        for index in 0..<local { packed += "\(head) refs/heads/\(String(format: "feature/topic-%05d", index))\n" }
        for index in 0..<remote { packed += "\(head) refs/remotes/origin/\(String(format: "feature/remote-%05d", index))\n" }
        for index in 0..<tags { packed += "\(head) refs/tags/\(String(format: "v%05d", index))\n" }
        try packed.write(to: url.appendingPathComponent(".git/packed-refs"), atomically: true, encoding: .utf8)
        let model = try await fixture.openRepository(url)
        _ = await UIProbe.waitUntil(timeout: .seconds(60)) { model.branches.count >= local + remote && model.tags.count == tags }
        XCTAssertGreaterThanOrEqual(model.branches.count, local + remote)
        return model
    }

    // MARK: 更改页

    @MainActor func testChanges() async throws {
        let fixture = try UIFixture()
        for files in [100, 2_000, 20_000] {
            let model = try await changesRepository(fixture, files: files)
            defer { model.stop() }
            let changes = model.changes
            let stage = await Stage(ChangesView(repository: model), size: NSSize(width: 1000, height: 700))
            defer { stage.close() }
            let down = await stage.cost(16) { _ in changes.moveSelection(by: 1, repository: model.root, client: model.client) }
            let all = await stage.cost(6) { round in
                if round % 2 == 0 { changes.selectAll(repository: model.root, client: model.client) }
                else { changes.moveSelection(by: 1, repository: model.root, client: model.client) }
            }
            changes.selectAll(repository: model.root, client: model.client)
            await UIProbe.settle(200)
            let extend = await stage.cost(8) { _ in changes.moveSelection(by: 1, extend: true, repository: model.root, client: model.client) }
            let fold = await stage.cost(8) { round in
                let row = changes.treeRows.first { row in
                    if case .folder(let folder, _) = row { return folder.name.hasPrefix("module-") }
                    return false
                }
                if let row { changes.toggleFolder(row.id) }
            }
            let filter = await stage.cost(6) { round in changes.filterText = String("file-00".prefix(round + 1)) }
            changes.clearFilter()
            await UIProbe.settle(300)
            let scroll = await stage.scroll(in: 0...300)
            report("更改列表", files, stage, [("↓", down), ("全选/取消", all), ("⇧↓", extend), ("折叠", fold), ("过滤一字", filter), ("滚动", scroll)])
        }
    }

    // MARK: 分支页与分支对话框

    @MainActor func testBranches() async throws {
        let fixture = try UIFixture()
        for (local, remote, tags) in [(20, 80, 20), (500, 5_000, 2_000)] {
            let model = try await refsRepository(fixture, local: local, remote: remote, tags: tags)
            defer { model.stop() }
            let total = local + remote + tags
            let page = model.branchesPage
            let stage = await Stage(BranchesView(repository: model), size: NSSize(width: 1000, height: 700))
            let rows = page.sections(branches: model.branches, filter: "").flatMap(\.branches).prefix(12)
            let select = await stage.cost(12) { round in
                page.select(rows[round % rows.count], repository: model.root, client: model.client, remoteNames: model.remoteNames)
            }
            let field = UIProbe.editableTextFields(in: stage.window.contentView!).first
            var typing: [Double] = []
            if let field {
                stage.window.makeFirstResponder(field)
                typing = await stage.cost(6) { round in
                    (field.currentEditor() as? NSTextView)?.insertText(String(Array("topic-")[round]), replacementRange: NSRange(location: NSNotFound, length: 0))
                }
                field.currentEditor()?.selectAll(nil)
                (field.currentEditor() as? NSTextView)?.insertText("", replacementRange: NSRange(location: 0, length: 6))
            }
            await UIProbe.settle(300)
            let scroll = await stage.scroll(in: 0...300)
            report("分支列表", total, stage, [("选中", select), ("过滤一字", typing), ("滚动", scroll)])
            stage.close()

            let commit = CommitFactory.commits(1)[0]
            let window = fixture.makeWindowModel()
            let pick = await Stage(RepositoryDialogView(window: window, repository: model, dialog: .cherryPickTo([commit])), size: NSSize(width: 700, height: 600))
            let picked = await self.press(pick, prefix: "feature/topic-", rounds: 8)
            let pickScroll = await pick.scroll()
            report("拣选到…（本地分支）", local, pick, [("点选", picked), ("滚动", pickScroll)])
            pick.close()

            let choose = await Stage(BranchDialogView(repository: model, dialog: .chooseBranch(.merge, preselected: nil)), size: NSSize(width: 700, height: 600))
            let chooseScroll = await choose.scroll()
            report("选分支对话框", local + remote, choose, [("滚动", chooseScroll)])
            choose.close()

            let filter = await Stage(AppKitPane { BranchFilterPanelView(branches: model.branches, selected: nil) { _ in } }, size: NSSize(width: 320, height: 480))
            var filterTyping: [Double] = []
            if let field = UIProbe.editableTextFields(in: filter.window.contentView!).first {
                filter.window.makeFirstResponder(field)
                filterTyping = await filter.cost(6) { round in
                    (field.currentEditor() as? NSTextView)?.insertText(String(Array("remote")[round]), replacementRange: NSRange(location: NSNotFound, length: 0))
                }
            }
            report("分支过滤面板", local + remote, filter, [("过滤一字", filterTyping), ("滚动", await filter.scroll())])
            filter.close()
        }
    }

    /// 点按钮行（无障碍默认动作）量不带 AX 树的成本做不到：这里把鼠标点直接送进窗口。
    @MainActor
    private func press(_ stage: Stage, prefix: String, rounds: Int) async -> [Double] {
        guard let list = stage.scrollViews().max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return [] }
        let frame = list.convert(list.bounds, to: nil)
        return await stage.cost(rounds) { round in
            let point = NSPoint(x: frame.midX, y: frame.maxY - 14 - CGFloat(round % 7) * 29)
            stage.window.sendEvent(UIProbe.mouseEvent(.leftMouseDown, at: point, in: stage.window))
            stage.window.sendEvent(UIProbe.mouseEvent(.leftMouseUp, at: point, in: stage.window))
        }
    }

    // MARK: 提交详情：文件列表、长说明

    @Observable final class Selection { var path: String? }

    private struct FileListHost: View {
        let repository: RepositoryModel
        let files: [GitChangedFile]
        let selection: Selection
        var body: some View {
            CommitFileList(repository: repository, files: files, isLoading: false, selectedPath: selection.path) { selection.path = $0.path }
        }
    }

    @MainActor func testCommitDetail() async throws {
        let fixture = try UIFixture()
        let model = try await changesRepository(fixture, files: 1)
        defer { model.stop() }
        for count in [100, 5_000, 20_000] {
            let files = (0..<count).map { GitChangedFile(status: .modified, path: String(format: "Sources/Module%03d/File%05d.swift", $0 / 100, $0)) }
            let selection = Selection()
            let stage = await Stage(FileListHost(repository: model, files: files, selection: selection), size: NSSize(width: 320, height: 700))
            let select = await stage.cost(12) { selection.path = files[$0].path }
            let scroll = await stage.scroll()
            report("提交文件列表", count, stage, [("选中", select), ("滚动", scroll)])
            stage.close()
        }
        for lines in [40, 3_000] {
            var commit = CommitFactory.commits(1)[0]
            commit.body = (0..<lines).map { "Line \($0): a reasonably long line of the commit description, wrapped in the inspector." }.joined(separator: "\n")
            let stage = await Stage(CommitSummaryHeader(repository: model, commit: commit)
                .environment(HostingServices.live(isRunningTests: true)), size: NSSize(width: 600, height: 420))
            var width: CGFloat = 600
            let resize = await stage.cost(8) { _ in
                width -= 6
                stage.window.setContentSize(NSSize(width: width, height: 420))
            }
            report("提交说明（行）", lines, stage, [("改宽", resize)])
            stage.close()
        }
    }

    // MARK: 提交编辑区、命令输出

    @MainActor func testLongText() async throws {
        let fixture = try UIFixture()
        let model = try await changesRepository(fixture, files: 1)
        defer { model.stop() }
        for lines in [20, 2_000, 10_000] {
            model.changes.draft.summary = "title"
            model.changes.draft.body = (0..<lines).map { "- line \($0) of a generated description with 中文 text" }.joined(separator: "\n")
            let stage = await Stage(CommitEditor(repository: model, draft: model.changes.draft), size: NSSize(width: 340, height: 320))
            let text = UIProbe.views(of: NSTextView.self, in: stage.window.contentView!).max { $0.string.utf16.count < $1.string.utf16.count }
            var typing: [Double] = []
            if let text {
                stage.window.makeFirstResponder(text)
                text.setSelectedRange(NSRange(location: 10, length: 0))
                typing = await stage.cost(12) { _ in text.insertText("a", replacementRange: NSRange(location: NSNotFound, length: 0)) }
            }
            report("提交说明编辑（行）", lines, stage, [("打一字", typing)])
            stage.close()
        }
        for lines in [50, 2_000, 20_000] {
            let detail = (0..<lines).map { "\u{1B}[31merror\u{1B}[0m: src/file-\($0).ts:12:5 something went wrong here" }.joined(separator: "\n")
            let alert = RepositoryAlert(title: "提交失败", message: "钩子失败", detail: detail)
            let stage = await Stage(RepositoryAlertModal(alert: alert, onDismiss: {}), size: NSSize(width: 800, height: 600))
            report("命令输出（行）", lines, stage, [("滚动", await stage.scroll(rounds: 20))])
            stage.close()
        }
    }

    // MARK: 储藏、检查、清理审阅

    @MainActor func testStashChecksCleanup() async throws {
        let fixture = try UIFixture()
        for files in [100, 5_000] {
            let model = try await changesRepository(fixture, files: files)
            defer { model.stop() }
            let stage = await Stage(StashComposerDialog(repository: model, draft: StashDraft(sections: model.changes.sections)), size: NSSize(width: 700, height: 700))
            let toggled = await press(stage, prefix: "", rounds: 8)
            report("储藏对话框（文件）", files, stage, [("勾选", toggled), ("滚动", await stage.scroll())])
            stage.close()
        }
        for count in [10, 200] {
            let checks = (0..<count).map {
                CommitCheck(source: .checkRun, name: "build (\($0))", state: $0 % 9 == 0 ? .failure : .success, rawState: "success",
                            description: "Successful in 2m", targetURL: URL(string: "https://ci.example.com/runs/\($0)"), appName: "GitHub Actions")
            }
            let stage = await Stage(CommitChecksPanel(summary: CommitStatusSummary(state: .success, checks: checks), entry: nil, onOpen: { _ in }), size: NSSize(width: 400, height: 500))
            report("CI 检查列表", count, stage, [("滚动", await stage.scroll(rounds: 20, step: 60))])
            stage.close()
        }
        for count in [20, 500] {
            let center = CleanupCenter()
            let items = (0..<count).map { index in
                CleanupCenter.Item(repositoryPath: "/tmp/repo-\(index / 100)", repositoryTitle: "repo-\(index / 100)",
                                   item: .surveySample(index))
            }
            let request = CleanupCenter.Request(id: UUID(), items: items, createdAt: Date())
            let stage = await Stage(CleanupReviewSheet(center: center, request: request), size: NSSize(width: 800, height: 700))
            let toggled = await press(stage, prefix: "", rounds: 8)
            report("清理审阅", count, stage, [("勾选", toggled), ("滚动", await stage.scroll(rounds: 20))])
            stage.close()
        }
    }

    // MARK: 仓库列表、⌘K

    @MainActor func testLibrary() async throws {
        for count in [30, 1_000] {
            let fixture = try UIFixture()
            try fixture.seed((0..<count).map { "/tmp/none/group-\($0 / 20)/repository-\($0)" })
            let window = fixture.makeWindowModel()
            window.isSwitcherPresented = true
            let stage = await Stage(RepositorySwitcher(window: window), size: NSSize(width: 900, height: 600))
            let move = await stage.cost(12) { _ in
                NSApp.sendEvent(UIProbe.keyEvent(UIProbe.Key.down, characters: String(UnicodeScalar(NSDownArrowFunctionKey)!), in: stage.window))
            }
            var typing: [Double] = []
            if let field = UIProbe.editableTextFields(in: stage.window.contentView!).first {
                stage.window.makeFirstResponder(field)
                typing = await stage.cost(6) { round in
                    (field.currentEditor() as? NSTextView)?.insertText(String(Array("reposi")[round]), replacementRange: NSRange(location: NSNotFound, length: 0))
                }
            }
            report("⌘K 仓库", count, stage, [("↓", move), ("打一字", typing), ("滚动", await stage.scroll())])
            stage.close()
        }
    }

    // MARK: PR 讨论

    @MainActor func testConversation() async throws {
        for count in [10, 100, 400] {
            let harness = try await PullRequestDetailHarness()
            defer { harness.repository.stop() }
            Self.stubComments(count, harness)
            await harness.select()
            let stage = await Stage(PullRequestsView(repository: harness.repository).environment(harness.hosting), size: NSSize(width: 1200, height: 800))
            await UIProbe.settle(600)
            let scroll = await stage.scroll(in: 200...1200, rounds: 60)
            report("PR 讨论（评论）", count, stage, [("滚动", scroll)])
            stage.close()
        }
    }

    @MainActor private static func stubComments(_ count: Int, _ harness: PullRequestDetailHarness) {
        let body = "**Note** on `foo()`:\\n\\n- first item\\n- second item with [link](https://example.com)\\n\\n```swift\\nlet x = 1\\nlet y = 2\\n```\\n\\nLonger paragraph of text that wraps over several lines in the detail column, 含中文说明，用来占几行。"
        let comments = (0..<count).map { index in
            "{ \"id\": \(1000 + index), \"user\": { \"id\": 7, \"login\": \"jacky\" }, \"body\": \"#\(index) \(body)\", \"html_url\": \"https://git.example.com:3000/c/\(index)\", \"created_at\": \"2024-06-03T11:00:00Z\" }"
        }
        harness.stub.on("\(PullRequestDetailHarness.api)/issues/6/comments", pagedItems: comments)
        harness.stub.on("\(PullRequestDetailHarness.api)/pulls/6/reviews", pagedItems: [])
    }

    // MARK: 托管列表

    @MainActor func testHostingLists() async throws {
        for count in [20, 200] {
            let harness = try await PullRequestDetailHarness()
            defer { harness.repository.stop() }
            harness.stub.on("\(PullRequestDetailHarness.api)/pulls", pagedItems: (0..<count).map { index in
                PullRequestDetailHarness.pullJSON(mergeable: nil).replacingOccurrences(of: "\"number\": 6", with: "\"number\": \(1000 + index)")
            })
            harness.model.loadPullRequests(force: true)
            await UIProbe.settle(800)
            let stage = await Stage(PullRequestsView(repository: harness.repository).environment(harness.hosting), size: NSSize(width: 1200, height: 800))
            await UIProbe.settle(600)
            report("PR 列表", harness.model.pullRequests.count, stage, [("滚动", await stage.scroll(in: 0...200, rounds: 20))])
            stage.close()
        }
        for count in [20, 1_000] {
            let names = (0..<count).map { "label-\($0)" }
            let selection = Selection()
            let stage = await Stage(PickerHost(names: names, selection: selection), size: NSSize(width: 320, height: 400))
            let select = await stage.cost(10) { selection.path = names[$0] }
            report("标签 / 指派人选择", count, stage, [("选中", select), ("滚动", await stage.scroll(rounds: 20))])
            stage.close()
        }
    }

    private struct PickerHost: View {
        let names: [String]
        let selection: Selection
        var body: some View {
            AppKitPane {
                HostingPickerView(HostingPicker(searchPlaceholder: "过滤", options: {
                    names.map { name in
                        .init(id: name, isSelected: name == selection.path, spoken: name, matches: { name.contains($0) }, label: [HostingPickerLabel.title(name)]) { selection.path = name }
                    }
                }, load: { .loaded }, loadingText: "", emptyText: "", failedText: { $0 }, isBusy: { false }, onRetry: {}), onClose: {})
            }
        }
    }

    @MainActor func testRepositoryLibraryAndStashes() async throws {
        for count in [30, 1_000] {
            let fixture = try UIFixture()
            try fixture.seed((0..<count).map { "/tmp/none/group-\($0 / 20)/repository-\($0)" })
            let groups = RepositoryGrouping.groups(for: fixture.library.items)
            let stage = await Stage(RepositoryLibraryList(groups: groups, currentPath: nil, onOpen: { _ in }, onRename: { _ in }, onReveal: { _ in },
                                                          onRemove: { _ in }), size: NSSize(width: 360, height: 600))
            report("仓库列表", count, stage, [("滚动", await stage.scroll(rounds: 20))])
            stage.close()
        }
    }

    // MARK: 别的列表

    @MainActor func testMoreLists() async throws {
        for count in [100, 2_000] {
            let fixture = try UIFixture()
            let repository = try await refsRepository(fixture, local: count, remote: 0, tags: 0)
            repository.stop()
            _ = await fixture.library.add([repository.root])
            let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil, store: nil, center: CleanupCenter())
            model.present(scope: .all)
            _ = await UIProbe.waitUntil(timeout: .seconds(120)) { model.hasScanned && !model.isScanning }
            let stage = await Stage(CleanupWindowView(model: model), size: NSSize(width: 1120, height: 720))
            let rows = Array(model.allRows.filter { model.isSelectable($0) }.prefix(12))
            let toggled = await stage.cost { model.toggle(rows[$0 % rows.count]) }
            let focused = await stage.cost { model.focusedID = rows[$0 % rows.count].id }
            report("清理窗口列表", model.allRows.count, stage, [("勾选", toggled), ("移动焦点（含右栏）", focused), ("滚动", await stage.scroll(in: 0...200, rounds: 20))])
            stage.close()
        }
        do {
            let fixture = try UIFixture()
            let repository = try await manyWorktrees(fixture)
            defer { repository.stop() }
            let stage = await Stage(StashView(repository: repository), size: NSSize(width: 1200, height: 760))
            report("储藏列表", repository.stashes.count, stage, [("滚动", await stage.scroll(in: 0...200, rounds: 14))])
            stage.close()
            let trees2 = await Stage(WorktreesView(window: fixture.makeWindowModel(), repository: repository), size: NSSize(width: 1200, height: 760))
            await UIProbe.settle(6_000)
            await trees2.measureIdle()
            let paths = repository.worktreesPage.worktrees.map(\.path)
            let scroll = await trees2.scroll(in: 0...200, rounds: 16)
            let select = await trees2.cost { repository.worktreesPage.selectedPath = paths[$0 % paths.count] }
            report("工作树列表", paths.count, trees2, [("滚动", scroll), ("选中（含右栏）", select)])
            trees2.close()
        }
        do {
            let harness = try await PullRequestDetailHarness()
            defer { harness.repository.stop() }
            harness.stub.on("\(PullRequestDetailHarness.api)/issues", pagedItems: (0..<200).map { index in
                "{ \"id\": \(index), \"number\": \(500 + index), \"title\": \"登录页在窄窗口里排版错位，按钮跑到了输入框外面，第 \(index) 个问题的标题比较长\", \"state\": \"open\", \"user\": { \"id\": 7, \"login\": \"jacky\" }, \"assignees\": [{ \"id\": 7, \"login\": \"jacky\" }], \"labels\": [{ \"id\": 1, \"name\": \"bug\", \"color\": \"ee0701\" }, { \"id\": 2, \"name\": \"good first issue\", \"color\": \"7057ff\" }], \"comments\": 3, \"html_url\": \"https://git.example.com:3000/i/\(index)\", \"created_at\": \"2024-06-03T11:00:00Z\", \"updated_at\": \"2024-06-03T11:00:00Z\", \"body\": \"text\" }"
            })
            let stage = await Stage(IssuesView(repository: harness.repository).environment(harness.hosting), size: NSSize(width: 1200, height: 800))
            await UIProbe.settle(1_500)
            // 先滚到底几次，把后面的页读进来。
            for _ in 0..<8 {
                for list in stage.scrollViews() where list.convert(list.bounds, to: nil).minX < 200 {
                    let bottom = (list.documentView?.frame.height ?? 0) - list.contentView.bounds.height
                    list.contentView.scroll(to: NSPoint(x: 0, y: max(0, bottom)))
                    list.reflectScrolledClipView(list.contentView)
                }
                await UIProbe.settle(500)
            }
            report("Issue 列表", harness.model.issues.listed.count, stage, [("滚动", await stage.scroll(in: 0...200, rounds: 20))])
            stage.close()

            harness.stub.fallback { request in
                if request.path.hasSuffix("/user") { return (200, Data(#"{ "id": 7, "login": "jacky" }"#.utf8)) }
                guard request.path.hasSuffix("/repos/search") else { return (200, Data("[]".utf8)) }
                let page = request.url.query()?.split(separator: "&").first { $0.hasPrefix("page=") }.flatMap { Int($0.dropFirst(5)) } ?? 1
                let items = ((page - 1) * 50..<page * 50).filter { $0 < 400 }.map { index in
                    "{ \"id\": \(index), \"owner\": { \"id\": 7, \"login\": \"owner-\(index / 40)\" }, \"name\": \"repo-\(index)\", \"full_name\": \"owner-\(index / 40)/repo-\(index)\", \"private\": true, \"html_url\": \"https://git.example.com:3000/r/\(index)\", \"default_branch\": \"main\" }"
                }
                return (200, Data("{ \"ok\": true, \"data\": [\(items.joined(separator: ","))] }".utf8))
            }
            let picker = await Stage(AppKitPane { HostedRepositoryPicker(scope: .gitea, hosting: harness.hosting) { _ in } }, size: NSSize(width: 560, height: 500))
            await UIProbe.settle(1_500)
            report("克隆：托管仓库", harness.hosting.repositoryList.repositories.count, picker, [("滚动", await picker.scroll(rounds: 20))])
            picker.close()
        }
    }

    /// 80 个工作树、80 份储藏。
    @MainActor private func manyWorktrees(_ fixture: UIFixture) async throws -> RepositoryModel {
        let url = try await fixture.makeRepository("many")
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
        let trees = try fixture.makeDirectory("trees")
        for index in 0..<80 {
            try await fixture.git("worktree", "add", "-q", "-b", "agent/topic-\(index)", trees.appendingPathComponent("tree-\(index)").path, in: url)
            try "line \(index)\n".write(to: url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            try await fixture.git("stash", "push", "-q", "-m", "work in progress number \(index)", in: url)
        }
        let repository = try await fixture.openRepository(url)
        _ = await UIProbe.waitUntil(timeout: .seconds(30)) { repository.stashes.count == 80 }
        return repository
    }

    // MARK: 采样

    /// 给 `sample` 用：反复做同一件事 12 秒。`UI_COST_PROFILE=<名字>` 选做什么。
    @MainActor func testProfile() async throws {
        guard let name = ProcessInfo.processInfo.environment["UI_COST_PROFILE"] else { throw XCTSkip("设 UI_COST_PROFILE=<名字> 才跑") }
        let fixture = try UIFixture()
        var deadline = Date(timeIntervalSinceNow: 14)
        func loop(_ stage: Stage, _ action: (Int) -> Void) async {
            FileManager.default.createFile(atPath: "/tmp/ugit-profile-ready", contents: nil)
            var round = 0
            while Date() < deadline {
                action(round)
                await Stage.flush(stage.window)
                await UIProbe.settle(8)
                round += 1
            }
            stage.close()
        }
        switch name {
        case "files":
            let files = (0..<20_000).map { GitChangedFile(status: .modified, path: String(format: "Sources/Module%03d/File%05d.swift", $0 / 100, $0)) }
            let model = try await changesRepository(fixture, files: 1)
            let stage = await Stage(FileListHost(repository: model, files: files, selection: Selection()), size: NSSize(width: 320, height: 700))
            guard let list = stage.scrollViews().first else { return }
            await loop(stage) { round in
                list.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(round % 3_000) * 160))
                list.reflectScrolledClipView(list.contentView)
            }
            model.stop()
        case "extend", "down", "filter":
            let model = try await changesRepository(fixture, files: name == "filter" ? 20_000 : 2_000)
            let changes = model.changes
            let stage = await Stage(ChangesView(repository: model), size: NSSize(width: 1000, height: 700))
            await loop(stage) { round in
                switch name {
                case "extend": changes.moveSelection(by: round % 40 < 20 ? 1 : -1, extend: true, repository: model.root, client: model.client)
                case "down": changes.moveSelection(by: round % 40 < 20 ? 1 : -1, repository: model.root, client: model.client)
                default: changes.filterText = String("file-00".prefix(round % 7 + 1))
                }
            }
            model.stop()
        case "palette":
            try fixture.seed((0..<1_000).map { "/tmp/none/group-\($0 / 20)/repository-\($0)" })
            let window = fixture.makeWindowModel()
            window.isSwitcherPresented = true
            let stage = await Stage(RepositorySwitcher(window: window), size: NSSize(width: 900, height: 600))
            guard let field = UIProbe.editableTextFields(in: stage.window.contentView!).first else { return }
            stage.window.makeFirstResponder(field)
            await loop(stage) { round in
                let editor = field.currentEditor() as? NSTextView
                editor?.insertText(String("reposi".prefix(round % 6 + 1)), replacementRange: NSRange(location: 0, length: editor?.string.utf16.count ?? 0))
            }
        case "worktrees":
            let repository = try await manyWorktrees(fixture)
            let stage = await Stage(WorktreesView(window: fixture.makeWindowModel(), repository: repository), size: NSSize(width: 1200, height: 760))
            await UIProbe.settle(6_000)
            guard let list = UIProbe.views(of: NativeListTable.self, in: stage.window.contentView!).first?.enclosingScrollView else { return }
            deadline = Date(timeIntervalSinceNow: 14)
            await loop(stage) { round in
                list.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(round % 16) * 160))
                list.reflectScrolledClipView(list.contentView)
            }
            repository.stop()
        case "conversation":
            let harness = try await PullRequestDetailHarness()
            Self.stubComments(400, harness)
            await harness.select()
            let stage = await Stage(PullRequestsView(repository: harness.repository).environment(harness.hosting), size: NSSize(width: 1200, height: 800))
            await UIProbe.settle(600)
            guard let list = stage.scrollViews().filter({ $0.convert($0.bounds, to: nil).minX > 200 })
                .max(by: { ($0.documentView?.frame.height ?? 0) < ($1.documentView?.frame.height ?? 0) }) else { return }
            await loop(stage) { round in
                list.contentView.scroll(to: NSPoint(x: 0, y: CGFloat(round % 300) * 160))
                list.reflectScrolledClipView(list.contentView)
            }
            harness.repository.stop()
        case "summary":
            let model = try await changesRepository(fixture, files: 1)
            var commit = CommitFactory.commits(1)[0]
            commit.body = (0..<3_000).map { "Line \($0): a reasonably long line of the commit description, wrapped in the inspector." }.joined(separator: "\n")
            FileManager.default.createFile(atPath: "/tmp/ugit-profile-ready", contents: nil)
            while Date() < deadline {
                let stage = await Stage(CommitSummaryHeader(repository: model, commit: commit)
                    .environment(HostingServices.live(isRunningTests: true)), size: NSSize(width: 600, height: 420))
                stage.close()
            }
            model.stop()
        default: XCTFail("没有这个：\(name)")
        }
    }

    // MARK: 空闲

    @MainActor func testIdle() async throws {
        let fixture = try UIFixture()
        let model = try await changesRepository(fixture, files: 500)
        defer { model.stop() }
        let stage = await Stage(ChangesView(repository: model), size: NSSize(width: 1000, height: 700))
        await UIProbe.settle(1500)
        let start = Stage.cpu()
        await UIProbe.settle(5_000)
        print(String(format: "[survey] 更改页空闲 5 秒主线程 CPU=%.1fms", Stage.cpu() - start))
        stage.close()
    }
}

extension ControlCleanupItem {
    static func surveySample(_ index: Int) -> ControlCleanupItem {
        ControlCleanupItem(id: "branch:refs/heads/topic-\(index)", kind: "branch", name: "feature/topic-\(index)", sha: CommitFactory.sha(index),
                           verdict: index % 3 == 0 ? "review" : "safe", reasons: ["ancestor"], token: "t\(index)")
    }
}
