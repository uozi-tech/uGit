import AppKit
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// 提交表格（AppKit `NSTableView`）：跟踪区主动安装（U4）、回到历史页选中行可见（U6）、右键复制（U9）、
    /// 滚动条钉成 overlay（U18）。数据是假的提交（`CommitFactory`），不跑 git。
    @Suite("提交表格")
    struct HistoryTable {
        @MainActor
        final class Harness {
            let window: UIProbe.Window
            let table: CommitTable

            init(count: Int, selectedSHA: String? = nil, size: NSSize = NSSize(width: 360, height: 500)) async throws {
                let list = CommitList(commits: CommitFactory.commits(count), generation: 1)
                let view = CommitTableView(list: list, selectedSHA: selectedSHA, onSelect: { _ in }, onNeedMore: {})
                window = await UIProbe.mount(view, size: size)
                let content = try #require(window.contentView)
                table = try #require(UIProbe.views(of: CommitTable.self, in: content).first)
            }

            func close() { UIProbe.close(window) }
        }

        @Test("U4：挂上窗口就有且只有一个悬停跟踪区（不等 AppKit 调 updateTrackingAreas）")
        func trackingAreaInstalledOnAttach() async throws {
            let harness = try await Harness(count: 50)
            defer { harness.close() }
            #expect(harness.table.hoverTrackingAreas.count == 1)
            // AppKit 之后再调多少次，也还是一个。
            harness.table.updateTrackingAreas()
            harness.table.updateTrackingAreas()
            #expect(harness.table.hoverTrackingAreas.count == 1)

            // 悬停：落点所在行的行视图点亮。
            let rect = harness.table.rect(ofRow: 3)
            let point = harness.table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            harness.table.mouseMoved(with: UIProbe.mouseEvent(.mouseMoved, at: point, in: harness.window))
            #expect((harness.table.rowView(atRow: 3, makeIfNecessary: false) as? CommitRowView)?.isHovered == true)
        }

        @Test("U6：表格新建（从别的页切回历史页）时选中的提交滚进可视区")
        func selectedRowVisibleOnCreate() async throws {
            let harness = try await Harness(count: 600, selectedSHA: CommitFactory.sha(450))
            defer { harness.close() }
            let visible = await UIProbe.waitUntil(timeout: .seconds(10)) {
                let rows = harness.table.rows(in: harness.table.visibleRect)
                return rows.contains(450)
            }
            #expect(visible, "选中行不在可视区：\(harness.table.rows(in: harness.table.visibleRect))")
            #expect(harness.table.selectedRow == 450)
        }

        @Test("U9：提交行右键「复制 SHA / 复制标题」，写进剪贴板")
        func contextMenuCopies() async throws {
            let harness = try await Harness(count: 20)
            defer { harness.close() }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("uGitTests.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            harness.table.pasteboard = pasteboard

            let rect = harness.table.rect(ofRow: 5)
            let point = harness.table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
            let menu = try #require(harness.table.menu(for: UIProbe.mouseEvent(.rightMouseDown, at: point, in: harness.window)))
            #expect(menu.items.map(\.title) == ["复制 SHA", "复制标题"])
            menu.performActionForItem(at: 0)
            #expect(pasteboard.string(forType: .string) == CommitFactory.sha(5))
            menu.performActionForItem(at: 1)
            #expect(pasteboard.string(forType: .string) == "Commit number 5 with a reasonably long subject line")

            // 空白处（没有行）不给菜单。
            let below = harness.table.convert(NSPoint(x: rect.midX, y: harness.table.rect(ofRow: 19).maxY + 200), to: nil)
            #expect(harness.table.menu(for: UIProbe.mouseEvent(.rightMouseDown, at: below, in: harness.window)) == nil)
        }

        @Test("U18：滚动条全应用 overlay——参数域已写入；自建滚动视图拦住 legacy 回写")
        func overlayScrollers() async throws {
            let arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            #expect(arguments[DefaultsKey.appleShowScrollBars] as? String == OverlayScrollers.value)
            #expect(NSScroller.preferredScrollerStyle == .overlay)

            let harness = try await Harness(count: 50)
            defer { harness.close() }
            let scrollView = try #require(harness.table.enclosingScrollView)
            #expect(scrollView is OverlayScrollView)
            scrollView.scrollerStyle = .legacy   // 系统偏好变化时 AppKit 的回写
            #expect(scrollView.scrollerStyle == .overlay)
            #expect(DiffContainerView(frame: .zero).scrollView is OverlayScrollView)

            // SwiftUI 的 ScrollView 也跟着参数域走。
            let swiftUI = await UIProbe.mount(ScrollView { Color.clear.frame(height: 2000) }, size: NSSize(width: 200, height: 200))
            defer { UIProbe.close(swiftUI) }
            let scrollers = UIProbe.views(of: NSScrollView.self, in: try #require(swiftUI.contentView))
            #expect(!scrollers.isEmpty)
            #expect(scrollers.allSatisfy { $0.scrollerStyle == .overlay })
        }
    }
}
