import AppKit
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// M6 diff 视图：并排模式的选区与按行暂存、键盘（↑↓ / n p / ⌥↑↓ / 空格）、⌘F 查找条（走第一响应者）、
    /// 点折叠行展开上下文、工具栏切换、图片 diff 画布。鼠标直调视图方法，按键交给窗口的第一响应者
    /// （`UIProbe` 注释里的进程内驱动方式），不经 XCUITest / 真实 GUI。
    @Suite("diff 视图（M6）")
    struct DiffViewBehavior {
        /// 两个 hunk：
        /// 0 `@@ -1,4 +1,4 @@` · 1 ` one` · 2 `-two` · 3 `+TWO` · 4 ` three` · 5 ` four`
        /// 6 `@@ -10,2 +10,3 @@` · 7 ` ten` · 8 `+ten-and-half` · 9 ` eleven`
        static let diff = """
            diff --git a/f.txt b/f.txt
            index 1111111..2222222 100644
            --- a/f.txt
            +++ b/f.txt
            @@ -1,4 +1,4 @@
             one
            -two
            +TWO
             three
             four
            @@ -10,2 +10,3 @@
             ten
            +ten-and-half
             eleven

            """

        @MainActor
        final class Harness {
            let window: UIProbe.Window
            let container: DiffContainerView
            private(set) var changes: [IndexSet] = []
            var expansions: [DiffExpandAction] = []

            var document: DiffDocumentView { container.document }

            init(diff: String = DiffViewBehavior.diff, mode: DiffViewMode = .unified, size: NSSize = NSSize(width: 800, height: 400)) async throws {
                let file = try #require(try GitDiffParser.parse(diff).first)
                container = DiffContainerView(frame: NSRect(origin: .zero, size: size))
                window = await UIProbe.mount(nsView: container, size: size)
                container.setMode(mode)
                container.setLayout(DiffLayout(file: file))
                container.onSelectionChange = { [weak self] in self?.changes.append($0) }
                container.document.onExpand = { [weak self] in self?.expansions.append($0) }
            }

            func close() { UIProbe.close(window) }

            /// 并排模式下第 `pair` 行对、某一列的中点（正文坐标）。
            func splitPoint(pair: Int, side: DiffSide) -> NSPoint {
                let visible = container.scrollView.contentView.bounds
                let columns = document.splitColumns(visibleWidth: visible.width)
                let x = visible.minX + columns.columnX(side) + columns.columnWidth / 2
                return NSPoint(x: x, y: document.geometry.y(forRow: pair) + document.geometry.lineHeight / 2)
            }

            func point(row: Int, x: CGFloat = 80) -> NSPoint {
                NSPoint(x: x, y: document.geometry.y(forRow: row) + document.geometry.lineHeight / 2)
            }

            /// 交给第一响应者的按键（`NSWindow.sendEvent` 的 keyDown 路径）。
            func key(_ code: UInt16, _ characters: String, _ modifiers: NSEvent.ModifierFlags = []) async {
                window.sendEvent(UIProbe.keyEvent(code, characters: characters, in: window, modifiers: modifiers))
                await UIProbe.settle(30)
            }

            static let down = String(UnicodeScalar(NSDownArrowFunctionKey)!)
            static let up = String(UnicodeScalar(NSUpArrowFunctionKey)!)
        }

        // MARK: - 并排

        @Test("并排：行号栏让位；点左列选删除行、右列选新增行；⌘ 点另一侧增选；拖左列只收左侧")
        func splitSelection() async throws {
            let harness = try await Harness(mode: .split)
            defer { harness.close() }
            let split = try #require(harness.document.split)
            #expect(harness.container.gutter.isHidden)
            #expect(harness.container.scrollView.frame.minX == 0)
            // 行对：0 头 · 1 one · 2 (-two, +TWO) · 3 three · 4 four · 5 头 · 6 ten · 7 (空, +ten-and-half) · 8 eleven
            #expect(split.count == 9)

            UIProbe.drag(harness.document, through: [harness.splitPoint(pair: 2, side: .left)])
            #expect(harness.document.selection == IndexSet(integer: 2))
            UIProbe.drag(harness.document, through: [harness.splitPoint(pair: 2, side: .right)], modifiers: .command)
            #expect(harness.document.selection == IndexSet([2, 3]))
            #expect(harness.changes.last == IndexSet([2, 3]))

            // 空位点不出东西；拖过空位只收这一侧。
            UIProbe.drag(harness.document, through: [harness.splitPoint(pair: 7, side: .left)])
            #expect(harness.document.selection.isEmpty)
            UIProbe.drag(harness.document, through: [harness.splitPoint(pair: 6, side: .right), harness.splitPoint(pair: 8, side: .right)])
            #expect(harness.document.selection == IndexSet([7, 8, 9]))
            let layout = try #require(harness.document.layout)
            #expect(layout.lineIDs(forRows: harness.document.selection) == [GitDiffLineID(hunk: 1, line: 1)])

            // 点 hunk 头：整块（两侧）。
            UIProbe.drag(harness.document, through: [harness.splitPoint(pair: 0, side: .right)])
            #expect(harness.document.selection == IndexSet(integersIn: 0...5))
        }

        @Test("切换模式：选区（统一行）保留，行号栏随之出现 / 隐藏，文档宽度随模式重算")
        func switchMode() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            UIProbe.drag(harness.document, through: [harness.point(row: 2), harness.point(row: 3)])
            #expect(harness.document.selection == IndexSet([2, 3]))
            harness.container.setMode(.split)
            #expect(harness.document.mode == .split)
            #expect(harness.document.selection == IndexSet([2, 3]))
            #expect(harness.container.gutter.isHidden)
            #expect(harness.document.frame.width == harness.container.scrollView.contentSize.width)
            harness.container.setMode(.unified)
            #expect(!harness.container.gutter.isHidden)
            #expect(harness.document.split == nil)
            #expect(harness.document.selection == IndexSet([2, 3]))
        }

        @Test("并排横向滚动：两列文字一起平移，文档只比可视区多出文字超宽的部分")
        func splitHorizontalScroll() async throws {
            var diff = "diff --git a/w b/w\n--- a/w\n+++ b/w\n@@ -1,1 +1,1 @@\n"
            diff += "-" + String(repeating: "left ", count: 80) + "\n+" + String(repeating: "right ", count: 80) + "\n"
            let harness = try await Harness(diff: diff, mode: .split, size: NSSize(width: 600, height: 200))
            defer { harness.close() }
            let visibleWidth = harness.container.scrollView.contentSize.width
            #expect(harness.document.frame.width > visibleWidth)
            let clip = harness.container.scrollView.contentView
            clip.scroll(to: NSPoint(x: 200, y: 0))
            harness.container.scrollView.reflectScrolledClipView(clip)
            #expect(clip.bounds.minX == 200)
            // 横向滚动后点左列仍选左侧（命中按可视区分列）。
            UIProbe.drag(harness.document, through: [harness.splitPoint(pair: 1, side: .left)])
            #expect(harness.document.selection == IndexSet(integer: 1))
            UIProbe.drag(harness.document, through: [harness.splitPoint(pair: 1, side: .right)])
            #expect(harness.document.selection == IndexSet(integer: 2))
        }

        // MARK: - 键盘

        @Test("键盘：↓↑ 逐行单选、⇧↓ 扩展、n / p 与 ⌥↓ / ⌥↑ 跳 hunk 选整块、空格翻页")
        func keyboard() async throws {
            var diff = DiffViewBehavior.diff
            diff = diff.replacingOccurrences(of: "@@ -10,2 +10,3 @@\n ten\n+ten-and-half\n eleven\n",
                                             with: "@@ -10,2 +10,3 @@\n ten\n+ten-and-half\n eleven\n@@ -100,40 +101,40 @@\n"
                                             + (0..<40).map { " filler \($0)\n" }.joined())
            let harness = try await Harness(diff: diff, size: NSSize(width: 700, height: 240))
            defer { harness.close() }
            harness.window.makeFirstResponder(harness.document)

            await harness.key(UIProbe.Key.down, Harness.down)
            #expect(harness.document.cursor == 0)
            #expect(harness.document.selection.isEmpty)  // 停在 hunk 头上不选
            await harness.key(UIProbe.Key.down, Harness.down)
            await harness.key(UIProbe.Key.down, Harness.down)
            #expect(harness.document.cursor == 2)
            #expect(harness.document.selection == IndexSet(integer: 2))
            await harness.key(UIProbe.Key.down, Harness.down, .shift)
            #expect(harness.document.selection == IndexSet([2, 3]))
            await harness.key(UIProbe.Key.up, Harness.up)
            #expect(harness.document.selection == IndexSet(integer: 2))

            await harness.key(45, "n")
            #expect(harness.document.cursor == 6)
            #expect(harness.document.selection == IndexSet(integersIn: 6...9))
            await harness.key(UIProbe.Key.down, Harness.down, .option)
            #expect(harness.document.cursor == 10)
            await harness.key(UIProbe.Key.down, Harness.down, .option)
            #expect(harness.document.cursor == 10, "最后一块之后没有了，原地不动")
            await harness.key(35, "p")
            #expect(harness.document.cursor == 6)
            await harness.key(UIProbe.Key.up, Harness.up, .option)
            #expect(harness.document.cursor == 0)
            #expect(harness.document.selection == IndexSet(integersIn: 0...5))

            let clip = harness.container.scrollView.contentView
            clip.scroll(to: .zero)
            await harness.key(49, " ")
            let afterPage = clip.bounds.minY
            #expect(afterPage > 0)
            await harness.key(49, " ", .shift)
            #expect(clip.bounds.minY < afterPage)

            // ⌘ 组合不在 keyDown 里处理（交给菜单 / 响应链），选区不变。
            let before = harness.document.selection
            await harness.key(45, "n", .command)
            #expect(harness.document.selection == before)
        }

        @Test("键盘（并排）：↓ 在空位那一侧自动落到另一侧的行")
        func keyboardSplit() async throws {
            let harness = try await Harness(mode: .split)
            defer { harness.close() }
            harness.window.makeFirstResponder(harness.document)
            // 先点左列的 ten（行对 6），再 ↓：行对 7 左边是空位 → 选右侧的 +ten-and-half。
            UIProbe.drag(harness.document, through: [harness.splitPoint(pair: 6, side: .left)])
            await harness.key(UIProbe.Key.down, Harness.down)
            #expect(harness.document.cursor == 7)
            #expect(harness.document.selection == IndexSet(integer: 8))
        }

        // MARK: - 查找

        @Test("⌘F 走第一响应者：查找条出现并拿焦点，输入后高亮全部、⌘G / ⇧⌘G 跳转回绕、esc 收起并把焦点还给正文")
        func find() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            let container = harness.container
            harness.window.makeFirstResponder(harness.document)
            #expect(!container.isFindBarVisible)

            // 主菜单有「查找…」（performTextFinderAction:）就照它的 tag 从第一响应者派发；没有就走 performKeyEquivalent 兜底。
            let findItem = DiffSelectionBehavior.Harness.mainMenuItem(#selector(NSResponder.performTextFinderAction(_:)))
            print("[diff-find] 主菜单查找项：\(findItem.map { "\($0.title) ⌘\($0.keyEquivalent) tag=\($0.tag)" } ?? "无，走 performKeyEquivalent 兜底")")
            if let findItem, findItem.tag == NSTextFinder.Action.showFindInterface.rawValue {
                #expect(harness.window.firstResponder?.tryToPerform(#selector(NSResponder.performTextFinderAction(_:)), with: findItem) == true)
            } else {
                let command = UIProbe.keyEvent(3, characters: "f", in: harness.window, modifiers: .command)
                #expect(container.performKeyEquivalent(with: command))
            }
            #expect(container.isFindBarVisible)
            // 浮在右上角的小面板，盖在正文上，不把正文往下挤。
            #expect(container.findBar.frame == DiffFindBar.frame(in: container.bounds.width))
            #expect(abs(container.findBar.frame.maxX - (container.bounds.width - DiffFindBar.inset)) < 1)
            #expect(container.findBar.frame.width <= DiffFindBar.maxWidth)
            #expect(container.scrollView.frame.minY == 0)
            #expect(container.findBar.field.currentEditor() != nil, "查找框应拿到焦点")

            await UIProbe.type("T", into: container.findBar.field, in: harness.window)
            await container.waitForSearch()
            // 不分大小写：two TWO three ten ten-and-half 各一处；one / four / eleven / hunk 头没有 t。
            let rows = harness.document.findMatches.map(\.row)
            #expect(rows == [2, 3, 4, 7, 8])
            #expect(harness.document.currentMatch == 0)
            #expect(container.findBar.status == "1 / \(rows.count)")
            if let directory = ProcessInfo.processInfo.environment["UGIT_FIND_PREVIEW"] {
                for (name, appearance) in [("light", NSAppearance.Name.aqua), ("dark", .darkAqua)] {
                    let rep = await UIProbe.render(container, appearance: appearance)
                    try rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "\(directory)/find-\(name).png"))
                }
            }

            // 查找框编辑中按 ⌘G：容器直接处理（字段编辑器自己的查找动作是空操作）。
            let next = UIProbe.keyEvent(5, characters: "g", in: harness.window, modifiers: .command)
            #expect(container.performKeyEquivalent(with: next))
            #expect(harness.document.currentMatch == 1)
            let previous = UIProbe.keyEvent(5, characters: "G", in: harness.window, modifiers: [.command, .shift])
            #expect(container.performKeyEquivalent(with: previous))
            #expect(container.performKeyEquivalent(with: previous))
            #expect(harness.document.currentMatch == rows.count - 1, "往前回绕到最后一个")
            // ↩ 下一个（字段编辑器的 insertNewline:）。
            (container.findBar.field.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
            #expect(harness.document.currentMatch == 0)

            // 焦点回正文后，「查找下一个」（tag 2）经响应链从正文到容器。
            harness.window.makeFirstResponder(harness.document)
            let nextItem = NSMenuItem(title: "下一个", action: #selector(NSResponder.performTextFinderAction(_:)), keyEquivalent: "g")
            nextItem.tag = NSTextFinder.Action.nextMatch.rawValue
            #expect(harness.window.firstResponder?.tryToPerform(#selector(NSResponder.performTextFinderAction(_:)), with: nextItem) == true)
            #expect(harness.document.currentMatch == 1)
            #expect(harness.document.validateMenuItem(nextItem))

            // 焦点不在本 diff 时不接 ⌘F（不抢别处的快捷键）。
            harness.window.makeFirstResponder(nil)
            #expect(!container.performKeyEquivalent(with: UIProbe.keyEvent(3, characters: "f", in: harness.window, modifiers: .command)))

            // esc：收起、清高亮、焦点回正文。
            harness.window.makeFirstResponder(container.findBar.field)
            (container.findBar.field.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
            #expect(!container.isFindBarVisible)
            #expect(harness.document.findMatches.isEmpty)
            #expect(harness.window.firstResponder === harness.document)
            container.layoutSubtreeIfNeeded()
            #expect(container.scrollView.frame.minY == 0)
        }

        @Test("查找词换文档后重查；无匹配时显示「无匹配」")
        func findAcrossLayouts() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            harness.container.showFindBar()
            harness.container.search("zzz", debounce: false)
            await harness.container.waitForSearch()
            #expect(harness.container.findBar.status == "无匹配")
            harness.container.search("eleven", debounce: false)
            await harness.container.waitForSearch()
            #expect(harness.document.findMatches.map(\.row) == [9])
            // 同一文件换版式（如展开上下文）：查找结果按新版式重算。
            let file = try #require(try GitDiffParser.parse(DiffViewBehavior.diff).first)
            harness.container.setLayout(DiffLayout(file: file, options: DiffLayout.Options(expandable: true)))
            await harness.container.waitForSearch()
            let layout = try #require(harness.document.layout)
            #expect(harness.document.findMatches.map { layout.text(at: $0.row) } == ["eleven"])
        }

        // MARK: - 折叠行

        @Test("点折叠行上的按钮发出对应的展开动作；点说明文字不发；↩ 在折叠行上展开全部")
        func gapClicks() async throws {
            let file = try #require(try GitDiffParser.parse(DiffViewBehavior.diff).first)
            let harness = try await Harness()
            defer { harness.close() }
            harness.container.setLayout(DiffLayout(file: file, options: DiffLayout.Options(expandable: true)))
            let layout = try #require(harness.document.layout)
            // 两块之间新侧 5..<10 是 5 行（≤ 20，只有「全部」）；末尾未知（向下 + 到末尾）。
            let gapRows = layout.rows.indices.filter { layout.rows[$0].kind == .gap }
            #expect(gapRows.count == 2)
            let middle = gapRows[0]
            let zones = harness.document.gapZones(Int(layout.rows[middle].hunk), originX: DiffDocumentView.textLeading)
            #expect(zones.map(\.item.action) == [nil, .all(gap: 0)])
            UIProbe.drag(harness.document, through: [harness.point(row: middle, x: zones[1].range.lowerBound + 8)])
            #expect(harness.expansions == [.all(gap: 0)])
            UIProbe.drag(harness.document, through: [harness.point(row: middle, x: zones[0].range.lowerBound + 8)])
            #expect(harness.expansions.count == 1)
            #expect(harness.document.selection.isEmpty)

            let tail = gapRows[1]
            let tailZones = harness.document.gapZones(Int(layout.rows[tail].hunk), originX: DiffDocumentView.textLeading)
            UIProbe.drag(harness.document, through: [harness.point(row: tail, x: tailZones[1].range.lowerBound + 8)])
            #expect(harness.expansions.last == .down(gap: 1, count: DiffExpandAction.step))
            await harness.key(36, "\r")
            #expect(harness.expansions.last == .all(gap: 1))
        }

        @Test("端到端：真实仓库里点折叠行，补读文件后行出现在 diff 里，选区按 (hunk, 行) 保留")
        func expandEndToEnd() async throws {
            let fixture = try UIFixture()
            let repo = try await fixture.makeRepository("expand")
            try await fixture.commit(["f.txt": (1...40).map { "line \($0)" }.joined(separator: "\n") + "\n"], message: "init", in: repo)
            try ((1...40).map { $0 == 20 ? "LINE 20" : "line \($0)" }.joined(separator: "\n") + "\n")
                .write(to: repo.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
            let preferences = DiffPreferences(defaults: fixture.defaults)
            let slot = DiffSlot(preferences: preferences)
            slot.load(DiffLoader.Request(repository: repo, target: .workingTree, paths: ["f.txt"]), client: fixture.environment.client)
            let selection = DiffSelection()
            let window = await UIProbe.mount(
                DiffContentView(slot: slot, onForceLoad: {}, selection: selection).environment(\.diffPreferences, preferences),
                size: NSSize(width: 900, height: 700))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            var view: DiffContainerView?
            await UIProbe.waitUntil(timeout: .seconds(20)) {
                view = UIProbe.views(of: DiffContainerView.self, in: content).first { $0.document.layout != nil }
                return view != nil
            }
            let container = try #require(view)
            let document = container.document
            let layout = try #require(document.layout)
            let removed = try #require(layout.rows.indices.first { layout.rows[$0].kind == .removed })
            UIProbe.drag(document, through: [NSPoint(x: 80, y: document.geometry.y(forRow: removed) + 4)])
            #expect(await UIProbe.waitUntil { selection.rows == IndexSet(integer: removed) })

            // 第一段（新侧 1..<17，16 行）：只有「全部」。
            let gapRow = try #require(layout.rows.indices.first { layout.rows[$0].kind == .gap })
            let zones = document.gapZones(Int(layout.rows[gapRow].hunk), originX: DiffDocumentView.textLeading)
            let all = try #require(zones.last)
            UIProbe.drag(document, through: [NSPoint(x: all.range.lowerBound + 8, y: document.geometry.y(forRow: gapRow) + 4)])
            #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { document.layout?.id != layout.id })
            let expanded = try #require(document.layout)
            #expect(expanded.rows.first?.kind == .expanded)
            #expect(expanded.text(at: 0) == "line 1")
            // 选区搬到新版式上的同一删除行，并同步给 DiffSelection。
            let newRemoved = try #require(expanded.rows.indices.first { expanded.rows[$0].kind == .removed })
            #expect(document.selection == IndexSet(integer: newRemoved))
            #expect(await UIProbe.waitUntil { selection.rows == IndexSet(integer: newRemoved) && selection.lineIDs(in: expanded).count == 1 })
        }

        // MARK: - 工具栏与按行暂存

        @Test("工具栏：点「并排」写进偏好、正文切到并排；忽略空白时按行暂存的菜单项禁用并说明原因")
        func toolbar() async throws {
            let fixture = try UIFixture()
            let preferences = DiffPreferences(defaults: fixture.defaults)
            let slot = DiffSlot(preferences: preferences)
            let file = try #require(try GitDiffParser.parse(DiffViewBehavior.diff).first)
            slot.show(.text(DiffLayout(file: file)))
            var performed: [LineAction] = []
            let actions = DiffLineActions(canStage: true, canUnstage: false, canDiscard: true) { action, _ in performed.append(action) }
            let window = await UIProbe.mount(
                DiffContentView(slot: slot, onForceLoad: {}, selection: DiffSelection(), actions: actions)
                    .environment(\.diffPreferences, preferences),
                size: NSSize(width: 900, height: 600))
            defer { UIProbe.close(window) }

            let splitButton = try #require(await UIProbe.waitForNode(in: window) { $0.label == "并排" }, "工具栏没有「并排」")
            #expect(splitButton.press())
            #expect(await UIProbe.waitUntil { preferences.viewMode == .split })
            #expect(fixture.defaults.string(forKey: DefaultsKey.diffViewMode) == "split")
            let root = try #require(window.contentView)
            let container = try #require(UIProbe.views(of: DiffContainerView.self, in: root).first)
            #expect(await UIProbe.waitUntil { container.document.mode == .split })

            // 放大镜：弹出查找条。
            let finder = try #require(UIProbe.nodes(in: window).first { $0.isButton && $0.label.contains("查找") })
            #expect(finder.press())
            #expect(await UIProbe.waitUntil { container.isFindBarVisible })

            // 忽略空白版式：菜单项禁用、附原因。
            slot.show(.text(DiffLayout(file: file, options: DiffLayout.Options(whitespace: .ignoreAll))))
            #expect(await UIProbe.waitUntil { container.document.layout?.options.whitespace == .ignoreAll })
            UIProbe.drag(container.document, through: [NSPoint(x: 20, y: container.document.geometry.y(forRow: 2) + 4)])
            let event = UIProbe.mouseEvent(.rightMouseDown, at: container.document.convert(
                NSPoint(x: 20, y: container.document.geometry.y(forRow: 2) + 4), to: nil), in: window)
            let menu = try #require(container.document.menu(for: event))
            let stage = try #require(menu.items.first { $0.title.hasPrefix("暂存选中的") })
            #expect(!stage.isEnabled)
            #expect(menu.items.contains { $0.title == "忽略空白时不能按行操作" })
            #expect(performed.isEmpty)
        }

        @Test("端到端：并排模式下点左列 -a、⌘ 点右列 +A，按「暂存所选」只暂存这一对")
        func splitStaging() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["f.txt": "a\nb\nc\nd\ne\n"], message: "init", in: url)
            try "A\nb\nc\nd\nE\n".write(to: url.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)
            let preferences = DiffPreferences(defaults: fixture.defaults)
            preferences.viewMode = .split
            let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
            await model.start()
            #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .unstaged } })
            let item = try #require(model.changes.sections.first { $0.kind == .unstaged }?.items.first)
            model.changes.select(item, repository: model.root, client: model.client)
            let window = await UIProbe.mount(ChangesView(repository: model).environment(\.diffPreferences, preferences),
                                             size: NSSize(width: 1200, height: 800))
            defer { model.stop(); UIProbe.close(window) }
            let content = try #require(window.contentView)
            var found: DiffContainerView?
            await UIProbe.waitUntil(timeout: .seconds(20)) {
                found = UIProbe.views(of: DiffContainerView.self, in: content).first { $0.document.layout != nil && $0.document.mode == .split }
                return found != nil
            }
            let view = try #require(found, "更改页没挂出并排 diff")
            let document = view.document
            let layout = try #require(document.layout)
            let split = try #require(document.split)
            let removedA = try #require(layout.rows.indices.first { layout.rows[$0].kind == .removed && layout.text(at: $0) == "a" })
            let pair = Int(split.pairOfRow[removedA])
            let addedA = try #require(split.pairs[pair].row(on: .right))
            #expect(layout.text(at: addedA) == "A")

            let visible = view.scrollView.contentView.bounds
            let columns = document.splitColumns(visibleWidth: visible.width)
            let y = document.geometry.y(forRow: pair) + document.geometry.lineHeight / 2
            UIProbe.drag(document, through: [NSPoint(x: visible.minX + columns.columnWidth / 2, y: y)])
            UIProbe.drag(document, through: [NSPoint(x: visible.minX + columns.columnWidth * 1.5, y: y)], modifiers: .command)
            #expect(document.selection == IndexSet([removedA, addedA]))
            #expect(await UIProbe.waitUntil { model.changes.diffSelection.rows == IndexSet([removedA, addedA]) })

            let stage = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "暂存所选" })
            #expect(stage.press())
            #expect(await UIProbe.waitUntil { model.activity == nil && model.changes.sections.contains { $0.kind == .staged } })
            #expect(model.alert == nil, "\(model.alert?.message ?? "")")
            #expect(try await fixture.git("show", ":f.txt", in: url) == "A\nb\nc\nd\ne")
        }

        // MARK: - 图片

        private static func image(width: Int, height: Int, gray: CGFloat) -> DiffImageSide {
            let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            context.setFillColor(CGColor(gray: gray, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
            return DiffImageSide(image: DiffImage(context.makeImage()!), pixelWidth: width, pixelHeight: height, byteCount: width * 10)
        }

        @Test("图片画布：四种模式；差异图只算一次；滑动模式拖动改分割位置；只有一侧时退回并排单图")
        func imageCanvas() async throws {
            let pair = DiffImagePair(path: "a.png", old: Self.image(width: 100, height: 50, gray: 0.2),
                                     new: Self.image(width: 120, height: 60, gray: 0.8))
            let canvas = DiffImageCanvasView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
            let window = await UIProbe.mount(nsView: canvas, size: NSSize(width: 600, height: 400))
            defer { UIProbe.close(window) }
            var reported: [Double] = []
            canvas.onFractionChange = { reported.append($0) }

            canvas.set(pair: pair, mode: .twoUp, fraction: 0.5)
            let twoUp = canvas.twoUpRects()
            #expect(abs(twoUp.old.width / twoUp.new.width - 100.0 / 120.0) < 0.02, "两侧同一缩放：\(twoUp)")
            #expect(twoUp.old.maxX < twoUp.new.minX)

            canvas.set(pair: pair, mode: .difference, fraction: 0.5)
            canvas.display()
            canvas.display()
            #expect(canvas.differenceRenderCount == 1)
            let difference = try #require(canvas.differenceImage(pair: pair))
            #expect(difference.width == 120 && difference.height == 60)
            #expect(canvas.differenceRenderCount == 1)

            canvas.set(pair: pair, mode: .swipe, fraction: 0.5)
            let frame = canvas.overlayRects().frame
            UIProbe.drag(canvas, through: [NSPoint(x: frame.minX + frame.width * 0.25, y: frame.midY)])
            #expect(abs((reported.last ?? 0) - 0.25) < 0.02)
            #expect(abs(canvas.fraction - 0.25) < 0.02)
            // 不是滑动模式时拖动不改。
            canvas.set(pair: pair, mode: .onionSkin, fraction: 0.5)
            UIProbe.drag(canvas, through: [NSPoint(x: frame.minX + 5, y: frame.midY)])
            #expect(canvas.fraction == 0.5)

            let added = DiffImagePair(path: "n.png", old: nil, new: Self.image(width: 30, height: 30, gray: 0.5))
            canvas.set(pair: added, mode: .twoUp, fraction: 0.5)
            let single = canvas.twoUpRects()
            #expect(single.old.isEmpty)
            #expect(abs(single.new.midX - canvas.bounds.midX) < 1)
        }

        @Test("图片 diff 视图：两侧都在时工具栏有四种看法，选「差异」写进偏好；底部显示尺寸与大小变化")
        func imageToolbar() async throws {
            let fixture = try UIFixture()
            let preferences = DiffPreferences(defaults: fixture.defaults)
            let slot = DiffSlot(preferences: preferences)
            slot.show(.image(DiffImagePair(path: "a.png", old: Self.image(width: 100, height: 50, gray: 0.2),
                                           new: Self.image(width: 120, height: 60, gray: 0.8))))
            let window = await UIProbe.mount(DiffContentView(slot: slot, onForceLoad: {}).environment(\.diffPreferences, preferences),
                                             size: NSSize(width: 900, height: 600))
            defer { UIProbe.close(window) }
            let difference = try #require(await UIProbe.waitForNode(in: window) { $0.label == "差异" })
            #expect(difference.press())
            #expect(await UIProbe.waitUntil { preferences.imageMode == .difference })
            #expect(fixture.defaults.string(forKey: DefaultsKey.diffImageMode) == "difference")
            let labels = UIProbe.nodes(in: window).map(\.label)
            #expect(labels.contains { $0.contains("100 × 50") })
            #expect(labels.contains { $0.contains("120 × 60") })
            let root = try #require(window.contentView)
            let canvas = try #require(UIProbe.views(of: DiffImageCanvasView.self, in: root).first)
            #expect(await UIProbe.waitUntil { canvas.mode == .difference })
        }
    }
}
