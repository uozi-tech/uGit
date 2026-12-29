import AppKit
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// 工作树页详情的「未提交的改动」（只读预览）与更改页 diff 工具条并进一行。真实 git（`UIFixture` 隔离配置）。
    @Suite("工作树详情与更改页工具条")
    struct WorktreeDetail {
        private func fileRow(_ name: String, in window: NSWindow) async -> UIProbe.Node? {
            await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains(name) }
        }

        @Test("选中另一个工作树：列出它的改动（分区）、点文件只读显示 diff；没有暂存 / 丢弃，提示在本窗口打开后再提交；干净时说明")
        func previewOtherWorktree() async throws {
            let fixture = try UIFixture()
            let (main, linked) = try await WorktreeChangesTests.makeWorktrees(fixture)
            let window = fixture.makeWindowModel()
            window.open(path: main.path)
            let repository = try #require(window.repository)
            defer { repository.stop() }
            #expect(await UIProbe.waitUntil { repository.layout != nil && repository.status != nil })
            let view = await UIProbe.mount(WorktreesView(window: window, repository: repository), size: NSSize(width: 1200, height: 820))
            defer { UIProbe.close(view) }
            let page = repository.worktreesPage
            #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })

            page.selectedPath = try #require(page.worktrees.first { $0.isLinked }).path
            // 默认是「概览」：打开按钮在这里；标签上带出改动文件数。
            #expect(await UIProbe.waitForNode(in: view) { $0.isButton && $0.label == "在本窗口打开" } != nil)
            #expect(await UIProbe.waitUntil { page.changes.phase == .loaded })
            #expect(await UIProbe.waitForNode(in: view) { $0.label.contains("改动 3") } != nil, "改动标签应带文件数")
            page.detailTab = .changes
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "未提交的改动" } != nil)
            for section in ["已暂存", "未暂存", "未跟踪"] {
                #expect(await UIProbe.waitForNode(in: view) { $0.label == section } != nil, "缺分区标题 \(section)")
            }
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "只读预览：在本窗口打开后可暂存和提交" } != nil)

            let row = try #require(await fileRow("c.txt", in: view), "没有未跟踪文件的行")
            #expect(row.press())
            #expect(await UIProbe.waitUntil { WorktreeChangesTests.loadedText(page.changes.diff)?.addedCount == 1 })
            #expect(page.changes.diff.request.map { WorktreesModel.canonicalPath($0.repository.path) } == WorktreesModel.canonicalPath(linked.path))
            // 只读：工具条上有 diff 控件，没有暂存 / 丢弃；diff 不带按行操作。
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "并排" } != nil)
            let nodes = UIProbe.nodes(in: view)
            #expect(!nodes.contains { $0.isButton && ["暂存文件", "取消暂存文件", "丢弃文件…"].contains($0.label) })
            // 两列：文件列表在左，diff 工具条在右、与列表同一高度起头（不是排在列表下面）。
            func frame(_ node: UIProbe.Node) -> NSRect { (UIProbe.value("accessibilityFrame", of: node.object) as? NSRect) ?? .zero }
            let title = try #require(nodes.first { $0.label == "未提交的改动" })
            let split = try #require(nodes.first { $0.label == "并排" })
            #expect(frame(split).minX > frame(title).maxX, "diff 应在文件列表右边：\(frame(title)) / \(frame(split))")
            #expect(abs(frame(split).midY - frame(title).midY) < 40, "diff 工具条应和列表标题同一行高度附近")

            // 主工作树（本窗口打开的仓库）干净：直接用已读的 status。
            page.selectedPath = try #require(page.mainWorktree).path
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "工作区干净，没有未提交的改动" } != nil)
            #expect(!UIProbe.nodes(in: view).contains { $0.label == "只读预览：在本窗口打开后可暂存和提交" })
        }

        @Test("提交 / 图谱标签：只列独有提交、选中后右边出详情；图谱范围可切到所有工作树；行上标出相对基准的领先落后与改动")
        func commitsAndGraphTabs() async throws {
            let fixture = try UIFixture()
            let setup = try await WorktreeDetailTests.makeSetup(fixture)
            let window = fixture.makeWindowModel()
            window.open(path: setup.main.path)
            let repository = try #require(window.repository)
            defer { repository.stop() }
            #expect(await UIProbe.waitUntil { repository.layout != nil && repository.status != nil })
            let view = await UIProbe.mount(WorktreesView(window: window, repository: repository)
                .environment(HostingServices.live(isRunningTests: true)), size: NSSize(width: 1500, height: 820))
            defer { UIProbe.close(view) }
            let page = repository.worktreesPage
            #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
            // 行：feature 相对 main 独有 2、落后 1，且有未跟踪文件。
            let indicator = await UIProbe.waitForNode(in: view) { $0.label.contains("相对 main 领先 2、落后 1 个提交") }
            #expect(indicator != nil, "工作树行没有相对基准的领先落后")

            page.selectedPath = try #require(page.worktrees.first { !$0.isMain }).path
            page.detailTab = .commits
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "仅本分支" } != nil)
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "2 个提交" } != nil)
            #expect(await UIProbe.waitForNode(in: view) { $0.isButton && $0.label.contains("相对 main") } != nil, "缺基准分支下拉")
            page.history.select(sha: setup.featureHead)
            #expect(await UIProbe.waitUntil { page.history.detail.files.map(\.path) == ["f.txt"] })

            page.detailTab = .graph
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "所有工作树" } != nil)
            #expect(await UIProbe.waitUntil { page.graph.hasLoaded && page.graph.snapshot.rowCount == 4 })
            page.graphScope = .all
            #expect(await UIProbe.waitUntil { page.graph.revisions.count == 3 && page.graph.hasLoaded })
        }

        @Test("概览：标题是最后一次提交的标题；三张状态卡；列出未提交的改动与领先基准的提交，点了去对应标签；动作是带标签的图标钮")
        func overview() async throws {
            let fixture = try UIFixture()
            let setup = try await WorktreeDetailTests.makeSetup(fixture)
            let window = fixture.makeWindowModel()
            window.open(path: setup.main.path)
            let repository = try #require(window.repository)
            defer { repository.stop() }
            #expect(await UIProbe.waitUntil { repository.layout != nil && repository.status != nil })
            let view = await UIProbe.mount(WorktreesView(window: window, repository: repository)
                .environment(HostingServices.live(isRunningTests: true)), size: NSSize(width: 1400, height: 820))
            defer { UIProbe.close(view) }
            let page = repository.worktreesPage
            #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
            let linked = try #require(page.worktrees.first { !$0.isMain })
            page.selectedPath = linked.path

            #expect(await UIProbe.waitForNode(in: view) { $0.label == "feature 2" && !$0.isButton } != nil, "标题应是最后一次提交的标题")
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "1 个文件未提交" } != nil)
            #expect(await UIProbe.waitForNode(in: view) { $0.isButton && $0.label == "领先 main 2 个、落后 1 个提交" } != nil,
                    "相对基准的数字应能点")
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "未发布" } != nil)
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "未提交的改动 · 1" } != nil)
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "领先 main 的提交 · 2" } != nil)
            #expect(await UIProbe.waitForNode(in: view) { $0.isButton && $0.label == "feature 1" } != nil, "领先的提交应列出来")
            for action in ["在 Finder 中显示", "在编辑器中打开", "在终端中打开", "更多工作树操作", "在本窗口打开"] {
                #expect(UIProbe.nodes(in: view).contains { $0.label == action }, "缺动作 \(action)")
            }
            // 原来常驻底栏的显示方式挪进了列表头的菜单。
            #expect(UIProbe.node(identifier: "worktree-display-mode", in: view) == nil)
            #expect(!UIProbe.nodes(in: view).contains { $0.label == "显示在主仓库下" })

            // 点领先的提交：去「提交」标签并选中它。
            let commitRow = try #require(UIProbe.nodes(in: view).first { $0.isButton && $0.label == "feature 1" })
            #expect(commitRow.press())
            #expect(await UIProbe.waitUntil { page.detailTab == .commits })
            #expect(await UIProbe.waitUntil { page.history.selectedCommit?.subject == "feature 1" })

            page.detailTab = .overview
            let viewChanges = try #require(await UIProbe.waitForNode(in: view) { $0.isButton && $0.label == "查看改动" })
            #expect(viewChanges.press())
            #expect(await UIProbe.waitUntil { page.detailTab == .changes })
        }

        @Test("列表头的显示选项：展开后三组都在，勾着当前排序；选「只看有改动的」生效并收起")
        func listOptions() async throws {
            let fixture = try UIFixture()
            let setup = try await WorktreeDetailTests.makeSetup(fixture)
            let window = fixture.makeWindowModel()
            window.open(path: setup.main.path)
            let repository = try #require(window.repository)
            defer { repository.stop() }
            #expect(await UIProbe.waitUntil { repository.layout != nil && repository.status != nil })
            let view = await UIProbe.mount(WorktreesView(window: window, repository: repository)
                .environment(HostingServices.live(isRunningTests: true)), size: NSSize(width: 1200, height: 700))
            defer { UIProbe.close(view) }
            let page = repository.worktreesPage
            #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
            try #require(await UIProbe.waitForNode(in: view) { $0.identifier == "worktree-list-options" }).press()
            #expect(await UIProbe.waitUntil { !(view.childWindows ?? []).isEmpty })
            let panel = try #require(view.childWindows?.first?.contentView)
            for title in [WorktreeListOrder.git.title, "只看有改动的", "隐藏", "显示在主仓库下"] {
                #expect(UIProbe.nodes(in: panel).contains { $0.isButton && $0.label == title }, "缺 \(title)")
            }
            try #require(UIProbe.nodes(in: panel).first { $0.isButton && $0.label == "只看有改动的" }).press()
            #expect(page.onlyWithChanges)
            #expect(await UIProbe.waitUntil { (view.childWindows ?? []).isEmpty })
        }

        @Test("窄窗口的概览：状态卡竖排，不超出详情栏")
        func narrowOverviewLayout() async throws {
            let fixture = try UIFixture()
            let setup = try await WorktreeDetailTests.makeSetup(fixture)
            let window = fixture.makeWindowModel()
            window.open(path: setup.main.path)
            let repository = try #require(window.repository)
            defer { repository.stop() }
            #expect(await UIProbe.waitUntil { repository.layout != nil && repository.status != nil })
            let view = await UIProbe.mount(WorktreesView(window: window, repository: repository)
                .environment(HostingServices.live(isRunningTests: true)), size: NSSize(width: 820, height: 700))
            defer { UIProbe.close(view) }
            let page = repository.worktreesPage
            #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
            page.selectedPath = try #require(page.worktrees.first { !$0.isMain }).path
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "1 个文件未提交" } != nil)
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "未发布" } != nil)
            // 数据分几批到，每批整页重拼：等停下来再取节点。
            await UIProbe.settle(600)
            let changes = try #require(await UIProbe.waitForNode(in: view) { $0.label == "1 个文件未提交" })
            let upstream = try #require(await UIProbe.waitForNode(in: view) { $0.label == "未发布" })
            let changesFrame = try #require(UIProbe.windowFrame(of: changes, in: view))
            let upstreamFrame = try #require(UIProbe.windowFrame(of: upstream, in: view))
            #expect(abs(changesFrame.minX - upstreamFrame.minX) < 2, "窄栏里状态卡应竖排：\(changesFrame) / \(upstreamFrame)")
            let content = try #require(view.contentView)
            let open = try #require(UIProbe.button("在本窗口打开", in: view))
            let openFrame = try #require(UIProbe.windowFrame(of: open, in: view))
            #expect(openFrame.maxX <= content.bounds.width + 1, "主按钮超出窗口：\(openFrame)")
        }

        @Test("窄窗口的图谱标签：右侧提交详情退成上下排，不盖到图谱表格上、不超出窗口")
        func narrowGraphTabLayout() async throws {
            let fixture = try UIFixture()
            let setup = try await WorktreeDetailTests.makeSetup(fixture)
            let window = fixture.makeWindowModel()
            window.open(path: setup.main.path)
            let repository = try #require(window.repository)
            defer { repository.stop() }
            #expect(await UIProbe.waitUntil { repository.layout != nil && repository.status != nil })
            let view = await UIProbe.mount(WorktreesView(window: window, repository: repository)
                .environment(HostingServices.live(isRunningTests: true)), size: NSSize(width: 1000, height: 700))
            defer { UIProbe.close(view) }
            let page = repository.worktreesPage
            #expect(await UIProbe.waitUntil { page.worktrees.count == 2 })
            page.selectedPath = try #require(page.worktrees.first { !$0.isMain }).path
            page.detailTab = .graph
            #expect(await UIProbe.waitUntil { page.graph.hasLoaded })
            page.graph.select(sha: setup.featureHead)
            #expect(await UIProbe.waitUntil { !page.graph.detail.files.isEmpty })
            await UIProbe.settle(200)

            let content = try #require(view.contentView)
            let table = try #require(UIProbe.views(of: GraphTable.self, in: content).first?.enclosingScrollView)
            let tableFrame = table.convert(table.bounds, to: nil)
            let split = try #require(await UIProbe.waitForNode(in: view) { $0.label == "并排" }, "详情里没有 diff 工具条")
            let splitFrame = try #require(UIProbe.windowFrame(of: split, in: view))
            #expect(splitFrame.minX >= tableFrame.maxX - 1, "详情 \(splitFrame) 盖到了图谱表格 \(tableFrame) 上")
            #expect(splitFrame.maxX <= content.bounds.width + 1, "详情超出窗口：\(splitFrame)")
        }

        @Test("工作树目录已经不在：不读 git，给出原因")
        func prunableWorktree() async throws {
            let fixture = try UIFixture()
            let (main, linked) = try await WorktreeChangesTests.makeWorktrees(fixture)
            try FileManager.default.removeItem(at: linked)
            let window = fixture.makeWindowModel()
            window.open(path: main.path)
            let repository = try #require(window.repository)
            defer { repository.stop() }
            #expect(await UIProbe.waitUntil { repository.layout != nil })
            let view = await UIProbe.mount(WorktreesView(window: window, repository: repository), size: NSSize(width: 1100, height: 700))
            defer { UIProbe.close(view) }
            let page = repository.worktreesPage
            #expect(await UIProbe.waitUntil { page.hasPrunable })
            page.detailTab = .changes
            page.selectedPath = try #require(page.worktrees.first { $0.isPrunable }).path
            #expect(await UIProbe.waitForNode(in: view) { $0.label == "工作树的目录已不存在，无法读取其改动。" } != nil)
            if case .unavailable = page.changes.phase {} else { Issue.record("应为 unavailable：\(page.changes.phase)") }
        }

        @Test("更改页：文件标题、diff 控件与「暂存文件」在同一行；窄时按钮收成图标、无障碍标签不变")
        func changesToolbarSingleRow() async throws {
            func toolbarFrames(width: CGFloat) async throws -> (path: NSRect, stage: NSRect, split: NSRect) {
                let fixture = try UIFixture()
                let model = try await UITests.Changes.makeRepository(fixture, files: 2)
                defer { model.stop() }
                let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: width, height: 600))
                defer { UIProbe.close(window) }
                let item = try #require(model.changes.sections.first?.items.first { $0.path == "f001.txt" })
                model.changes.select(item, repository: model.root, client: model.client)
                #expect(await UIProbe.waitUntil { if case .loaded(.text) = model.changes.diff.state { true } else { false } })
                let stage = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "暂存文件" }, "工具条没有「暂存文件」")
                #expect(UIProbe.button("丢弃文件…", in: window) != nil)
                let split = try #require(await UIProbe.waitForNode(in: window) { $0.label == "并排" })
                // 路径是工具条里的静态文字（列表行是按钮，排除掉）。
                let path = try #require(await UIProbe.waitForNode(in: window) { !$0.isButton && $0.label == "f001.txt" }, "工具条没有文件路径")
                await UIProbe.settle(100)
                return (try #require(UIProbe.windowFrame(of: path, in: window)),
                        try #require(UIProbe.windowFrame(of: stage, in: window)),
                        try #require(UIProbe.windowFrame(of: split, in: window)))
            }
            let wide = try await toolbarFrames(width: 1500)
            #expect(abs(wide.path.midY - wide.stage.midY) < 4, "路径 \(wide.path) 与「暂存文件」\(wide.stage) 不在一行")
            #expect(abs(wide.split.midY - wide.stage.midY) < 2, "分段控件与「暂存文件」没对齐")
            #expect(abs(wide.stage.height - DiffToolbarMetrics.controlHeight) < 1, "按钮高 \(wide.stage.height)")
            #expect(wide.stage.width > 50)

            let narrow = try await toolbarFrames(width: 960)
            #expect(narrow.stage.width <= 30, "窄宽度下「暂存文件」没收成图标：\(narrow.stage.width)")
            #expect(abs(narrow.path.midY - narrow.stage.midY) < 4)
        }
    }
}
