import AppKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 清理窗口的界面（docs/branch-cleanup.md §4）：扫描中的状态、筛选数量、键盘、底栏。真实 git（演示仓库同画廊）。
    ///
    /// 只用模型状态、视图结构（`NSScrollView`）和按键驱动，不读 AX 树：2026-11-23 这台机器上进程内 AX 树整棵是空的
    /// （已有的「说明按钮」用例同样失败），画面另由画廊（「清理/…」）核对。
    @Suite("清理窗口")
    struct CleanupWindow {
        static let size = NSSize(width: 1120, height: 720)

        @Test("键盘移动焦点：到头不绕回；焦点被筛掉时从头 / 尾开始")
        func neighbor() {
            let ids = ["a", "b", "c"]
            #expect(CleanupListColumn.neighbor(of: nil, in: ids, delta: 1) == "a")
            #expect(CleanupListColumn.neighbor(of: nil, in: ids, delta: -1) == "c")
            #expect(CleanupListColumn.neighbor(of: "b", in: ids, delta: 1) == "c")
            #expect(CleanupListColumn.neighbor(of: "c", in: ids, delta: 1) == "c")
            #expect(CleanupListColumn.neighbor(of: "a", in: ids, delta: -1) == "a")
            #expect(CleanupListColumn.neighbor(of: "gone", in: ids, delta: 1) == "a")
            #expect(CleanupListColumn.neighbor(of: "a", in: [], delta: 1) == nil)
        }

        @Test("筛选标签：还没扫完只有名字（「还没加载」≠「0 项」），扫完带数量")
        func filterLabels() {
            #expect(CleanupFilterBar.label(.safe, count: nil) == "可清理")
            #expect(CleanupFilterBar.label(.safe, count: 0) == "可清理 0")
            #expect(CleanupFilterBar.label(.all, count: 12) == "全部 12")
        }

        @Test("「清理所选…」只在勾了东西、没在扫描、没在执行时可点")
        func applyEnabled() {
            #expect(CleanupFooter.canApply(hasSelection: true, isScanning: false, isApplying: false))
            #expect(!CleanupFooter.canApply(hasSelection: false, isScanning: false, isApplying: false))
            #expect(!CleanupFooter.canApply(hasSelection: true, isScanning: true, isApplying: false))
            #expect(!CleanupFooter.canApply(hasSelection: true, isScanning: false, isApplying: true))
        }

        /// 左边的列表滚动视图（扫完之前不该有）。
        @MainActor static func listScrollView(in window: NSWindow) -> NSScrollView? {
            guard let content = window.contentView else { return nil }
            return UIProbe.views(of: NSScrollView.self, in: content)
                .filter { $0.convert($0.bounds, to: nil).minX < 200 }
                .max { $0.frame.height < $1.frame.height }
        }

        @Test("内容卡状态：有结果就是列表；没结果时扫描中 / 首次被取消 / 扫完没有仓库三种分开")
        func cardState() {
            #expect(CleanupCardState.of(hasSections: true, isScanning: true, cancelled: false, hasScanned: false) == .results)
            #expect(CleanupCardState.of(hasSections: false, isScanning: true, cancelled: false, hasScanned: false) == .scanning)
            #expect(CleanupCardState.of(hasSections: false, isScanning: false, cancelled: false, hasScanned: false) == .scanning)
            #expect(CleanupCardState.of(hasSections: false, isScanning: false, cancelled: true, hasScanned: false) == .cancelled)
            #expect(CleanupCardState.of(hasSections: false, isScanning: false, cancelled: true, hasScanned: true) == .cancelled)
            #expect(CleanupCardState.of(hasSections: false, isScanning: false, cancelled: false, hasScanned: true) == .noRepositories)
        }

        @Test("扫描进度文字：数量、正在扫的仓库多了只列前两个")
        func scanText() {
            #expect(CleanupScanText.progressTitle(completed: 3, total: 12, initial: true) == "正在扫描 3 / 12 个仓库")
            #expect(CleanupScanText.progressTitle(completed: 3, total: 12, initial: false) == "正在重新扫描 3 / 12 个仓库")
            #expect(CleanupScanText.runningSummary([]) == nil)
            #expect(CleanupScanText.runningSummary(["lumen"]) == "正在扫：lumen")
            #expect(CleanupScanText.runningSummary(["lumen", "orbit", "atlas"]) == "正在扫：lumen、orbit 等 3 个")
        }

        @Test("清理窗口的界面源码里没有命令行措辞（--base）")
        func noCommandLineWording() throws {
            let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
                .deletingLastPathComponent().appendingPathComponent("uGit/UI/Cleanup")
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                .filter { $0.pathExtension == "swift" }
            #expect(files.count >= 4, "没读到源码：\(directory.path)")
            for file in files {
                let text = try String(contentsOf: file, encoding: .utf8)
                #expect(!text.contains("--base"), "\(file.lastPathComponent) 里有 --base")
            }
        }

        @Test("首次扫描：整张卡是扫描状态（没有列表）；取消后停在「扫描已取消」、不再转；重新扫描后出列表")
        func firstScanCancelThenResults() async throws {
            let fixture = try UIFixture()
            let model = try await UICatalog.makeCleanupDemo(fixture, demo: UICatalog.CleanupDemo(slowRemote: true, waitForScan: false))
            model.fetchFirst = true
            model.scan()
            let window = await UIProbe.mount(CleanupWindowView(model: model), size: Self.size)
            defer { UIProbe.close(window) }
            await UIProbe.settle(300)
            #expect(model.scanPhase == .initial)
            #expect(model.scanProgress?.total == 1)
            #expect(Self.listScrollView(in: window) == nil, "还没有结果就挂上了列表")

            model.cancelScan()
            await UIProbe.settle(200)
            #expect(!model.isScanning && model.lastScanCancelled && !model.hasScanned)
            #expect(CleanupCardState.of(hasSections: !model.sections.isEmpty, isScanning: model.isScanning,
                                        cancelled: model.lastScanCancelled, hasScanned: model.hasScanned) == .cancelled)
            #expect(Self.listScrollView(in: window) == nil)

            model.fetchFirst = false
            model.scan()
            #expect(await UIProbe.waitUntil(timeout: .seconds(15)) { model.hasScanned && !model.isScanning })
            #expect(await UIProbe.waitUntil(timeout: .seconds(3)) { Self.listScrollView(in: window) != nil }, "扫完没出列表")
        }

        @Test("↓ 连按：焦点跟着走、详情换成焦点行、列表滚动让它可见；空格勾选 / 取消；鼠标改焦点不滚动")
        func keyboardNavigation() async throws {
            let fixture = try UIFixture()
            let model = try await UICatalog.makeCleanupDemo(fixture, demo: UICatalog.CleanupDemo(extraBranches: 60))
            let window = await UIProbe.mount(CleanupWindowView(model: model), size: Self.size)
            defer { UIProbe.close(window) }
            await UIProbe.settle(300)
            let ids = model.visibleSections.flatMap(\.rows).map(\.id)
            #expect(ids.count > 60)

            for _ in 0..<40 { await UIProbe.keyDown(UIProbe.Key.down, in: window) }
            #expect(model.focusedID == ids[39])
            let target = try #require(model.focused)
            // 第 40 行（46pt 一行）在 720 高的窗口里原本看不见：键盘移动后列表要滚下去。
            let list = try #require(Self.listScrollView(in: window))
            #expect(await UIProbe.waitUntil(timeout: .seconds(5)) { list.contentView.bounds.origin.y > 1000 },
                    "键盘移动后焦点行应滚进可视区：\(list.contentView.bounds.origin.y)")
            // 空格：勾选状态翻转。
            let wasSelected = model.selection.contains(target.id)
            await UIProbe.keyDown(49, characters: " ", in: window)
            #expect(model.selection.contains(target.id) != wasSelected)

            // 「鼠标」改焦点（不经键盘）：不滚动。
            let offset = list.contentView.bounds.origin.y
            model.focusedID = ids[1]
            await UIProbe.settle(200)
            #expect(list.contentView.bounds.origin.y == offset, "鼠标点选不该触发 scrollTo")
        }

        @Test("选中一项右边出依据，换一项跟着换；底栏随勾选变；筛选带数量；最窄的窗口里控件不越界")
        func detailFooterAndFilter() async throws {
            let fixture = try UIFixture()
            let model = try await UICatalog.makeCleanupDemo(fixture)
            let window = await UIProbe.mount(CleanupWindowView(model: model), size: NSSize(width: 860, height: 560))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "cleanup-detail-placeholder" } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == CleanupFilterBar.label(.all, count: model.count(.all)) } != nil)

            let root = try #require(window.contentView)
            let rows = model.visibleSections.flatMap(\.rows)
            model.focusedID = rows[0].id
            let detail = try #require(UIProbe.views(of: CleanupDetail.self, in: root).first)
            func shows(_ row: CleanupModel.Row) -> Bool { UIProbe.nodes(in: window).contains { $0.label == row.displayName } && !UIProbe.views(of: ScrollPageView.self, in: detail).isEmpty }
            #expect(await UIProbe.waitUntil { shows(rows[0]) })
            #expect(UIProbe.nodes(in: window).contains { $0.label == "依据" })
            model.focusedID = rows[1].id
            #expect(await UIProbe.waitUntil { shows(rows[1]) })

            let content = try #require(window.contentView)
            let apply = try #require(UIProbe.views(of: UDButtonView.self, in: content).first { $0.accessibilityIdentifier() == "cleanup-apply" })
            for row in rows where model.selection.contains(row.id) { model.toggle(row) }
            #expect(await UIProbe.waitUntil { !apply.isEnabled })
            let selectable = try #require(rows.first { model.isSelectable($0) })
            model.toggle(selectable)
            #expect(await UIProbe.waitUntil { apply.isEnabled })
            #expect(UIProbe.nodes(in: window).contains { $0.label.hasPrefix("已选") })
            for button in UIProbe.views(of: NSButton.self, in: content) where !button.isHiddenOrHasHiddenAncestor {
                let frame = button.convert(button.bounds, to: content)
                #expect(frame.minX >= -1 && frame.maxX <= content.bounds.width + 1, "\(button.accessibilityLabel() ?? "") \(frame)")
            }
            apply.performClick(nil)
            #expect(model.isConfirming)
            model.isConfirming = false
        }

        @Test("扫描选项：展开后点一行就改并重扫；重扫中两行都点不动")
        func scanOptions() async throws {
            let fixture = try UIFixture()
            let model = try await UICatalog.makeCleanupDemo(fixture)
            let panel = CleanupScanOptionsPanel(model: model)
            let window = await UIProbe.mount(AppKitPane { panel }, size: NSSize(width: 320, height: 220))
            defer { UIProbe.close(window) }
            let before = model.includeRemote
            try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "cleanup-option-remote" }).press()
            #expect(model.includeRemote == !before && model.isScanning)
            let fetch = model.fetchFirst
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "扫描或清理进行中，完成后才能改。" } != nil)
            UIProbe.node(identifier: "cleanup-option-fetch", in: window)?.press()
            #expect(model.fetchFirst == fetch)
            #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { !model.isScanning })
        }
    }
}
