import AppKit
import GitGraphKit
import GitKit
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 图谱表格的结构判据：只建可见行、追加不整表重载、一个跟踪区、保活隐藏、右键菜单、逐行绘制的内容。
    @Suite("图谱表格")
    struct Graph {
        private func tables(in window: NSWindow) -> [GraphTable] {
            window.contentView.map { UIProbe.views(of: GraphTable.self, in: $0) } ?? []
        }

        @Test("分支过滤下拉：按名字筛、回车选第一个、点「全部分支」清掉；没有匹配时说明")
        func branchFilterPanel() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["a.txt": "1\n"], message: "初始", in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            #expect(await UIProbe.waitUntil { !model.branches.isEmpty })
            var chosen: [String?] = []
            let window = await UIProbe.mount(AppKitPane { BranchFilterPanelView(branches: model.branches, selected: nil) { chosen.append($0) } },
                                             size: NSSize(width: 300, height: 300))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            let search = try #require(UIProbe.views(of: UDSearchFieldView.self, in: content).first)
            search.onSubmit?()
            #expect(chosen.isEmpty, "没输入就回车不该选中什么")
            search.onChange?("MAI")
            search.onSubmit?()
            #expect(chosen == ["refs/heads/main"])
            search.onChange?("zzz")
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "没有匹配的分支" } != nil)
        }

        @Test("2000 行：只建可见行的单元格；整表一个跟踪区")
        func onlyVisibleRows() async throws {
            let holder = GraphTableHolder(snapshot: GraphFixtures.snapshot(GraphFixtures.commits(2000)))
            let size = NSSize(width: 720, height: 510)
            let window = await UIProbe.mount(GraphTableHost(holder: holder), size: size)
            defer { UIProbe.close(window) }
            let table = try #require(tables(in: window).first)
            #expect(table.numberOfRows == 2000)
            let cells = UIProbe.views(of: GraphCellView.self, in: table)
            let visible = Int(ceil(size.height / GraphStyle.rowHeight))
            #expect(cells.count > 0)
            #expect(cells.count <= visible + 12, "单元格 \(cells.count) 个，可见约 \(visible) 行")
            #expect(table.installedTrackingAreaCount == 1)

            // 滚到底：仍然只有可见行，并请求下一批。
            table.scrollRowToVisible(1999)
            await UIProbe.settle(100)
            #expect(UIProbe.views(of: GraphCellView.self, in: table).count <= visible + 12)
            #expect(await UIProbe.waitUntil { holder.needMoreCount > 0 })
        }

        @Test("追加一批：insertRows + 只重画受影响的尾部，不整表 reloadData；换 generation 才整表重载")
        func appendDoesNotReload() async throws {
            let commits = GraphFixtures.commits(300)
            let (first, second) = GraphFixtures.batchedSnapshots(commits, firstBatch: 100)
            let holder = GraphTableHolder(snapshot: first)
            let window = await UIProbe.mount(GraphTableHost(holder: holder), size: NSSize(width: 720, height: 400))
            defer { UIProbe.close(window) }
            let table = try #require(tables(in: window).first)
            let coordinator = try #require(table.coordinator)
            #expect(coordinator.reloadCount == 1)

            holder.snapshot = second
            #expect(await UIProbe.waitUntil { table.numberOfRows == 300 })
            #expect(coordinator.reloadCount == 1)
            #expect(coordinator.appendCount == 1)

            holder.snapshot = GraphFixtures.snapshot(Array(commits.prefix(50)), generation: 2)
            #expect(await UIProbe.waitUntil { table.numberOfRows == 50 })
            #expect(coordinator.reloadCount == 2)
        }

        @Test("选中：外部选中同步到表格；键盘移动回调 onSelect 并滚动跟随")
        func selection() async throws {
            let holder = GraphTableHolder(snapshot: GraphFixtures.snapshot(GraphFixtures.commits(200)))
            holder.selectedSHA = "c120"
            let window = await UIProbe.mount(GraphTableHost(holder: holder), size: NSSize(width: 720, height: 400))
            defer { UIProbe.close(window) }
            let table = try #require(tables(in: window).first)
            #expect(table.selectedRow == 120)

            // 键盘：↑ 交给表格（NSTableView 自己移动选中并滚动跟随），经 selectionDidChange 回调 onSelect。
            // （合成的 mouseDown 在测试宿主里会被当成 first-mouse，不改选中；点击走的是同一个 selectionDidChange。）
            window.makeFirstResponder(table)
            table.keyDown(with: UIProbe.keyEvent(UIProbe.Key.up, characters: String(UnicodeScalar(NSUpArrowFunctionKey)!), in: window))
            #expect(await UIProbe.waitUntil { holder.selections.last == "c119" })
            #expect(table.selectedRow == 119)
            #expect(table.rows(in: table.visibleRect).contains(119))
        }

        @Test("保活藏起来：滚动视图 isHidden（光标矩形、跟踪区一起作废），显示回来恢复")
        func hiddenScreen() async throws {
            let holder = GraphTableHolder(snapshot: GraphFixtures.snapshot(GraphFixtures.commits(50)))
            let window = await UIProbe.mount(GraphTableHost(holder: holder), size: NSSize(width: 600, height: 300))
            defer { UIProbe.close(window) }
            let scroll = try #require(tables(in: window).first?.enclosingScrollView)
            #expect(!scroll.isHidden)
            holder.hidden = true
            #expect(await UIProbe.waitUntil { scroll.isHidden })
            holder.hidden = false
            #expect(await UIProbe.waitUntil { !scroll.isHidden })
        }

        @Test("右键：行上给提交菜单，芯片上给引用菜单（并选中该行）")
        func contextMenus() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("menus")
            let repository = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
            let holder = GraphTableHolder(snapshot: GraphFixtures.snapshot(GraphFixtures.commits(60)))
            holder.menu = { GraphMenus.menu(for: $0, repository: repository) }
            let window = await UIProbe.mount(GraphTableHost(holder: holder), size: NSSize(width: 760, height: 400))
            defer { UIProbe.close(window) }
            let table = try #require(tables(in: window).first)

            // 行 1 没有芯片：提交菜单。
            let rowPoint = table.convert(NSPoint(x: table.bounds.width - 200, y: table.rect(ofRow: 1).midY), to: nil)
            let rowMenu = try #require(table.menu(for: UIProbe.mouseEvent(.rightMouseDown, at: rowPoint, in: window)))
            let titles = rowMenu.items.filter { !$0.isSeparatorItem }.map(\.title)
            #expect(titles == ["检出此提交…", "还原此提交…", "拣选到当前分支…", "基于此提交新建分支…", "在此提交上打 tag…", "基于此提交新建工作树…", "复制 SHA", "复制标题"])
            #expect(table.selectedRow == 1)
            // 分隔线位置与条目一致；每一项都接上了动作。
            let separators = rowMenu.items.enumerated().filter { $0.element.isSeparatorItem }.map(\.offset)
            #expect(separators == [3, 7])
            #expect(rowMenu.items.allSatisfy { $0.isSeparatorItem || ($0.action != nil && $0.target != nil) })

            // 行 0 的 main 芯片：引用菜单。
            let cell = try #require(table.view(atColumn: 0, row: 0, makeIfNecessary: false) as? GraphCellView)
            cell.display()
            let chip = try #require(cell.chipRects.first)
            let chipPoint = cell.convert(NSPoint(x: chip.rect.midX, y: chip.rect.midY), to: nil)
            let chipMenu = try #require(table.menu(for: UIProbe.mouseEvent(.rightMouseDown, at: chipPoint, in: window)))
            #expect(chipMenu.items.map(\.title).contains("检出分支 main"))
            #expect(chipMenu.items.map(\.title).contains("复制分支名"))
            #expect(table.selectedRow == 0)
        }
    }
}

/// 逐行绘制的结构判据（不挂表格，直接画单元格）。
@Suite("图谱绘制")
struct GraphPaintingTests {
    private func render(_ cell: GraphCellView, appearance: NSAppearance.Name = .darkAqua) -> NSBitmapImageRep {
        cell.appearance = NSAppearance(named: appearance)
        let rep = cell.bitmapImageRepForCachingDisplay(in: cell.bounds)!
        cell.cacheDisplay(in: cell.bounds, to: rep)
        return rep
    }

    @Test("工作树芯片：排在引用芯片后面，点中返回工作树；无障碍标签带上工作树名")
    func worktreeChip() throws {
        let commits = GraphFixtures.commits(10)
        let layout = GraphLayout.build(commits.map(GraphModel.input))
        let cell = GraphCellView(frame: NSRect(x: 0, y: 0, width: 760, height: GraphStyle.rowHeight))
        let tip = GraphWorktreeTip(name: "feature-wt", path: "/w/feature-wt")
        cell.configure(commit: commits[0], row: layout.row(0), columnCount: layout.columnCount, worktrees: [tip])
        _ = render(cell)
        #expect(cell.lastStats.chips == 2)
        let last = try #require(cell.chipRects.last)
        #expect(cell.chip(at: NSPoint(x: last.rect.midX, y: last.rect.midY)) == .worktree(tip))
        #expect(cell.accessibilityLabel()?.contains("工作树 feature-wt") == true)
        #expect(cell.isAccessibilityElement(), "自绘的行要是无障碍元素，VoiceOver 才读得到")
        #expect(cell.accessibilityRole() == .staticText)
        // 排在本地分支后、远端分支前（放不下时先丢远端）。
        let remote = GitCommit(sha: "r1", parents: [], author: commits[0].author, committer: commits[0].committer,
                               refs: [.remoteBranch(remote: "origin", branch: "x"), .localBranch(name: "x", isHead: false)],
                               subject: "s", body: "")
        let content = GraphRowContent(commit: remote, row: layout.row(0), columnCount: layout.columnCount,
                                      accent: AccentNSPalette.resolve(), worktrees: [tip])
        #expect(content.chips.map(\.target) == [.ref(.localBranch(name: "x", isHead: false)), .worktree(tip),
                                                .ref(.remoteBranch(remote: "origin", branch: "x"))])
        // 窄栏：工作树芯片退成只有图标，仍能点中。
        let narrow = GraphCellView(frame: NSRect(x: 0, y: 0, width: 330, height: GraphStyle.rowHeight))
        narrow.configure(commit: commits[0], row: layout.row(0), columnCount: layout.columnCount, worktrees: [tip])
        _ = render(narrow)
        let compact = try #require(narrow.chipRects.first { $0.target == .worktree(tip) }, "窄栏里工作树芯片应退成图标而不是消失")
        #expect(compact.rect.width < last.rect.width)
        // 同一提交去掉工作树：重建内容，只剩引用芯片。
        cell.configure(commit: commits[0], row: layout.row(0), columnCount: layout.columnCount)
        _ = render(cell)
        #expect(cell.lastStats.chips == 1)
    }

    @Test("合并提交那一行：画了节点、穿过的直线和换道的曲线、芯片；节点中心是泳道色")
    func mergeRow() throws {
        let commits = GraphFixtures.commits(40)
        let layout = GraphLayout.build(commits.map(GraphModel.input))
        let cell = GraphCellView(frame: NSRect(x: 0, y: 0, width: 760, height: GraphStyle.rowHeight))

        // c0：当前分支 tip + 合并（第二父提交 c5）。
        let row0 = layout.row(0)
        cell.configure(commit: commits[0], row: row0, columnCount: layout.columnCount)
        let rep = render(cell)
        #expect(cell.lastStats.nodes == 1)
        #expect(cell.lastStats.segments == row0.segments.count)
        #expect(cell.lastStats.curves >= 1, "合并出去的那条线要换道画曲线")
        #expect(cell.lastStats.chips == 1)
        #expect(cell.chip(at: NSPoint(x: cell.chipRects[0].rect.midX, y: cell.chipRects[0].rect.midY)) == .ref(.localBranch(name: "main", isHead: true)))

        let vertex = try #require(row0.vertex)
        let center = GraphStyle.geometry.nodeCenter(vertex, columnCount: layout.columnCount)
        let pixel = try #require(UIProbe.color(at: NSPoint(x: center.x, y: center.y), in: cell, rep: rep))
        let lane = UIProbe.resolve(GraphStyle.laneColor(vertex.paletteIndex), in: .darkAqua)
        #expect(abs(pixel.redComponent - lane.redComponent) < 0.08)
        #expect(abs(pixel.greenComponent - lane.greenComponent) < 0.08)
        #expect(abs(pixel.blueComponent - lane.blueComponent) < 0.08)

        // 中间一行（c2）：一条主线直线 + 并行泳道，没有曲线。
        cell.configure(commit: commits[2], row: layout.row(2), columnCount: layout.columnCount)
        let rep2 = render(cell)
        #expect(cell.lastStats.nodes == 1)
        #expect(cell.lastStats.curves == 0)
        #expect(cell.lastStats.segments >= 2)
        // 节点外圈是「挖空」的（露出真实行底，选中 / 悬停行上不会多一圈深色），不是写死的卡面色：
        // 单元格本身没有底，穿过节点的主线在那一圈应当被擦成透明。
        let vertex2 = try #require(layout.row(2).vertex)
        let center2 = GraphStyle.geometry.nodeCenter(vertex2, columnCount: layout.columnCount)
        let radius = CGFloat(GraphStyle.geometry.nodeRadius)
        let ring = try #require(UIProbe.color(at: NSPoint(x: center2.x, y: center2.y - radius), in: cell, rep: rep2))
        #expect(ring.alphaComponent < 0.15, "节点外圈 alpha = \(ring.alphaComponent)")
    }

    @Test("父提交不在已加载集合里：最后一行画「延伸出屏幕」的短线")
    func continuation() {
        let commits = Array(GraphFixtures.commits(40).prefix(12))
        let layout = GraphLayout.build(commits.map(GraphModel.input))
        let last = layout.rowCount - 1
        let cell = GraphCellView(frame: NSRect(x: 0, y: 0, width: 600, height: GraphStyle.rowHeight))
        cell.configure(commit: commits[last], row: layout.row(last), columnCount: layout.columnCount)
        _ = render(cell)
        #expect(cell.lastStats.continuations >= 1)
    }

    @Test("描述列跟着这一行的最右泳道走；窄行不画作者")
    func descriptionColumn() {
        let commits = GraphFixtures.commits(20)
        let layout = GraphLayout.build(commits.map(GraphModel.input))
        let content = GraphRowContent(commit: commits[1], row: layout.row(1), columnCount: layout.columnCount, accent: AccentNSPalette.palette(for: .allCases[0]))
        let expected = GraphStyle.geometry.descriptionLeadingPadding(for: layout.row(1), columnCount: layout.columnCount)
        #expect(Double(content.descriptionX) == expected)
        #expect(content.descriptionX > CGFloat(GraphStyle.geometry.leftPadding))
    }
}
