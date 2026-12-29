import AppKit
import GitKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// M6 历史页：多选 → 比较栏、完整右键菜单（含重置子菜单、批量菜单）、双击、表格内拖动重排与拖到分支上拣选；
    /// 分支页的 tag 操作与分支行双击；设置 ▸ 通用 的通知开关。真实 git（`UIFixture` 隔离配置）。
    @Suite("历史操作（界面）")
    struct HistoryActions {
        @MainActor
        final class Harness {
            let fixture: UIFixture
            let model: RepositoryModel
            let window: UIProbe.Window
            let table: CommitTable

            init(commits names: [String], size: NSSize = NSSize(width: 1000, height: 600)) async throws {
                fixture = try UIFixture()
                let url = try await fixture.makeRepository("repo")
                for name in names {
                    try await fixture.commit(["\(name).txt": "\(name)\n"], message: name, in: url)
                }
                model = try await fixture.openRepository(url)
                let view = HistoryView(repository: model).environment(HostingServices.live(isRunningTests: true))
                window = await UIProbe.mount(view, size: size)
                let model = model
                #expect(await UIProbe.waitUntil { model.history.commits.count == names.count })
                let content = try #require(window.contentView)
                #expect(await UIProbe.waitUntil { UIProbe.views(of: CommitTable.self, in: content).first?.numberOfRows == names.count })
                table = try #require(UIProbe.views(of: CommitTable.self, in: content).first)
            }

            func rightClick(row: Int) -> NSMenu? {
                let rect = table.rect(ofRow: row)
                let point = table.convert(NSPoint(x: rect.midX, y: rect.midY), to: nil)
                return table.menu(for: UIProbe.mouseEvent(.rightMouseDown, at: point, in: window))
            }

            func close() {
                model.stop()
                UIProbe.close(window)
            }
        }

        /// 同一个窗口里切换项目：`HistoryView` 沿用（不再 onAppear），换的只是 `repository`。
        @Observable @MainActor
        final class Switching {
            var repository: RepositoryModel
            init(_ repository: RepositoryModel) { self.repository = repository }
        }

        @Test("同一窗口切换项目后点提交：选中落在新项目上、详情显示出来，不会选到上一个项目里")
        func switchRepositoryThenSelect() async throws {
            let fixture = try UIFixture()
            let urlA = try await fixture.makeRepository("a")
            try await fixture.commit(["a.txt": "a\n"], message: "a1", in: urlA)
            let urlB = try await fixture.makeRepository("b")
            try await fixture.commit(["b.txt": "b\n"], message: "b1", in: urlB)
            try await fixture.commit(["b.txt": "b2\n"], message: "b2", in: urlB)
            let a = try await fixture.openRepository(urlA)
            let b = try await fixture.openRepository(urlB)
            let switching = Switching(a)
            let view = SwitchingHistory(switching: switching).environment(HostingServices.live(isRunningTests: true))
            let window = await UIProbe.mount(view, size: NSSize(width: 1000, height: 600))
            defer {
                a.stop()
                b.stop()
                UIProbe.close(window)
            }
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { UIProbe.views(of: CommitTable.self, in: content).first?.numberOfRows == 1 })

            switching.repository = b
            #expect(await UIProbe.waitUntil { b.history.commits.count == 2 })
            #expect(await UIProbe.waitUntil { UIProbe.views(of: CommitTable.self, in: content).first?.numberOfRows == 2 })
            let table = try #require(UIProbe.views(of: CommitTable.self, in: content).first)
            table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)

            #expect(await UIProbe.waitUntil { b.history.selectedSHA == b.history.commits[1].sha })
            #expect(a.history.selectedSHA == nil, "不能选到上一个项目里")
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "b1" } != nil, "详情显示选中的提交")
        }

        private struct SwitchingHistory: View {
            let switching: Switching
            var body: some View { HistoryView(repository: switching.repository) }
        }

        @Test("⌘ / shift 多选：详情栏换成比较（分段控件切两点 / 三点），diff 区加载；回到单选恢复详情")
        func multiSelectCompare() async throws {
            let harness = try await Harness(commits: ["a", "b", "c"])
            defer { harness.close() }
            let history = harness.model.history
            #expect(harness.table.allowsMultipleSelection)

            harness.table.selectRowIndexes(IndexSet([0, 2]), byExtendingSelection: false)
            #expect(await UIProbe.waitUntil { history.comparison?.files?.count == 3 })
            #expect(await UIProbe.waitForNode(in: harness.window) { $0.label == "比较 2 个提交" } != nil)
            let twoDot = try #require(await UIProbe.waitForNode(in: harness.window) { $0.label == "两点" })
            twoDot.press()
            #expect(await UIProbe.waitUntil { history.compareMode == .twoDot && history.comparison?.files?.count == 2 })
            #expect(await UIProbe.waitUntil { if case .loaded = history.diff.state { true } else { false } })

            harness.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
            #expect(await UIProbe.waitUntil { history.comparison == nil && history.selectedSHA == history.commits[1].sha })
            #expect(await UIProbe.waitForNode(in: harness.window) { $0.label == "b" } != nil)
        }

        @Test("右键：单选给完整菜单（重置子菜单三项、HEAD 才能 amend），多选给批量菜单；菜单项能执行")
        func contextMenus() async throws {
            let harness = try await Harness(commits: ["a", "b", "c"])
            defer { harness.close() }
            let model = harness.model

            let headMenu = try #require(harness.rightClick(row: 0))
            let titles = headMenu.items.map(\.title)
            for expected in ["检出此提交…", "还原此提交…", "拣选到其他分支…", "基于此提交新建分支…", "在此提交上打 tag…",
                             "把 main 重置到此提交", "修改最新提交（amend）", "编辑提交说明…", "与上一个提交压缩…",
                             "上移一位（变新）", "下移一位（变旧）", "复制 SHA", "复制标题", "在图谱中定位"] {
                #expect(titles.contains(expected), "缺少菜单项 \(expected)：\(titles)")
            }
            func item(_ menu: NSMenu, _ title: String) -> NSMenuItem? { menu.items.first { $0.title == title } }
            #expect(item(headMenu, "修改最新提交（amend）")?.isEnabled == true)
            #expect(item(headMenu, "上移一位（变新）")?.isEnabled == false)   // 已经最新
            #expect(item(headMenu, "把 main 重置到此提交")?.isEnabled == false)   // 就是 HEAD

            // 旧提交：重置子菜单三项；点「软重置」出确认框。
            let oldMenu = try #require(harness.rightClick(row: 2))
            #expect(harness.table.selectedRow == 2)   // 右键没选中的行先选中它
            let reset = try #require(item(oldMenu, "把 main 重置到此提交"))
            #expect(reset.isEnabled)
            #expect(reset.submenu?.items.map(\.title) == ["软重置（保留改动在暂存区）…", "重置（保留改动在工作区）…", "硬重置（丢弃改动）…"])
            #expect(item(oldMenu, "修改最新提交（amend）")?.isEnabled == false)
            reset.submenu?.performActionForItem(at: 2)
            #expect(model.confirmation?.title.contains("硬重置") == true)
            model.confirmation = nil

            // 「编辑提交说明…」：检查过没推送后弹 reword。
            let reword = try #require(oldMenu.items.firstIndex { $0.title == "编辑提交说明…" })
            oldMenu.performActionForItem(at: reword)
            #expect(await UIProbe.waitUntil { if case .reword = model.dialog { true } else { false } })
            model.dialog = nil

            // 多选：批量菜单。
            harness.table.selectRowIndexes(IndexSet([0, 1]), byExtendingSelection: false)
            let multi = try #require(harness.rightClick(row: 1))
            #expect(multi.items.map(\.title) == ["压缩成一个提交…", "拣选 2 个提交到其他分支…", "", "复制 2 个 SHA"])
            multi.performActionForItem(at: 0)
            #expect(await UIProbe.waitUntil { if case .squash(let commits, _) = model.dialog { commits.count == 2 } else { false } })
            model.dialog = nil
        }

        @Test("双击（doubleAction，不是手势链）：在图谱中定位")
        func doubleClick() async throws {
            let harness = try await Harness(commits: ["a", "b"])
            defer { harness.close() }
            #expect(harness.table.doubleAction != nil)
            #expect(harness.table.target is CommitTableView.Coordinator)
            var requested: WorkspaceSection?
            harness.model.onRequestSection = { requested = $0 }
            let commit = harness.model.history.commits[1]
            CommitTableActions.history(harness.model).activate(commit)
            #expect(requested == .graph)
            #expect(await UIProbe.waitUntil { harness.model.graph.selectedSHA == commit.sha })
        }

        @Test("拖动预览只有圆角行底那一块：四角透明、底不透明，长短标题、宽窄、深浅色都一样")
        func dragPreviewHugsTheRow() async throws {
            let harness = try await Harness(commits: ["short", String(repeating: "很长的提交标题", count: 20)])
            defer { harness.close() }
            // 列表栏的宽度由分栏记着，这里把表格拿到单独的窗口里，才好随意改宽窄。
            let scroll = try #require(harness.table.enclosingScrollView), window = UIProbe.makeWindow(size: NSSize(width: 340, height: 300), styleMask: [.titled])
            defer { window.contentView = nil; window.orderOut(nil) }
            scroll.removeFromSuperview()
            scroll.translatesAutoresizingMaskIntoConstraints = true
            window.contentView = scroll
            window.orderFront(nil)
            let out = ProcessInfo.processInfo.environment["DRAG_PREVIEW_OUT"]
            for (name, dark) in [("light", false), ("dark", true)] {
                window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
                for (width, scale) in [(200.0, 1.0), (200, 2), (560, 1), (560, 2)] {
                    window.setContentSize(NSSize(width: width, height: 300))
                    #expect(await UIProbe.waitUntil {
                        window.contentView?.layoutSubtreeIfNeeded()
                        return abs((harness.table.view(atColumn: 0, row: 0, makeIfNecessary: false)?.frame.width ?? 0) - CGFloat(width)) < 0.5
                    }, "表格没有跟着变成 \(width) 宽")
                    harness.table.selectRowIndexes(IndexSet(integer: 1), byExtendingSelection: false)
                    for row in 0..<2 {
                        let preview = try #require(harness.table.dragPreview(row: row, scale: scale))
                        #expect(abs(preview.frame.width - (CGFloat(width) - 12)) < 0.5)
                        #expect(preview.frame == CommitRowView.fillRect(in: harness.table.rect(ofRow: row)))
                        #expect(preview.image.size == preview.frame.size)
                        let rep = try #require(preview.image.representations.first as? NSBitmapImageRep)
                        let right = rep.pixelsWide - 1, bottom = rep.pixelsHigh - 1
                        for (x, y) in [(0, 0), (right, 0), (0, bottom), (right, bottom)] { #expect((rep.colorAt(x: x, y: y)?.alphaComponent ?? 1) < 0.2, "圆角外不垫底") }
                        for (x, y) in [(rep.pixelsWide / 2, 0), (0, rep.pixelsHigh / 2), (rep.pixelsWide / 2, bottom)] { #expect((rep.colorAt(x: x, y: y)?.alphaComponent ?? 0) > 0.99, "底是不透明的") }
                        if let out {
                            try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(out)/\(name)-\(Int(width))-\(Int(scale))x-\(row).png"))
                        }
                    }
                }
            }
        }

        @Test("拖拽：行写进拖拽板；表格内拖到别处校验通过并重排，原位放下不接受")
        func dragToReorder() async throws {
            let harness = try await Harness(commits: ["base", "one", "two"])
            defer { harness.close() }
            let coordinator = try #require(harness.table.delegate as? CommitTableView.Coordinator)
            let commits = harness.model.history.commits   // two, one, base
            let writer = try #require(coordinator.tableView(harness.table, pasteboardWriterForRow: 1) as? NSPasteboardItem)
            #expect(writer.string(forType: CommitDragSession.pasteboardType) == commits[1].sha)

            CommitDragSession.shared.begin([commits[1]], repository: harness.model.root)
            defer { CommitDragSession.shared.end() }
            let info = FakeDraggingInfo(source: harness.table)
            // 原位（第 1 行上方 = 仍在 two 之下）不接受；拖到最上面接受。
            #expect(coordinator.tableView(harness.table, validateDrop: info, proposedRow: 1, proposedDropOperation: .above) == [])
            #expect(coordinator.tableView(harness.table, validateDrop: info, proposedRow: 0, proposedDropOperation: .on) == [])
            #expect(coordinator.tableView(harness.table, validateDrop: info, proposedRow: 0, proposedDropOperation: .above) == .move)
            // 别的视图拖来的不收。
            #expect(coordinator.tableView(harness.table, validateDrop: FakeDraggingInfo(source: nil), proposedRow: 0, proposedDropOperation: .above) == [])

            #expect(coordinator.tableView(harness.table, acceptDrop: info, row: 0, dropOperation: .above))
            let model = harness.model
            #expect(await UIProbe.waitUntil(timeout: .seconds(15)) {
                model.activity == nil && model.history.commits.map(\.subject) == ["one", "two", "base"]
            })
        }

        @Test("分支页：双击分支行切换；tag 区「推送全部 tag」按钮")
        func branchesPage() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["a.txt": "a\n"], message: "a", in: url)
            try await fixture.git("branch", "target", in: url)
            try await fixture.commit(["b.txt": "b\n"], message: "b", in: url)
            try await fixture.git("tag", "-a", "v1", "-m", "one", in: url)
            let bare = try await fixture.makeRepository("bare")
            try await fixture.git("config", "core.bare", "true", in: bare)
            try await fixture.git("remote", "add", "origin", bare.path, in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            #expect(await UIProbe.waitUntil { model.refsLoaded && model.tags.count == 1 })
            let window = await UIProbe.mount(BranchesView(repository: model), size: NSSize(width: 900, height: 600))
            defer { UIProbe.close(window) }

            // 推送全部 tag。
            let push = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "推送全部 tag" })
            push.press()
            #expect(await UIProbe.waitUntil(timeout: .seconds(15)) { model.activity == nil })
            #expect(try await fixture.git("tag", "--list", in: bare) == "v1")

            // 双击 target 行：切过去。
            let row = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("target") })
            let frame = try #require(UIProbe.windowFrame(of: row, in: window))
            let point = NSPoint(x: frame.midX, y: frame.midY)
            // 窗口内弹窗盖着时：落在弹窗上的双击不能切到底下的分支。
            let covered = await UIProbe.mount(ZStack {
                BranchesView(repository: model)
                UDModal(onDismiss: {}) { Color.clear.frame(width: 300, height: 200) }
            }, size: NSSize(width: 900, height: 600))
            defer { UIProbe.close(covered) }
            func reachesList(_ window: NSWindow) -> Bool {
                UIProbe.hitView(at: point, in: window).map { sequence(first: $0, next: \.superview).contains { $0 is NativeListTable } } ?? false
            }
            #expect(!reachesList(covered), "弹窗盖着时点得到底下的列表")
            #expect(reachesList(window), "分支行点不到")
            UIProbe.click(at: point, in: window)
            #expect(model.branchesPage.selectedRef == "refs/heads/target" && model.activity == nil && model.currentBranchName != "target", "单击只选中")
            UIProbe.click(at: point, in: window, clickCount: 2)
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.currentBranchName == "target" })
        }

        @Test("设置 ▸ 通用：通知开关与三个子项；打开时请求一次授权（记录用的发送层）")
        func notificationSettings() async throws {
            let fixture = try UIFixture()
            let sender = RecordingNotificationSender()
            let notifier = AppNotifier(sender: sender, defaults: fixture.defaults)
            fixture.defaults.set(false, forKey: DefaultsKey.notificationsEnabled)
            let view = GeneralSettingsView(notifier: notifier).defaultAppStorage(fixture.defaults)
            let window = await UIProbe.mount(view, size: NSSize(width: 640, height: 700))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "系统通知" } != nil)
            #expect(UIProbe.nodes(in: window).first { $0.label == "远端有新提交" } == nil)   // 总开关关着时不显示子项

            // 设置行把行标题交给行内的开关当读屏名字，左侧的标题文字随即退出无障碍树：「系统通知」只读一遍，读到的就是开关。
            let switchRoles: Set<String> = [NSAccessibility.Role.checkBox.rawValue, NSAccessibility.Role.button.rawValue]
            #expect(await UIProbe.waitUntil { UIProbe.nodes(in: window).filter { $0.label == "系统通知" }.count == 1 })
            let named = UIProbe.nodes(in: window).filter { $0.label == "系统通知" }
            #expect(named.count == 1, "行标题与开关名字只该读一遍")
            let master = try #require(named.first { switchRoles.contains($0.role) })
            master.press()
            #expect(await UIProbe.waitUntil { fixture.defaults.bool(forKey: DefaultsKey.notificationsEnabled) })
            #expect(await UIProbe.waitUntil { sender.authorizationRequests == 1 })
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "PR 检查完成" } != nil)
            #expect(UIProbe.nodes(in: window).contains { $0.label == "推送时包含附注 tag" })
        }
    }
}

/// 表格内拖放校验用的假 `NSDraggingInfo`（只有 `draggingSource` 有意义）。
@MainActor
final class FakeDraggingInfo: NSObject, NSDraggingInfo {
    private let source: Any?
    init(source: Any?) { self.source = source }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint { .zero }
    var draggedImageLocation: NSPoint { .zero }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { NSPasteboard(name: NSPasteboard.Name("uGitTests.drag")) }
    var draggingSource: Any? { source }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation {
        get { .default }
        set {}
    }
    var animatesToDestination: Bool {
        get { false }
        set {}
    }
    var numberOfValidItemsForDrop: Int {
        get { 1 }
        set {}
    }
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
