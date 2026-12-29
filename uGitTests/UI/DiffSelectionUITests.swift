import AppKit
import GitKit
import Testing
@testable import uGit

extension UITests {
    /// diff 正文的行选择（M2 的 `IndexSet` 选区）：拖选、⌘ / shift 点击、点 hunk 头、⌘A、esc、⌘C、
    /// 行号栏转发，以及选区经操作栏 / 右键菜单走到 `git apply --cached`。
    ///
    /// 鼠标直接调视图的 `mouseDown` / `mouseDragged` / `mouseUp(with:)`（见 `UIProbe.drag`）；
    /// 剪贴板用每个用例独占的 `NSPasteboard(name:)`，用完 `releaseGlobally()`，不碰用户的剪贴板。
    @Suite("diff 选区")
    struct DiffSelectionBehavior {
        /// 两个 hunk、10 行：
        /// 0 `@@ -1,4 +1,4 @@` · 1 ` one` · 2 `-two` · 3 `+TWO` · 4 ` three` · 5 ` four`
        /// 6 `@@ -10,2 +10,3 @@` · 7 ` ten` · 8 `+ten-and-half` · 9 ` eleven`
        private static let diff = """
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

        /// 挂好 diff 视图的测试窗口；`changes` 记下每次选区回调（`DiffContainerView.onSelectionChange`）。
        @MainActor
        final class Harness {
            let window: UIProbe.Window
            let container: DiffContainerView
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("uGitTests.\(UUID().uuidString)"))
            private(set) var changes: [IndexSet] = []

            var document: DiffDocumentView { container.document }
            var selection: IndexSet { document.selection }

            init(diff: String = DiffSelectionBehavior.diff, size: NSSize = NSSize(width: 700, height: 400)) async throws {
                let file = try #require(try GitDiffParser.parse(diff).first)
                container = DiffContainerView(frame: NSRect(origin: .zero, size: size))
                window = await UIProbe.mount(nsView: container, size: size)
                container.setLayout(DiffLayout(file: file))
                container.document.pasteboard = pasteboard
                container.onSelectionChange = { [weak self] in self?.changes.append($0) }
            }

            func close() {
                pasteboard.releaseGlobally()
                UIProbe.close(window)
            }

            /// 正文里第 `row` 行的中点（正文坐标）。
            func point(row: Int, x: CGFloat = 80) -> NSPoint {
                let geometry = document.geometry
                return NSPoint(x: x, y: geometry.y(forRow: row) + geometry.lineHeight / 2)
            }

            /// 行号栏里第 `row` 行的中点（行号栏坐标：y = 文档 y − 剪辑视图偏移）。
            func gutterPoint(row: Int) -> NSPoint {
                let offset = container.scrollView.contentView.bounds.origin.y
                let geometry = document.geometry
                return NSPoint(x: container.gutter.bounds.midX, y: geometry.y(forRow: row) + geometry.lineHeight / 2 - offset)
            }

            func click(_ row: Int, _ modifiers: NSEvent.ModifierFlags = []) {
                UIProbe.drag(document, through: [point(row: row)], modifiers: modifiers)
            }

            func drag(_ rows: [Int], _ modifiers: NSEvent.ModifierFlags = []) {
                UIProbe.drag(document, through: rows.map { point(row: $0) }, modifiers: modifiers)
            }

            /// 主菜单里 action 为 `action` 的项（没有就是 nil）。
            static func mainMenuItem(_ action: Selector) -> NSMenuItem? {
                func items(_ menu: NSMenu?) -> [NSMenuItem] {
                    (menu?.items ?? []).flatMap { [$0] + items($0.submenu) }
                }
                return items(NSApp.mainMenu).first { $0.action == action }
            }

            /// 从第一响应者沿响应链派发（主菜单项没有固定 target 时 AppKit 走的就是这条链；
            /// 测试宿主不在前台、没有 key window，所以不经 `NSApp.sendAction(to: nil)`，见 `UIProbe` 注释）。
            @discardableResult
            func sendThroughResponderChain(_ action: Selector, from sender: Any? = nil) -> Bool {
                window.firstResponder?.tryToPerform(action, with: sender) ?? false
            }
        }

        // MARK: - 1 拖选

        @Test("拖选第 1→3 行：选区 1...3，正文成为第一响应者，回调带出同一选区")
        func dragSelectsRange() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            // 窗口变 key 时会把正文设成初始第一响应者，先拿掉，看按下是不是自己把焦点拿回来。
            harness.window.makeFirstResponder(nil)
            #expect(harness.window.firstResponder !== harness.document)

            harness.drag([1, 2, 3])

            #expect(harness.selection == IndexSet(integersIn: 1...3))
            #expect(harness.window.firstResponder === harness.document)
            #expect(harness.changes.last == IndexSet(integersIn: 1...3))
        }

        @Test("反向拖（3→1）与拖过头再拖回，选区都是锚点到当前行")
        func dragBackwards() async throws {
            let harness = try await Harness()
            defer { harness.close() }

            harness.drag([3, 2, 1])
            #expect(harness.selection == IndexSet(integersIn: 1...3))

            harness.drag([2, 5, 3])
            #expect(harness.selection == IndexSet(integersIn: 2...3))
        }

        // MARK: - 2 扩展选区

        @Test("单击选一行；点 hunk 头选中整块")
        func clickRowAndHunkHeader() async throws {
            let harness = try await Harness()
            defer { harness.close() }

            harness.click(2)
            #expect(harness.selection == IndexSet(integer: 2))

            harness.click(6)
            #expect(harness.selection == IndexSet(integersIn: 6...9))

            harness.click(0)
            #expect(harness.selection == IndexSet(integersIn: 0...5))
        }

        @Test("⌘ 点击增减单行；⌘ 点 hunk 头增减整块")
        func commandClickToggles() async throws {
            let harness = try await Harness()
            defer { harness.close() }

            harness.click(2)
            harness.click(8, .command)
            #expect(harness.selection == IndexSet([2, 8]))

            harness.click(2, .command)
            #expect(harness.selection == IndexSet(integer: 8))

            harness.click(0, .command)
            #expect(harness.selection == IndexSet(integersIn: 0...5).union(IndexSet(integer: 8)))

            harness.click(0, .command)
            #expect(harness.selection == IndexSet(integer: 8))
        }

        @Test("⌘ 拖动在已有选区上追加一段")
        func commandDragAppends() async throws {
            let harness = try await Harness()
            defer { harness.close() }

            harness.click(2)
            harness.drag([7, 8, 9], .command)
            #expect(harness.selection == IndexSet([2, 7, 8, 9]))
        }

        @Test("shift 点击从锚点扩展；⌘ 点出的选区上 shift 扩展保留原有行")
        func shiftClickExtends() async throws {
            let harness = try await Harness()
            defer { harness.close() }

            harness.click(1)
            harness.click(4, .shift)
            #expect(harness.selection == IndexSet(integersIn: 1...4))

            // 反方向扩展：锚点不变。
            harness.click(3)
            harness.click(1, .shift)
            #expect(harness.selection == IndexSet(integersIn: 1...3))

            harness.click(1)
            harness.click(7, .command)
            harness.click(9, .shift)
            #expect(harness.selection == IndexSet([1, 7, 8, 9]))
        }

        // MARK: - 3 全选 / 4 esc

        @Test("⌘A：主菜单「全选」项经响应链走到正文的 selectAll:，选中全部行")
        func selectAll() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            let item = try #require(Harness.mainMenuItem(#selector(NSResponder.selectAll(_:))), "主菜单里没有 selectAll: 项")
            #expect(item.keyEquivalent == "a")
            #expect(item.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == .command)

            harness.click(2)
            #expect(harness.sendThroughResponderChain(#selector(NSResponder.selectAll(_:)), from: item))
            #expect(harness.selection == IndexSet(integersIn: 0..<10))
            #expect(harness.changes.last == IndexSet(integersIn: 0..<10))

            // 全选后 shift 点击以第 0 行为锚点。
            harness.click(4, .shift)
            #expect(harness.selection == IndexSet(integersIn: 0...4))
        }

        @Test("esc：cancelOperation: 经响应链清空选区；外部 clearSelection 同样")
        func escapeClears() async throws {
            let harness = try await Harness()
            defer { harness.close() }

            harness.drag([1, 2, 3])
            #expect(harness.sendThroughResponderChain(#selector(NSResponder.cancelOperation(_:))))
            #expect(harness.selection.isEmpty)
            #expect(harness.changes.last == IndexSet())

            // 清空后锚点也没了：shift 点击只选这一行，不从旧锚点扩展。
            harness.click(5, .shift)
            #expect(harness.selection == IndexSet(integer: 5))

            harness.drag([1, 2, 3])
            harness.document.clearSelection()
            #expect(harness.selection.isEmpty)
        }

        // MARK: - 5 拷贝 / 6 菜单校验

        @Test("copy: 把选中行按原样（带 +/-/空格前缀，hunk 头保留）写进剪贴板")
        func copyWritesPatchText() async throws {
            let harness = try await Harness()
            defer { harness.close() }

            harness.drag([1, 2, 3])
            harness.document.copy(nil)
            #expect(harness.pasteboard.string(forType: .string) == " one\n-two\n+TWO\n")

            harness.click(6)
            harness.click(2, .command)
            harness.document.copy(nil)
            #expect(harness.pasteboard.string(forType: .string) == "-two\n@@ -10,2 +10,3 @@\n ten\n+ten-and-half\n eleven\n")
        }

        @Test("主菜单「拷贝」：没有固定 target，经响应链走到正文的 copy:")
        func mainMenuCopy() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            let copyItem = try #require(Harness.mainMenuItem(#selector(NSText.copy(_:))), "主菜单里没有 copy: 项")
            #expect(copyItem.keyEquivalent == "c")
            #expect(copyItem.keyEquivalentModifierMask.intersection(.deviceIndependentFlagsMask) == .command)
            #expect(copyItem.target == nil)

            harness.drag([2, 3])
            #expect(harness.sendThroughResponderChain(#selector(NSText.copy(_:)), from: copyItem))
            #expect(harness.pasteboard.string(forType: .string) == "-two\n+TWO\n")
        }

        @Test("validateMenuItem：无选区时 copy 禁用，有选区时可用；空选区直接 copy: 不碰剪贴板")
        func copyValidation() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            let item = NSMenuItem(title: "拷贝", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
            let other = NSMenuItem(title: "全选", action: #selector(NSResponder.selectAll(_:)), keyEquivalent: "a")

            #expect(!harness.document.validateMenuItem(item))
            #expect(harness.document.validateMenuItem(other))

            harness.click(3)
            #expect(harness.document.validateMenuItem(item))

            harness.document.cancelOperation(nil)
            #expect(!harness.document.validateMenuItem(item))
            // 空选区时直接调 copy: 不碰剪贴板。
            harness.pasteboard.clearContents()
            harness.pasteboard.setString("untouched", forType: .string)
            harness.document.copy(nil)
            #expect(harness.pasteboard.string(forType: .string) == "untouched")
        }

        // MARK: - 7 行号栏

        @Test("行号栏的按下 / 拖动转发给正文：选区按行号栏的行算，滚动后也对得上")
        func gutterForwards() async throws {
            // 120 行的单 hunk，窗口只够显示十几行，滚一段后再从行号栏拖。
            var diff = "diff --git a/g.txt b/g.txt\nindex 1111111..2222222 100644\n--- a/g.txt\n+++ b/g.txt\n@@ -0,0 +1,120 @@\n"
            for index in 1...120 { diff += "+line \(index)\n" }
            let harness = try await Harness(diff: diff, size: NSSize(width: 600, height: 300))
            defer { harness.close() }
            let gutter = harness.container.gutter

            UIProbe.drag(gutter, through: [harness.gutterPoint(row: 2), harness.gutterPoint(row: 4)])
            #expect(harness.selection == IndexSet(integersIn: 2...4))
            #expect(harness.window.firstResponder === harness.document)

            let clip = harness.container.scrollView.contentView
            clip.scroll(to: NSPoint(x: 0, y: harness.document.geometry.y(forRow: 50)))
            harness.container.scrollView.reflectScrolledClipView(clip)
            #expect(clip.bounds.origin.y > 0)
            UIProbe.drag(gutter, through: [harness.gutterPoint(row: 52), harness.gutterPoint(row: 53), harness.gutterPoint(row: 55)])
            #expect(harness.selection == IndexSet(integersIn: 52...55))
        }
    }

    /// 选区 → 按行暂存：真实临时仓库 + 真实的更改页（`ChangesView`），从视图选行，经操作栏按钮 /
    /// 右键菜单走到 `git apply --cached`。补丁生成与 `applyLines` 本身另有 model 层测试
    /// （`RepositoryWriteIntegrationTests`、GitKit 的补丁测试），这里只钉视图层到 model 的那一段。
    @Suite("diff 选区 → 按行暂存")
    struct DiffSelectionStaging {
        /// 一个已提交的 `f.txt`（a b c d e），工作区改成 A b c d E：未暂存区里一个文件、一个 hunk 里两对改动。
        private func open(_ fixture: UIFixture) async throws -> (RepositoryModel, URL) {
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["f.txt": "a\nb\nc\nd\ne\n"], message: "init", in: url)
            try "A\nb\nc\nd\nE\n".write(to: url.appendingPathComponent("f.txt"), atomically: true, encoding: .utf8)

            let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
            await model.start()
            let loaded = await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .unstaged } }
            try #require(loaded, "未暂存区没加载出来：\(model.errorMessage ?? "-")")
            let item = try #require(model.changes.sections.first { $0.kind == .unstaged }?.items.first)
            model.changes.select(item, repository: model.root, client: model.client)
            return (model, url)
        }

        /// 等更改页里挂上自绘 diff 视图并装好版式。
        private func diffView(in window: NSWindow) async throws -> DiffContainerView {
            let content = try #require(window.contentView)
            var found: DiffContainerView?
            await UIProbe.waitUntil {
                found = UIProbe.views(of: DiffContainerView.self, in: content).first { $0.document.layout != nil }
                return found != nil
            }
            return try #require(found, "更改页没挂出 diff 视图")
        }

        /// 版式里文本为 `text` 的改动行的下标。
        private func row(_ text: String, kind: DiffLayout.RowKind, in view: DiffContainerView) throws -> Int {
            let layout = try #require(view.document.layout)
            return try #require(layout.rows.indices.first { layout.rows[$0].kind == kind && layout.text(at: $0) == text },
                                "diff 里没有 \(kind) 行 \(text)")
        }

        private func point(_ row: Int, in view: DiffContainerView) -> NSPoint {
            let geometry = view.document.geometry
            return NSPoint(x: 80, y: geometry.y(forRow: row) + geometry.lineHeight / 2)
        }

        /// 索引里的 `f.txt`。
        private func indexContents(_ fixture: UIFixture, _ url: URL) async throws -> String {
            try await fixture.git("show", ":f.txt", in: url)
        }

        @Test("拖选 a→A 一对，按操作栏「暂存所选」：只有这一对进了索引")
        func stageFromActionBar() async throws {
            let fixture = try UIFixture()
            let (model, url) = try await open(fixture)
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1200, height: 800))
            defer { model.stop(); UIProbe.close(window) }
            let view = try await diffView(in: window)

            let removed = try row("a", kind: .removed, in: view)
            let added = try row("A", kind: .added, in: view)
            UIProbe.drag(view.document, through: [point(removed, in: view), point(added, in: view)])
            #expect(view.document.selection == IndexSet(integersIn: removed...added))
            // 视图选区同步到更改页的 DiffSelection（操作栏据此出现按钮）。
            #expect(model.changes.diffSelection.rows == view.document.selection)

            let stage = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "暂存所选" },
                                     "操作栏没出现「暂存所选」")
            #expect(UIProbe.nodes(in: window).contains { $0.label == "已选 2 行改动" })
            #expect(stage.press())

            #expect(await UIProbe.waitUntil { model.activity == nil && model.changes.sections.contains { $0.kind == .staged } })
            #expect(model.alert == nil, "\(model.alert?.title ?? "") \(model.alert?.message ?? "")")
            #expect(try await indexContents(fixture, url) == "A\nb\nc\nd\ne")
            // 操作完成后选区清空（DiffSelection 清空 → 视图跟着清）。
            #expect(await UIProbe.waitUntil { model.changes.diffSelection.rows.isEmpty })
        }

        @Test("右键 e→E 那一对，菜单「暂存选中的 2 行」：只有这一对进了索引")
        func stageFromContextMenu() async throws {
            let fixture = try UIFixture()
            let (model, url) = try await open(fixture)
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1200, height: 800))
            defer { model.stop(); UIProbe.close(window) }
            let view = try await diffView(in: window)

            let removed = try row("e", kind: .removed, in: view)
            let added = try row("E", kind: .added, in: view)
            UIProbe.drag(view.document, through: [point(removed, in: view), point(added, in: view)])

            // 右键点在选区里：保留选区，菜单按选区给出条数。
            let rightClick = UIProbe.mouseEvent(.rightMouseDown, at: view.document.convert(point(added, in: view), to: nil), in: window)
            let menu = try #require(view.document.menu(for: rightClick))
            #expect(view.document.selection == IndexSet(integersIn: removed...added))
            let stage = try #require(menu.items.first { $0.title == "暂存选中的 2 行" }, "右键菜单：\(menu.items.map(\.title))")
            #expect(stage.isEnabled)
            #expect(menu.items.contains { $0.title == "丢弃选中的 2 行…" })
            #expect(!menu.items.contains { $0.title.hasPrefix("取消暂存") })
            let copy = try #require(menu.items.first { $0.action == #selector(NSText.copy(_:)) })
            #expect(copy.target === view.document)
            #expect(NSApp.sendAction(try #require(stage.action), to: stage.target, from: stage))

            #expect(await UIProbe.waitUntil { model.activity == nil && model.changes.sections.contains { $0.kind == .staged } })
            #expect(model.alert == nil, "\(model.alert?.title ?? "") \(model.alert?.message ?? "")")
            #expect(try await indexContents(fixture, url) == "a\nb\nc\nd\nE")
        }

        @Test("右键点在选区外：先改选那一行再出菜单")
        func contextMenuOutsideSelectionReselects() async throws {
            let fixture = try UIFixture()
            let (model, _) = try await open(fixture)
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1200, height: 800))
            defer { model.stop(); UIProbe.close(window) }
            let view = try await diffView(in: window)

            let firstRemoved = try row("a", kind: .removed, in: view)
            let lastAdded = try row("E", kind: .added, in: view)
            UIProbe.drag(view.document, through: [point(firstRemoved, in: view)])
            let rightClick = UIProbe.mouseEvent(.rightMouseDown, at: view.document.convert(point(lastAdded, in: view), to: nil), in: window)
            let menu = try #require(view.document.menu(for: rightClick))
            #expect(view.document.selection == IndexSet(integer: lastAdded))
            #expect(menu.items.contains { $0.title == "暂存选中的 1 行" })
        }
    }
}
