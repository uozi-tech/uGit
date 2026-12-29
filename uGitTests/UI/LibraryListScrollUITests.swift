import AppKit
import SwiftUI
import Testing
import UAppKitBridge
@testable import uGit

extension UITests {
    /// 列表不显示滚动条是全应用的约定（`LazyScrollView` 与 `NativeList` 都是）。这里用仓库列表（组标题、单行、
    /// 带路径的两行）钉住：滚得动、但没有可见的滚动条。
    @Suite("列表不显示滚动条")
    struct LibraryListScroll {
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

        @Test("仓库列表：能滚到底，垂直滚动条不出现")
        func libraryListHidesScroller() async throws {
            let list = RepositoryLibraryList(groups: groups(), currentPath: nil,
                                             onOpen: { _ in }, onRename: { _ in }, onReveal: { _ in }, onRemove: { _ in })
            .frame(width: 320, height: 300)
            let window = await UIProbe.mount(list, size: NSSize(width: 320, height: 300))
            defer { UIProbe.close(window) }

            let content = try #require(window.contentView)
            let table = try #require(UIProbe.views(of: NativeListTable.self, in: content).first)
            let scrollView = try #require(table.enclosingScrollView)
            let documentView = try #require(scrollView.documentView)
            await UIProbe.settle()
            #expect(documentView.frame.height > 300, "内容要比可视区高，才谈得上滚动条")

            var y: CGFloat = 0
            while y < documentView.frame.height {
                y += 120
                scrollView.contentView.scroll(to: NSPoint(x: 0, y: y))
                scrollView.reflectScrolledClipView(scrollView.contentView)
                await UIProbe.settle(40)
                let scroller = scrollView.verticalScroller
                let visible = scrollView.hasVerticalScroller && scroller.map { !$0.isHidden && $0.alphaValue > 0 } == true
                #expect(!visible, "y=\(y) 时垂直滚动条可见")
            }
            #expect(scrollView.contentView.bounds.minY > 0, "应能滚动")
        }
    }
}
