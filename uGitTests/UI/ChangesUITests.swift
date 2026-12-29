import AppKit
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// 更改页：键盘导航与滚动跟随（U2）、行的 AX 动作与右键菜单（U8 / U9）、标题回车跳到正文（U12）、
    /// 切页后焦点（U13）、窗口初始焦点不进文本框（U30）、草稿经界面输入持久化（U1）。
    @Suite("更改页")
    struct Changes {
        /// 一个提交过的仓库，外加 `count` 个未跟踪文件 `f000.txt`…（按路径排序）。
        static func makeRepository(_ fixture: UIFixture, files count: Int, drafts: CommitDraftStore? = nil) async throws -> RepositoryModel {
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            for index in 0..<count {
                try "file \(index)\n".write(to: url.appendingPathComponent(String(format: "f%03d.txt", index)), atomically: true, encoding: .utf8)
            }
            let model = try await fixture.openRepository(url, drafts: drafts)
            let loaded = await UIProbe.waitUntil { model.changes.totalCount == count }
            try #require(loaded, "改动没加载出来：\(model.errorMessage ?? "-")")
            return model
        }

        static func rowID(_ index: Int) -> String {
            "change-row:\(ChangeSection.untracked.rawValue):" + String(format: "f%03d.txt", index)
        }

        /// 左栏文件列表的滚动视图（左栏里最高的那个；提交正文的 TextEditor 也是滚动视图，但很矮）。
        static func listScrollView(in window: NSWindow) throws -> NSScrollView {
            let content = try #require(window.contentView)
            let candidates = UIProbe.views(of: NSScrollView.self, in: content).filter {
                $0.convert($0.bounds, to: nil).minX < 330
            }
            return try #require(candidates.max { $0.frame.height < $1.frame.height })
        }

        /// 行在窗口里完整可见（在列表滚动视图的可视区之内）。
        static func isVisible(_ id: String, in window: NSWindow) throws -> Bool {
            let list = try listScrollView(in: window)
            let visible = list.convert(list.contentView.frame, to: nil)
            guard let node = UIProbe.node(identifier: id, in: window),
                  let frame = UIProbe.windowFrame(of: node, in: window) else { return false }
            return visible.insetBy(dx: -1, dy: -1).contains(frame)
        }

        @Test("↓ 连按：选中跟着走，列表滚动让选中行可见；鼠标（直接选中）不滚动")
        func keyboardScrollFollows() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 60)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 520))
            defer { UIProbe.close(window) }
            #expect(try !Self.isVisible(Self.rowID(40), in: window))

            // 页面出现时焦点在列表上（U13），↓ 直接可用。
            for _ in 0...40 { await UIProbe.keyDown(UIProbe.Key.down, in: window) }
            #expect(model.changes.selectedItem?.path == "f040.txt")
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { (try? Self.isVisible(Self.rowID(40), in: window)) == true },
                    "键盘移动后选中行应滚进可视区")

            // 「鼠标」选中（不经键盘）：不滚动。
            let list = try Self.listScrollView(in: window)
            let offset = list.contentView.bounds.origin.y
            let far = try #require(model.changes.sections.first?.items.first { $0.path == "f002.txt" })
            model.changes.select(far, repository: model.root, client: model.client)
            await UIProbe.settle(200)
            #expect(list.contentView.bounds.origin.y == offset, "鼠标点选不该触发 scrollTo")
        }

        @Test("文件行：默认动作选中，命名动作暂存；右键菜单与「…」同一组操作")
        func rowAccessibilityAndContextMenu() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 3)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 520))
            defer { UIProbe.close(window) }

            let row = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == Self.rowID(1) })
            #expect(row.isButton)
            #expect(row.press())
            #expect(model.changes.selectedItem?.path == "f001.txt")

            #expect(row.customActions.map(\.name).contains("在 Finder 中显示"))
            #expect(row.perform("暂存整个文件"))
            #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .staged } })

            // 右键：从内容视图要这一行位置的菜单（`.contextMenu` 的原生菜单）。
            let untracked = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == Self.rowID(2) })
            let frame = try #require(UIProbe.windowFrame(of: untracked, in: window))
            let point = NSPoint(x: frame.maxX - 60, y: frame.midY)
            let menu = UIProbe.contextMenu(at: point, in: window)
            let titles = menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
            let expected = ChangeRowActions.actions(repository: model, item: try #require(model.changes.selectedItem.flatMap { _ in
                model.changes.sections.first { $0.kind == .untracked }?.items.first { $0.path == "f002.txt" }
            })).filter { !$0.isDivider }.map(\.title)
            #expect(titles == expected, "右键菜单应与「…」下拉同一组操作：\(titles)")
            // 按菜单项真的执行。
            let stageIndex = try #require(menu?.items.firstIndex { $0.title == "暂存" })
            menu?.performActionForItem(at: stageIndex)
            #expect(await UIProbe.waitUntil { model.changes.sections.first { $0.kind == .staged }?.items.contains { $0.path == "f002.txt" } == true })
        }

        @Test("U24：丢弃后文件消失，选中落到同分区的下一项")
        func discardSelectsNext() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 3)
            defer { model.stop() }
            let item = try #require(model.changes.sections.first?.items.first { $0.path == "f001.txt" })
            model.changes.select(item, repository: model.root, client: model.client)
            try FileManager.default.removeItem(at: model.root.appendingPathComponent("f001.txt"))
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 2 })
            #expect(model.changes.selectedItem?.path == "f002.txt")

            // 末项消失：落到新的末项。
            try FileManager.default.removeItem(at: model.root.appendingPathComponent("f002.txt"))
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 1 })
            #expect(model.changes.selectedItem?.path == "f000.txt")
        }

        @Test("标题框按回车：不提交，焦点跳到正文；输入经界面写进草稿存储")
        func returnInSummaryMovesToBody() async throws {
            let fixture = try UIFixture()
            let store = fixture.makeDraftStore()
            let model = try await Self.makeRepository(fixture, files: 1, drafts: store)
            defer { model.stop() }
            // 有暂存的改动：回车如果还是提交，这里就真的会提交。
            try await fixture.git("add", "--all", in: model.root)
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .staged } })
            let head = try await fixture.git("rev-parse", "HEAD", in: model.root)

            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 520))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            let summary = try #require(UIProbe.editableTextFields(in: content).first { $0.placeholderString == "提交标题（必填）" })
            await UIProbe.type("修复登录", into: summary, in: window)
            #expect(model.changes.draft.summary == "修复登录")
            #expect(model.canCommit)

            await UIProbe.pressReturn(in: summary, in: window)
            let body = UIProbe.views(of: NSTextView.self, in: content).first { $0.isEditable && !$0.isFieldEditor }
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { window.firstResponder === body }, "回车后焦点应在正文：\(String(describing: window.firstResponder))")
            await UIProbe.settle(300)
            #expect(model.activity == nil)
            #expect(try await fixture.git("rev-parse", "HEAD", in: model.root) == head, "标题里按回车不该提交")
            #expect(model.changes.draft.summary == "修复登录")

            store.flush()
            #expect(store.snapshot(for: model.root)?.summary == "修复登录")
        }

        @Test("U30：窗口挂上后第一响应者不是文本框（↑↓ / 空格不会进输入框）")
        func initialFocusIsNotTextField() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 2)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 520))
            defer { UIProbe.close(window) }
            await UIProbe.settle(200)
            #expect(!(window.firstResponder is NSText), "初始第一响应者：\(String(describing: window.firstResponder))")
            await UIProbe.keyDown(UIProbe.Key.down, in: window)
            #expect(model.changes.selectedItem != nil, "↓ 应当落在文件列表上")
        }

        /// 按住修饰键的方向键（经窗口交给第一响应者，同 `UIProbe.keyDown`）。
        static func arrow(_ keyCode: UInt16, modifiers: NSEvent.ModifierFlags, in window: NSWindow) async {
            let scalar = keyCode == UIProbe.Key.down ? NSDownArrowFunctionKey : NSUpArrowFunctionKey
            window.sendEvent(UIProbe.keyEvent(keyCode, characters: String(UnicodeScalar(scalar)!), in: window, modifiers: modifiers))
            await UIProbe.settle(40)
        }

        @Test("多选：⌘ / ⇧ 点击（行的命名动作）、⇧↓、⌘A；diff 区换成「已选 N 个文件」；右键给批量操作")
        func multiSelection() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 6)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 560))
            defer { UIProbe.close(window) }

            let first = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == Self.rowID(1) })
            #expect(first.press())
            #expect(model.changes.selectedItem?.path == "f001.txt")
            // ⌘ 点击 = 「加入选择」（VoiceOver 按不住 ⌘，动作和点击走同一个入口）。
            let third = try #require(UIProbe.node(identifier: Self.rowID(3), in: window))
            #expect(third.perform("加入选择"))
            #expect(model.changes.selectedItems.map(\.path) == ["f001.txt", "f003.txt"])
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "已选 2 个文件" } != nil, "diff 区应显示多选摘要")

            // ⇧ 点击 = 「连选到这里」：从锚点 f003 连到 f005。
            let fifth = try #require(UIProbe.node(identifier: Self.rowID(5), in: window))
            #expect(fifth.perform("连选到这里"))
            #expect(model.changes.selectedItems.map(\.path) == ["f003.txt", "f004.txt", "f005.txt"])

            // 右键选中的行：批量操作，并作用于整个选中。
            let row = try #require(UIProbe.node(identifier: Self.rowID(4), in: window))
            let frame = try #require(UIProbe.windowFrame(of: row, in: window))
            let menu = UIProbe.contextMenu(at: NSPoint(x: frame.maxX - 60, y: frame.midY), in: window)
            let titles = menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
            let expected = ChangeRowActions.batchActions(repository: model, items: model.changes.selectedItems)
                .filter { !$0.isDivider }.map(\.title)
            #expect(titles == expected, "多选里的行右键应是批量操作：\(titles)")
            #expect(titles.contains("暂存 3 个文件") && titles.contains("储藏所选文件…") && titles.contains("复制 3 个路径"))
            let stageIndex = try #require(menu?.items.firstIndex { $0.title == "暂存 3 个文件" })
            menu?.performActionForItem(at: stageIndex)
            #expect(await UIProbe.waitUntil { model.changes.sections.first { $0.kind == .staged }?.items.count == 3 })
            // 暂存后三个文件换到已暂存分区，选中跟着走。
            #expect(model.changes.selectedItems.map(\.path) == ["f003.txt", "f004.txt", "f005.txt"])
            #expect(model.changes.selectedItems.allSatisfy { $0.section == .staged })

            // 普通点击回到单选；⇧↓ 扩选；⌘A 全选。
            let zero = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == Self.rowID(0) })
            #expect(zero.press())
            await Self.arrow(UIProbe.Key.down, modifiers: .shift, in: window)
            await Self.arrow(UIProbe.Key.down, modifiers: .shift, in: window)
            #expect(model.changes.selectedItems.map(\.path) == ["f000.txt", "f001.txt", "f002.txt"])
            window.sendEvent(UIProbe.keyEvent(0, characters: "a", in: window, modifiers: .command))
            await UIProbe.settle(60)
            #expect(model.changes.selectedIDs.count == 6, "⌘A 应全选：\(model.changes.selectedIDs.count)")
        }

        @Test("过滤：打字按路径过滤（不分大小写）、分区计数跟着变、选项下拉、Esc 清空")
        func filterTyping() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 12)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 560))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { UIProbe.editableTextFields(in: content).contains { $0.placeholderString == "过滤文件" } })
            let field = try #require(UIProbe.editableTextFields(in: content).first { $0.placeholderString == "过滤文件" })

            await UIProbe.type("F01", into: field, in: window)
            #expect(model.changes.filterText == "F01")
            #expect(model.changes.visibleSections.first?.items.map(\.path) == ["f010.txt", "f011.txt"])
            #expect(model.changes.totalCount == 12)
            #expect(await UIProbe.waitUntil { UIProbe.node(identifier: Self.rowID(3), in: window) == nil }, "被滤掉的行不再显示")
            #expect(UIProbe.node(identifier: Self.rowID(10), in: window) != nil)
            #expect(UIProbe.nodes(in: window).contains { $0.label == "2 / 12" }, "标题处显示过滤后 / 总数")

            // 选项：仅已暂存——未跟踪的都被滤掉，显示「没有符合过滤条件的文件」。
            model.changes.toggleFilterOption(.staged)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "没有符合过滤条件的文件" } != nil)
            model.changes.toggleFilterOption(.staged)

            // Esc：清空文字与选项。
            await UIProbe.keyDown(UIProbe.Key.escape, in: window)
            if model.changes.filter.isActive {
                // 字段编辑器把 esc 翻成 cancelOperation:（测试窗口不是 key window 时不一定），沿响应链补发一次。
                _ = window.firstResponder?.tryToPerform(#selector(NSResponder.cancelOperation(_:)), with: nil)
            }
            #expect(await UIProbe.waitUntil { !model.changes.filter.isActive }, "Esc 应清空过滤")
            #expect(model.changes.visibleCount == 12)

            // ⌘L（菜单「仓库 ▸ 过滤更改」）：焦点进过滤框。
            window.makeFirstResponder(nil)
            model.changes.requestFilterFocus()
            #expect(await UIProbe.waitUntil(timeout: .seconds(3)) { field.currentEditor() != nil && window.firstResponder === field.currentEditor() },
                    "⌘L 后第一响应者：\(String(describing: window.firstResponder))")
        }

        @Test("撤销上一次提交：未推送时出现；撤销后改动回到暂存区、说明填回；再撤销回到原提交；已推送不出现")
        func undoLastCommit() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 0)
            defer { model.stop() }
            try await fixture.commit(["b.txt": "b\n"], message: "第二个提交\n\n说明正文", in: model.root)
            let second = try await fixture.git("rev-parse", "HEAD", in: model.root)
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.changes.headCommit?.sha == second })
            #expect(model.undoableCommit?.subject == "第二个提交")

            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 560))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "第二个提交" } != nil)
            let undo = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "undo-last-commit" })
            #expect(undo.press())
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) {
                model.activity == nil && model.changes.sections.first { $0.kind == .staged }?.items.map(\.path) == ["b.txt"]
            })
            #expect(model.changes.draft.summary == "第二个提交")
            #expect(model.changes.draft.body == "说明正文")
            #expect(try await fixture.git("rev-list", "--count", "HEAD", in: model.root) == "1")
            // 回到第一个提交（根提交）：不能再撤销，条消失。
            #expect(await UIProbe.waitUntil { model.changes.headCommit?.isRoot == true && model.undoableCommit == nil })

            // 状态栏「撤销」：回到原提交，填回的说明清掉。
            let undoID = try #require(model.lastHistoryUndo?.id)
            model.undoHistoryChange(undoID)
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.activity == nil && model.status?.branch.oid == second })
            #expect(model.changes.draft.isEmpty)

            // 推到上游之后不再出现。
            let bare = try await fixture.makeRepository("bare")
            try await fixture.git("config", "core.bare", "true", in: bare)
            try await fixture.git("remote", "add", "origin", bare.path, in: model.root)
            try await fixture.git("push", "--quiet", "-u", "origin", "main", in: model.root)
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.status?.branch.aheadBehind?.ahead == 0 })
            #expect(model.undoableCommit == nil)
            #expect(await UIProbe.waitUntil { UIProbe.node(identifier: "undo-last-commit", in: window) == nil })
        }

        @Test("储藏所选文件：只收走选中的，其余留在工作区")
        func stashSelection() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 3)
            defer { model.stop() }
            let items = try #require(model.changes.sections.first?.items.filter { $0.path != "f001.txt" })
            // 多选菜单的「储藏所选文件…」：开「储藏改动」弹窗，预先只勾选中的两个文件。
            let action = try #require(ChangeRowActions.batchActions(repository: model, items: items).first { $0.title == "储藏所选文件…" })
            action.run()
            guard case .stash(let draft)? = model.dialog else {
                Issue.record("应打开「储藏改动」弹窗：\(String(describing: model.dialog))")
                return
            }
            #expect(draft.selectedFiles.map(\.path) == ["f000.txt", "f002.txt"])
            #expect(draft.visibleFiles.count == 3)
            let request = try #require(draft.request)
            #expect(request.paths == ["f000.txt", "f002.txt"] && request.includeUntracked && !request.keepIndex)
            model.dialog = nil
            model.stash(request)
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.activity == nil && model.changes.totalCount == 1 })
            #expect(model.changes.sections.first?.items.map(\.path) == ["f001.txt"])
            #expect(model.stashes.count == 1)
        }

        /// 测试窗口不是真正的 key window（宿主不在前台），SwiftUI 的 `@FocusState` 在这种窗口里不落到
        /// 第一响应者上，所以「切回更改页焦点回到文件列表」只能人工点验（见 `native-swift-plan.md` §0）；
        /// 这里钉住 AppKit 一侧：历史页的提交表格成为第一响应者、用户在打字时不抢。
        @Test("U13：切到历史页焦点给提交表格；正在文本框里打字时不抢")
        func historyTakesFocus() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 3)
            try await fixture.commit(["b.txt": "b\n"], message: "second", in: model.root)
            let windowModel = fixture.makeWindowModel()
            windowModel.open(path: model.root.path)
            model.stop()
            defer { windowModel.closeRepository() }
            let repository = try #require(windowModel.repository)
            #expect(await UIProbe.waitUntil { repository.status != nil })

            let view = MainWindowView(window: windowModel).environment(HostingServices.live(isRunningTests: true))
            let window = await UIProbe.mount(view, size: NSSize(width: 1200, height: 700))
            defer { UIProbe.close(window) }

            windowModel.selectSection(.history)
            let tableFocused = await UIProbe.waitUntil(timeout: .seconds(5)) { window.firstResponder is CommitTable }
            #expect(tableFocused, "历史页的第一响应者：\(String(describing: window.firstResponder))")

            // 正在打字（标题框是第一响应者）时历史页出现：表格不抢焦点。
            windowModel.selectSection(.changes)
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { UIProbe.editableTextFields(in: content).contains { $0.placeholderString == "提交标题（必填）" } })
            let summary = try #require(UIProbe.editableTextFields(in: content).first { $0.placeholderString == "提交标题（必填）" })
            await UIProbe.type("x", into: summary, in: window)
            let commitTable = CommitTable()
            commitTable.takesFocusOnAttach = true
            content.addSubview(commitTable)
            await UIProbe.settle(150)
            #expect(window.firstResponder is NSText, "正在打字时不该被表格抢走焦点：\(String(describing: window.firstResponder))")
            commitTable.removeFromSuperview()
        }

        @Test("提交标题框不自动获得焦点：打开窗口时、从历史页切回更改页时都不抢")
        func summaryNotAutofocused() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture, files: 3)
            let windowModel = fixture.makeWindowModel()
            windowModel.open(path: model.root.path)
            model.stop()
            defer { windowModel.closeRepository() }
            let repository = try #require(windowModel.repository)
            #expect(await UIProbe.waitUntil { repository.status != nil })

            // 同 App 的 WindowRoot：主窗口挂着 WindowChromeConfigurator。
            let view = MainWindowView(window: windowModel)
                .background(WindowChromeConfigurator())
                .environment(HostingServices.live(isRunningTests: true))
            let window = await UIProbe.mount(view, size: NSSize(width: 1200, height: 700))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { UIProbe.editableTextFields(in: content).contains { $0.placeholderString == "提交标题（必填）" } })
            func typingField() -> Bool { (window.firstResponder as? NSTextView)?.isFieldEditor == true }
            await UIProbe.settle(300)
            #expect(!typingField(), "打开时：\(String(describing: window.firstResponder))")
            // 窗口第一次成为 key 时 AppKit 选的初始焦点：是占位视图，不是输入框（离屏测试窗口不会真的成为 key，这里钉配置）。
            #expect(window.initialFirstResponder is WindowChromeConfigurator.ProbeView,
                    "初始第一响应者：\(String(describing: window.initialFirstResponder))")

            // 历史页会把焦点给提交表格（U13）；负载重时可能来不及，这里只是铺垫，等一会儿不强求。
            windowModel.selectSection(.history)
            _ = await UIProbe.waitUntil(timeout: .seconds(5)) { window.firstResponder is CommitTable }
            windowModel.selectSection(.changes)
            await UIProbe.settle(400)
            #expect(!typingField(), "从历史页切回：\(String(describing: window.firstResponder))")
        }

        @Test("冲突标记：行与状态条显示剩余处数，外部改文件后自动变成「已解决，待标记」、「继续」可按")
        func conflictMarkerProgress() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["c.txt": "base\n"], message: "base", in: url)
            try await fixture.git("switch", "--quiet", "-c", "feature", in: url)
            try await fixture.commit(["c.txt": "theirs\n"], message: "theirs", in: url)
            try await fixture.git("switch", "--quiet", "main", in: url)
            try await fixture.commit(["c.txt": "ours\n"], message: "ours", in: url)
            _ = try? await fixture.git("merge", "--no-edit", "feature", in: url)

            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            let counted = await UIProbe.waitUntil { model.changes.conflictProgress(for: "c.txt") == .markers(1) && model.operationState != nil }
            try #require(counted, "冲突没数出来：\(model.errorMessage ?? "-")")
            let state = try #require(model.operationState)
            let window = await UIProbe.mount(VStack(spacing: 0) {
                OperationBanner(repository: model, state: state)
                ChangesView(repository: model)
            }, size: NSSize(width: 1100, height: 560))
            defer { UIProbe.close(window) }

            let rowID = "change-row:\(ChangeSection.conflicted.rawValue):c.txt"
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == rowID && $0.label.contains("1 处冲突") } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "operation-banner-progress" && $0.label == "还有 1 个文件 · 1 处冲突" } != nil)
            #expect(!model.canContinueOperation)

            // 外部编辑器保存：不调用刷新，等 FSEvents。
            try "ours and theirs\n".write(to: url.appendingPathComponent("c.txt"), atomically: true, encoding: .utf8)
            #expect(await UIProbe.waitForNode(in: window, timeout: .seconds(10)) {
                $0.identifier == rowID && $0.label.contains("已解决，待标记")
            } != nil)
            #expect(await UIProbe.waitForNode(in: window) {
                $0.identifier == "operation-banner-progress" && $0.label == "冲突已全部解决，可以继续"
            } != nil)
            #expect(model.canContinueOperation)
        }
    }
}
