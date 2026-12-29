import AppKit
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// 导航轨的三个新页（图谱 / 工作树 / 配置）、U6 页面保活、U15 栏宽可调。
    @Suite("导航与页面保活")
    struct Navigation {
        private let size = NSSize(width: 1200, height: 720)

        private func openRepository(_ fixture: UIFixture, commits: Int = 30) async throws -> (WindowModel, URL) {
            let url = try await fixture.makeRepository("nav")
            for index in 0..<commits {
                try await fixture.commit(["f.txt": "\(index)\n"], message: "commit \(index)", in: url)
            }
            try await fixture.git("branch", "side", "HEAD~1", in: url)
            let model = fixture.makeWindowModel()
            model.open(path: url.path)
            let repository = try #require(model.repository)
            #expect(await UIProbe.waitUntil { repository.status != nil })
            return (model, url)
        }

        @Test("导航轨 9 项，Issue 紧跟 PR（⌘6），⌘7–9 对应图谱 / 工作树 / 配置；按下后进入对应页并加载数据")
        func railAndShortcuts() async throws {
            #expect(WorkspaceSection.allCases.map(\.title) == ["更改", "历史", "分支", "储藏", "PR", "Issue", "图谱", "工作树", "配置"])
            #expect(WorkspaceSection.allCases.map(\.shortcut) == ["1", "2", "3", "4", "5", "6", "7", "8", "9"])

            let fixture = try UIFixture()
            let (model, _) = try await openRepository(fixture)
            let window = await UIProbe.mount(MainWindowView(window: model).environment(HostingServices.live(isRunningTests: true)), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }
            let repository = try #require(model.repository)

            let graphButton = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "图谱" })
            #expect(graphButton.press())
            #expect(await UIProbe.waitUntil { model.section == .graph && repository.graph.hasLoaded })
            #expect(repository.graph.snapshot.rowCount == 30)
            #expect(await UIProbe.waitUntil { !UIProbe.views(of: GraphTable.self, in: window.contentView!).isEmpty })

            let worktrees = try #require(UIProbe.button("工作树", in: window))
            #expect(worktrees.press())
            #expect(await UIProbe.waitUntil { model.section == .worktrees && repository.worktreesPage.hasLoaded })
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier.hasPrefix("worktree-row:") } != nil)

            let config = try #require(UIProbe.button("配置", in: window))
            #expect(config.press())
            #expect(await UIProbe.waitUntil { model.section == .config && repository.configEditor.hasLoaded })
            #expect(repository.configEditor.text.contains("[core]"))
        }

        @Test("U6 保活：切走再切回，历史表格不重建、滚动位置与选中都在；藏起来的页 AppKit 视图 isHidden、AX 里看不到")
        func keepAlive() async throws {
            let fixture = try UIFixture()
            let (model, _) = try await openRepository(fixture, commits: 60)
            let window = await UIProbe.mount(MainWindowView(window: model).environment(HostingServices.live(isRunningTests: true)), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }
            let repository = try #require(model.repository)
            let content = try #require(window.contentView)

            model.selectSection(.history)
            #expect(await UIProbe.waitUntil { repository.history.commits.count == 60 })
            #expect(await UIProbe.waitUntil { !UIProbe.views(of: CommitTable.self, in: content).isEmpty })
            let table = try #require(UIProbe.views(of: CommitTable.self, in: content).first)
            let scroll = try #require(table.enclosingScrollView)
            let sha = repository.history.commits[40].sha
            repository.history.select(sha: sha, repository: repository.root, client: repository.client)
            table.scrollRowToVisible(55)
            await UIProbe.settle(100)
            let offset = scroll.contentView.bounds.origin.y
            #expect(offset > 0)

            model.selectSection(.graph)
            #expect(await UIProbe.waitUntil { scroll.isHidden })
            #expect(model.retainedSections == [.changes, .history, .graph])
            // 藏起来的历史页不在 AX 树里（「历史」这个分栏标题只在历史页里出现）。
            #expect(await UIProbe.waitUntil { !UIProbe.nodes(in: window).contains { $0.label == "历史" && !$0.isButton } })

            model.selectSection(.history)
            #expect(await UIProbe.waitUntil { !scroll.isHidden })
            let after = try #require(UIProbe.views(of: CommitTable.self, in: content).first)
            #expect(after === table, "切回来应是同一个表格，不是重建的")
            #expect(scroll.contentView.bounds.origin.y == offset)
            #expect(table.selectedRow == 40)

            // 换仓库：保活的页清空，只留当前页。
            let other = try await fixture.makeRepository("other")
            try await fixture.commit(["x": "1\n"], message: "x", in: other)
            model.open(path: other.path)
            #expect(model.retainedSections == [.history])
        }

        @Test("直接打开分支页：藏着的更改页列表不抢焦点；有焦点的表格切走后藏起来、交出焦点，马上切回来的不藏")
        func hiddenPagesReleaseFocus() async throws {
            let fixture = try UIFixture()
            let (model, url) = try await openRepository(fixture, commits: 5)
            defer { model.closeRepository() }
            try "x".write(to: url.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
            let repository = try #require(model.repository)
            repository.refreshNow()
            #expect(await UIProbe.waitUntil { repository.status?.entries.isEmpty == false })
            model.selectSection(.branches)
            let window = await UIProbe.mount(MainWindowView(window: model).environment(HostingServices.live(isRunningTests: true)), size: size)
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            await UIProbe.settle(300)
            let hidden = try #require(UIProbe.views(of: NativeListTable.self, in: content).first { $0.isHiddenOrHasHiddenAncestor })
            #expect(window.firstResponder !== hidden)

            model.selectSection(.history)
            #expect(await UIProbe.waitUntil { UIProbe.views(of: CommitTable.self, in: content).contains { $0 === window.firstResponder } })
            let scroll = try #require((window.firstResponder as? CommitTable)?.enclosingScrollView)
            scroll.applyScreenHidden(true)
            #expect(!scroll.isHidden, "有焦点时等这一轮更新完再藏")
            scroll.applyScreenHidden(false)
            await UIProbe.settle(50)
            #expect(!scroll.isHidden)

            model.selectSection(.branches)
            #expect(await UIProbe.waitUntil { scroll.isHidden })
            #expect(!(window.firstResponder is CommitTable))
        }

        @Test("图谱页与右侧助手面板共存：最小窗宽 900 开着助手，图谱栏让出地方，详情栏留够 260、不溢出窗口")
        func graphCoexistsWithAssistant() async throws {
            let fixture = try UIFixture()
            let environment = fixture.environment
            let hub = AgentHub(
                ai: AIServices.inMemory(defaults: fixture.defaults),
                access: RepositoryAccess(defaults: fixture.defaults),
                reviews: ReviewCenter(client: { environment.client }),
                hosting: nil,
                chats: AgentHub.makeChatContainer(inMemory: true)
            )
            let url = try await fixture.makeRepository("assist")
            for index in 0..<5 { try await fixture.commit(["f.txt": "\(index)\n"], message: "commit \(index)", in: url) }
            let model = WindowModel(library: fixture.library, environment: environment, credentials: fixture.credentials, hub: hub)
            model.open(path: url.path)
            let assistant = try #require(model.assistant)
            assistant.isPresented = true
            model.selectSection(.graph)

            let window = await UIProbe.mount(MainWindowView(window: model).environment(HostingServices.live(isRunningTests: true)),
                                             size: NSSize(width: 900, height: 600))
            defer { model.closeRepository(); UIProbe.close(window) }
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { !UIProbe.views(of: GraphTable.self, in: content).isEmpty })
            await UIProbe.settle(200)
            let table = try #require(UIProbe.views(of: GraphTable.self, in: content).first)
            let scroll = try #require(table.enclosingScrollView)
            let graphFrame = scroll.convert(scroll.bounds, to: nil)
            // 默认 620 的图谱栏放不下，被压窄；右边还要留出详情栏（≥ 260）和助手面板（380）。
            #expect(graphFrame.width < 620, "图谱栏没让出地方：\(graphFrame)")
            #expect(graphFrame.width >= PaneWidth.compressedMinimum - 1)
            #expect(graphFrame.maxX + 260 + 380 <= content.bounds.width + 2, "详情栏 / 助手面板被挤出窗口：\(graphFrame)")
        }

        @Test("U15：分隔线可用辅助功能调宽（±20pt），宽度写进偏好；夹在范围内")
        func resizablePane() async throws {
            let fixture = try UIFixture()
            let (model, _) = try await openRepository(fixture, commits: 3)
            let window = await UIProbe.mount(MainWindowView(window: model).environment(HostingServices.live(isRunningTests: true)).defaultAppStorage(fixture.defaults), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }

            let divider = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "pane-divider:changesList" })
            #expect(divider.label == "调整栏宽")
            _ = (divider.object as AnyObject).accessibilityPerformIncrement?()
            #expect(await UIProbe.waitUntil { fixture.defaults.double(forKey: PaneWidth.changesList.defaultsKey) == 340 })
            for _ in 0..<40 { _ = (divider.object as AnyObject).accessibilityPerformIncrement?() }
            #expect(await UIProbe.waitUntil { fixture.defaults.double(forKey: PaneWidth.changesList.defaultsKey) == PaneWidth.changesList.range.upperBound })
            #expect(PaneWidth.changesList.clamped(10) == PaneWidth.changesList.range.lowerBound)
            // 键名一旦发布就不改。
            #expect(PaneWidth.allCases.map(\.defaultsKey).allSatisfy { $0.hasPrefix("paneWidth.") })
        }
    }
}
