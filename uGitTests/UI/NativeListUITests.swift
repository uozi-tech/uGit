import AppKit
import SwiftUI
import Testing
import UAppKitBridge
import UDesignKit
@testable import uGit

extension UITests {
    /// `NativeList` 的结构与刷新：只建可见行、整表一个跟踪区、状态变了只重画变了的行、行高一开始就量准。
    @Suite("原生列表")
    struct NativeLists {
        private func groups() -> [RepositoryGrouping.Group] {
            (0..<12).map { g in
                let items = (0..<10).map { i in
                    let item = RepositoryListItem(path: "/w/g\(g)/repo-\(i)", alias: i % 4 == 0 ? "别名 \(g)-\(i)" : nil,
                                                  lastOpenedAt: nil, sortOrder: i)
                    return RepositoryGrouping.Entry(item: item, needsDisambiguation: i % 3 == 0)
                }
                return RepositoryGrouping.Group(kind: .owner(host: "git.example.com", owner: "team-\(g)"), items: items)
            }
        }

        /// 滚动条长度取决于内容总高：懒加载列表按估计行高算、滚动中修正，滚动条会跳；原生表格一开始就是准的。
        @Test("仓库列表：能滚到最后一行，内容总高滚动中不变（滚动条不跳）")
        func contentHeightIsStable() async throws {
            let list = RepositoryLibraryList(groups: groups(), currentPath: nil,
                                             onOpen: { _ in }, onRename: { _ in }, onReveal: { _ in }, onRemove: { _ in })
            let window = await UIProbe.mount(list.frame(width: 320, height: 300), size: NSSize(width: 320, height: 300))
            defer { UIProbe.close(window) }

            let content = try #require(window.contentView)
            let table = try #require(UIProbe.views(of: NativeListTable.self, in: content).first)
            let scrollView = try #require(table.enclosingScrollView)
            await UIProbe.settle()
            let height = table.frame.height
            #expect(height > 300, "内容要比可视区高，才谈得上滚动")
            #expect(abs(height - list.contentHeight) < 1, "表格高 \(height)，按行高算是 \(list.contentHeight)")

            var y: CGFloat = 0
            let bottom = height - scrollView.contentView.bounds.height
            while y < bottom {
                y = min(y + 120, bottom)
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                await UIProbe.settle(40)
                #expect(table.frame.height == height, "滚到 y=\(y) 时内容总高变了")
            }
            #expect(scrollView.contentView.bounds.minY > 0, "应能滚动")
            #expect(UIProbe.nodes(in: content).contains { $0.identifier == "repository-row:/w/g11/repo-9" }, "滚到底应看得到最后一行")
        }

        private struct Item: Identifiable, Equatable { let id: Int }

        @Observable
        final class State {
            var selected = 0
            var items = 0..<5_000
        }

        private struct Host: View {
            let state: State
            var body: some View {
                NativeList(
                    sections: [NativeListSection(rows: state.items.map(Item.init))],
                    row: { item, _ in
                        NativeRow(items: [.text(.init(string: "row \(item.id)", font: DrawFont.system(12), color: NativeRowInk.text))],
                                  isSelected: state.selected == item.id, accessibility: .init(label: "row \(item.id)", isSelected: state.selected == item.id))
                    },
                    onClick: { item, _ in state.selected = item.id }
                )
            }
        }

        @Test("5000 行：只有可见行有视图、整表一个跟踪区；换选中只重画两行；条数变了就地换、不重载")
        func onlyVisibleRowsAndMinimalRedraw() async throws {
            let state = State()
            let window = await UIProbe.mount(Host(state: state), size: NSSize(width: 300, height: 400))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            let table = try #require(UIProbe.views(of: NativeListTable.self, in: content).first)
            let coordinator = try #require(table.owner as? NativeListCoordinator<Item>)
            #expect(table.numberOfRows == 5_000)
            #expect(UIProbe.views(of: NativeListCell.self, in: table).count < 60, "建了 \(UIProbe.views(of: NativeListCell.self, in: table).count) 行")
            #expect(table.installedTrackingAreaCount == 1)

            let reloads = coordinator.reloadCount
            let changes = coordinator.rowChangeCount
            state.selected = 3
            #expect(await UIProbe.waitUntil { table.cell(at: 3)?.content?.isSelected == true })
            #expect(table.cell(at: 0)?.content?.isSelected == false)
            #expect(coordinator.rowChangeCount - changes == 2, "换选中重画了 \(coordinator.rowChangeCount - changes) 行")
            #expect(coordinator.reloadCount == reloads, "换选中不该重载整张表")

            // 点击：按下抬起都在同一行才算。
            let frame = try #require(table.cell(at: 5)).convert(try #require(table.cell(at: 5)).bounds, to: nil)
            await UIProbe.click(at: NSPoint(x: frame.midX, y: frame.midY), in: window)
            #expect(await UIProbe.waitUntil { state.selected == 5 })

            state.items = 0..<4_000
            #expect(await UIProbe.waitUntil { table.numberOfRows == 4_000 })
            // 条数变了、可见行没变：不重载、不重画。
            #expect(coordinator.reloadCount == reloads)
            #expect(table.cell(at: 3)?.content?.accessibility.label == "row 3")

            // 行位置还在、内容整体换了（过滤）：可见行就地换成新内容。
            state.items = 100..<150
            #expect(await UIProbe.waitUntil { table.cell(at: 0)?.content?.accessibility.label == "row 100" })
            #expect(table.numberOfRows == 50)
            #expect(table.frame.height <= 50 * 27 + UD.Space.sm + 1, "内容变短后表格没有跟着变矮：\(table.frame.height)，视口 \(table.enclosingScrollView?.contentView.bounds.height ?? 0)")
        }

        /// 1.4.3–1.5.0：行视图把 `isFloating` 写死成 false，往回滚时系统的模糊从吸顶标题一直铺到下一个标题，盖住整组的行。
        @Test("吸顶标题：往下滚、再往回滚，浮着的只有顶上那一个，系统的模糊不超出它；底色铺满整行")
        func pinnedHeaderDoesNotCoverRows() async throws {
            let headerHeight: CGFloat = 30, rowsPerSection = 8
            let list = NativeList(
                sections: (0..<8).map { section in
                    NativeListSection(header: .init(height: headerHeight, view: { ListCaptionHeader("组 \(section)") }, pinnedFill: UDNSColor.panel),
                                      rows: (0..<rowsPerSection).map { Item(id: section * 100 + $0) })
                },
                metrics: NativeListMetrics(rowHeight: 40, rowSpacing: 0, pinsHeaders: true),
                row: { item, _ in NativeRow(items: [.text(.init(string: "row \(item.id)", font: DrawFont.system(12), color: NativeRowInk.text))],
                                            accessibility: .init(label: "row \(item.id)")) },
                onClick: { _, _ in }
            )
            let window = await UIProbe.mount(list, size: NSSize(width: 320, height: 500), placement: .transparentOnScreen)
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            let table = try #require(UIProbe.views(of: NativeListTable.self, in: content).first)
            let scrollView = try #require(table.enclosingScrollView)
            let sectionHeight = headerHeight + CGFloat(rowsPerSection) * 40

            let down = Array(stride(from: CGFloat(20), through: 1_400, by: 60))
            for (y, direction) in down.map({ ($0, "往下") }) + down.reversed().map({ ($0, "往回") }) {
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                await UIProbe.settle(30)
                // 标题正被下一个顶上去的那一段不看。
                guard y.truncatingRemainder(dividingBy: sectionHeight) < sectionHeight - headerHeight else { continue }
                let floating = UIProbe.views(of: NativeListRowView.self, in: scrollView).filter { $0.isFloating && !$0.isHidden }
                #expect(floating.count == 1, "\(direction)滚到 \(y)：\(floating.count) 个标题自称浮着")
                if let row = floating.first {
                    #expect(abs(row.convert(row.bounds, to: scrollView).minY) < 1, "\(direction)滚到 \(y)：浮着的标题不在顶上")
                    let cell = try #require(UIProbe.views(of: NativeListHeaderCell.self, in: row).first)
                    #expect(cell.subviews.first.map { $0.frame.minX == 0 && $0.frame.width == row.bounds.width && $0.frame.height > headerHeight } == true,
                            "底色没有铺满整行、盖住系统的分隔线")
                }
                // 系统的模糊视图没有公开类型：有就量它的高度。
                for pocket in scrollView.subviews where String(describing: type(of: pocket)).contains("ScrollPocket") {
                    #expect(pocket.frame.height <= headerHeight + 1, "\(direction)滚到 \(y)：模糊有 \(pocket.frame.height) 高，盖住了下面的行")
                }
            }
        }

        /// 行高随内容变的列表（Issue 行标题最多两行）：换宽度后重新量。
        @Test("行高随内容：窄了标题折行、行变高，宽了变回来")
        func variableHeightsFollowWidth() async throws {
            struct Host: View {
                let width: CGFloat
                private static let title = "一个比较长的标题，窄的时候要折成两行才放得下"
                private static func text(_ item: Item) -> NativeRowText {
                    .init(string: title, font: DrawFont.system(13), color: NativeRowInk.text, maxLines: 2)
                }
                var body: some View {
                    NativeList(
                        sections: [NativeListSection(rows: (0..<20).map(Item.init))],
                        elementHeight: { item, width in 14 + NativeRowPainter.height(Self.text(item), width: width - 28) },
                        row: { item, _ in NativeRow(items: [.lines([[.text(Self.text(item))]])], accessibility: .init(label: "\(item.id)")) },
                        onClick: { _, _ in }
                    )
                    .frame(width: width)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            let window = await UIProbe.mount(Host(width: 420), size: NSSize(width: 440, height: 400))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView as? NSHostingView<Host>)
            func rowHeight() throws -> CGFloat { try #require(UIProbe.views(of: NativeListTable.self, in: content).first).rect(ofRow: 3).height }
            let wide = try rowHeight()
            content.rootView = Host(width: 200)
            #expect(await UIProbe.waitUntil { (try? rowHeight()) ?? 0 > wide + 10 })
            content.rootView = Host(width: 420)
            #expect(await UIProbe.waitUntil { (try? rowHeight()) == wide })
        }
    }
}
