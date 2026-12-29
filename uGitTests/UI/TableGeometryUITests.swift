import AppKit
import GitKit
import SwiftUI
import Testing
import UAppKitBridge
@testable import uGit

extension UITests {
    /// 历史 / 图谱的 AppKit 表格「画在哪」与「点 / 拖落在哪」是否一致（用户报告：部分提交行点不动、表格内拖动重排时
    /// 拖影偏离光标约一行半，疑似出现在改分辨率之后）。两条的根因都与窗口尺寸、分辨率无关：
    ///
    /// 1. **点不动**：`HostedCommitTable` 的 CI 浮层锚点曾经放在表格的 overlay 里，`.anchoredPanel` 往背景里放的锚点
    ///    NSView 照常接事件，大小是「表格左上角 → 上次悬停的 CI 图标右下角」，悬停结束也不复位。鼠标划过某行的 CI 图标
    ///    之后，这一整块按下去都落在空视图上（`statusPanelAnchorDoesNotBlockRows`，修复前红）。
    /// 2. **拖影偏移**：gap 风格的落点反馈在 macOS 27.2 上往上拖时行不跟着让位（朴素 NSTableView 同样如此），画面上
    ///    原空位与新空隙并存，拖影被吸到离光标一行多的地方。改成插入线后行不挪位（`rowsStayPutWhileReordering`）。
    ///
    /// 另外钉着：窗口尺寸不变时的九种变化之后表格仍与画面对齐（`tablesStayAlignedWithoutWindowResize`）；表格的内边距
    /// 归表格自己、不归 AppKit（上一轮的修复）；`GeometryDiagnostics` 的日志内容。
    ///
    /// 进程内验证不到的两条留给真机上的诊断日志：AppKit 窗口 frame 与 WindowServer 失步（`wsDelta`）、真实拖拽会话里
    /// 拖放位置与鼠标位置对不上（`drop` 行的 `screenDelta`）。见 `docs/native-swift-plan.md` §0「界面打磨第三轮」。
    @Suite("表格坐标与屏幕变化")
    struct TableGeometry {
        /// 表格的滚动视图不留内边距（末行下的留白由表格自己的高度给，见 `CommitTable.bottomPadding`）。
        static let expectedInsets = NSEdgeInsets()

        /// 同主窗口的窗口样式：全尺寸内容 + 透明标题栏 + 隐藏标题（屏内透明档：要有屏幕才有换屏 / backing 语义）。
        static func makeMainStyleWindow(size: NSSize) -> UIProbe.Window {
            let window = UIProbe.makeWindow(size: size,
                                            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                            placement: .transparentOnScreen)
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            return window
        }

        @MainActor
        final class Harness {
            let fixture: UIFixture
            let model: WindowModel
            let window: UIProbe.Window
            let content: NSView

            /// `assistant`：给窗口配上助手（内存里的 AI 配置，不发请求），好开合右侧助手面板。
            init(commits: Int = 60, assistant: Bool = false) async throws {
                fixture = try UIFixture()
                let url = try await fixture.makeRepository("geometry")
                for index in 0..<commits {
                    try await fixture.commit(["f.txt": "\(index)\n"], message: "commit \(index)", in: url)
                }
                if assistant {
                    let environment = fixture.environment
                    let hub = AgentHub(ai: AIServices.inMemory(defaults: fixture.defaults),
                                       access: RepositoryAccess(defaults: fixture.defaults),
                                       reviews: ReviewCenter(client: { environment.client }), hosting: nil,
                                       chats: AgentHub.makeChatContainer(inMemory: true))
                    let model = WindowModel(library: fixture.library, environment: fixture.environment,
                                            credentials: fixture.credentials, hub: hub)
                    model.defaults = fixture.defaults
                    self.model = model
                } else {
                    model = fixture.makeWindowModel()
                }
                model.open(path: url.path)
                let repository = try #require(model.repository)
                #expect(await UIProbe.waitUntil { repository.status != nil })

                // 同 App 的 WindowRoot：根视图挂 WindowChromeConfigurator 与标题栏拖动区。
                window = TableGeometry.makeMainStyleWindow(size: NSSize(width: 1240, height: 780))
                let root = MainWindowView(window: model)
                    .background(WindowChromeConfigurator())
                    .modifier(TitlebarDragRegion())
                    .environment(HostingServices.live(isRunningTests: true))
                    // 栏宽（`@AppStorage`）读写夹具私有的偏好域，不碰用户的。
                    .defaultAppStorage(fixture.defaults)
                window.contentView = NSHostingView(rootView: root)
                window.makeKeyAndOrderFront(nil)
                content = try #require(window.contentView)
                await UIProbe.settle(300)
            }

            /// 制造一次停在冲突上的合并（卡片顶部出现「正在合并」状态条）。当前分支多一个提交。
            func startConflictingMerge() async throws {
                let repository = try #require(model.repository)
                let url = repository.root
                try await fixture.git("checkout", "--quiet", "-b", "side", in: url)
                try await fixture.commit(["f.txt": "side\n"], message: "side change", in: url)
                try await fixture.git("checkout", "--quiet", "main", in: url)
                try await fixture.commit(["f.txt": "main\n"], message: "main change", in: url)
                _ = try? await fixture.git("merge", "side", in: url)
                repository.refreshNow()
                #expect(await UIProbe.waitUntil { repository.operationState != nil })
            }

            func abortMerge() async throws {
                let repository = try #require(model.repository)
                try await fixture.git("merge", "--abort", in: repository.root)
                repository.refreshNow()
                #expect(await UIProbe.waitUntil { repository.operationState == nil })
            }

            /// 切到某页，等它的表格出满 `rows` 行。
            func table<T: NSTableView>(_ type: T.Type, section: WorkspaceSection, rows: Int) async throws -> T {
                model.selectSection(section)
                let content = content
                func visible() -> T? { UIProbe.views(of: T.self, in: content).first { !$0.isHiddenOrHasHiddenAncestor } }
                #expect(await UIProbe.waitUntil { visible()?.numberOfRows == rows })
                await UIProbe.settle(200)
                return try #require(visible())
            }

            /// 屏幕参数变化：发屏幕参数 / backing / 换屏通知，系统挪动并缩放窗口，再进出一次全屏
            /// （AppKit 在改尺寸、全屏时重算自动内边距）。
            func changeScreenGeometry() async {
                let center = NotificationCenter.default
                center.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
                center.post(name: NSWindow.didChangeBackingPropertiesNotification, object: window)
                center.post(name: NSWindow.didChangeScreenNotification, object: window)
                window.setFrame(NSRect(x: window.frame.minX + 20, y: window.frame.minY + 10, width: 1180, height: 700), display: true)
                await UIProbe.settle(300)
                window.toggleFullScreen(nil)
                await UIProbe.waitUntil(timeout: .seconds(5)) { self.window.styleMask.contains(.fullScreen) }
                await UIProbe.settle(800)
                window.toggleFullScreen(nil)
                await UIProbe.waitUntil(timeout: .seconds(5)) { !self.window.styleMask.contains(.fullScreen) }
                await UIProbe.settle(800)
            }

            func close() {
                model.closeRepository()
                UIProbe.close(window)
            }
        }

        /// 首行顶边离可视区顶边多远（窗口坐标，正数 = 内容被往下推了）。表格未滚动时应为 0。
        static func firstRowGap(_ table: NSTableView) -> CGFloat {
            let scroll = table.enclosingScrollView!
            let scrollTop = scroll.convert(scroll.bounds, to: nil).maxY
            let rowTop = table.convert(table.rect(ofRow: 0), to: nil).maxY
            return (scrollTop - rowTop).rounded()
        }

        /// 每个可见行在三个水平位置做窗口级命中测试，返回没落到表格上的点。
        static func hitMisses(_ table: NSTableView, in window: NSWindow) -> [String] {
            guard let content = window.contentView else { return ["无内容视图"] }
            var misses: [String] = []
            let rows = table.rows(in: table.visibleRect)
            for row in rows.location..<(rows.location + rows.length) {
                let rect = table.rect(ofRow: row).intersection(table.visibleRect)
                guard rect.height > 4 else { continue }
                for fraction in [0.1, 0.5, 0.9] {
                    let point = table.convert(NSPoint(x: rect.minX + rect.width * fraction, y: rect.midY), to: nil)
                    let hit = content.hitTest(content.superview?.convert(point, from: nil) ?? point)
                    if !(hit.map { $0 === table || $0.isDescendant(of: table) } ?? false) {
                        misses.append("第 \(row) 行 x=\(fraction) → \(hit.map { String(describing: type(of: $0)) } ?? "nil")")
                    } else if let hit, hit !== table, table.row(for: hit) != row {
                        // 画在这个位置的行视图不是 `row(at:)` 算出来的那一行：画面与表格坐标错位。
                        misses.append("第 \(row) 行 x=\(fraction) → 落在第 \(table.row(for: hit)) 行的视图上")
                    }
                }
            }
            return misses
        }

        /// 滚到半行处（顶、底各压着半行）和滚到底，每个可见行都点得到；滚到底时末行下面留着 `bottomPadding`。
        static func expectRowsClickableWhileScrolled(_ table: NSTableView, padding: CGFloat, in window: NSWindow, _ label: String) async {
            guard let scroll = table.enclosingScrollView else { return }
            scroll.contentView.scroll(to: NSPoint(x: 0, y: table.rowHeight * 3.5))
            scroll.reflectScrolledClipView(scroll.contentView)
            await UIProbe.settle(100)
            let middle = hitMisses(table, in: window)
            #expect(middle.isEmpty, "\(label)（滚到中间）：\(middle)")

            table.scrollRowToVisible(table.numberOfRows - 1)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: table.frame.height - scroll.contentView.bounds.height))
            scroll.reflectScrolledClipView(scroll.contentView)
            await UIProbe.settle(100)
            let bottom = hitMisses(table, in: window)
            #expect(bottom.isEmpty, "\(label)（滚到底）：\(bottom)")
            let lastBottom = table.convert(table.rect(ofRow: table.numberOfRows - 1), to: nil).minY
            let visibleBottom = scroll.convert(scroll.bounds, to: nil).minY
            #expect((lastBottom - visibleBottom).rounded() == padding, "\(label)：末行下留白 \(lastBottom - visibleBottom)")

            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            await UIProbe.settle(100)
        }

        static func expectPinned(_ table: NSTableView, _ label: String) {
            let scroll = table.enclosingScrollView!
            #expect(!scroll.automaticallyAdjustsContentInsets, "\(label)：内边距仍由 AppKit 按窗口自动计算")
            #expect(NSEdgeInsetsEqual(scroll.contentInsets, expectedInsets), "\(label)：内边距 \(scroll.contentInsets)")
        }

        @Test("表格顶边落进标题栏区域：AppKit 不再按窗口铬改内边距，首行贴着顶边、每行都点得到")
        func tableUnderTitlebar() async throws {
            // 主窗口同款铬，表格贴顶铺满：顶边就在 AppKit 认为的标题栏区域里（换屏 / 改分辨率后窗口铬变化时，
            // 真实布局里的表格同样可能落进这块）。
            let window = Self.makeMainStyleWindow(size: NSSize(width: 420, height: 600))
            let list = CommitList(commits: CommitFactory.commits(40), generation: 1)
            let view = CommitTableView(list: list, selectedSHA: nil, onSelect: { _ in }, onNeedMore: {}).ignoresSafeArea()
            window.contentView = NSHostingView(rootView: view)
            window.makeKeyAndOrderFront(nil)
            defer { UIProbe.close(window) }
            await UIProbe.settle(300)
            let content = try #require(window.contentView)
            let table = try #require(UIProbe.views(of: CommitTable.self, in: content).first)
            let scroll = try #require(table.enclosingScrollView)
            #expect(scroll.convert(scroll.bounds, to: nil).maxY > window.contentLayoutRect.maxY, "场景无效：表格顶边不在标题栏区域里")

            Self.expectPinned(table, "贴顶表格")
            #expect(Self.firstRowGap(table) == 0, "首行被 AppKit 往下推了 \(Self.firstRowGap(table))pt")
            window.setFrame(NSRect(origin: window.frame.origin, size: NSSize(width: 400, height: 560)), display: true)
            NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            await UIProbe.settle(300)
            Self.expectPinned(table, "贴顶表格（改尺寸后）")
            #expect(Self.firstRowGap(table) == 0, "改尺寸后首行被往下推了 \(Self.firstRowGap(table))pt")
            let misses = Self.hitMisses(table, in: window)
            #expect(misses.isEmpty, "\(misses)")
            await Self.expectRowsClickableWhileScrolled(table, padding: CommitTable.bottomPadding, in: window, "贴顶表格")
        }

        @Test("主窗口历史 / 图谱：屏幕参数变化、窗口被挪动缩放、进出全屏后，内边距仍是自己的，首行贴着顶边，每行都点得到")
        func mainWindowTablesSurviveScreenChange() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            let history = try await harness.table(CommitTable.self, section: .history, rows: 60)
            let graph = try await harness.table(GraphTable.self, section: .graph, rows: 60)
            _ = try await harness.table(CommitTable.self, section: .history, rows: 60)
            Self.expectPinned(history, "历史（变化前）")
            #expect(Self.firstRowGap(history) == 0)
            #expect(Self.hitMisses(history, in: harness.window).isEmpty)

            await harness.changeScreenGeometry()
            Self.expectPinned(history, "历史（变化后）")
            #expect(Self.firstRowGap(history) == 0, "历史首行被往下推了 \(Self.firstRowGap(history))pt")
            let historyMisses = Self.hitMisses(history, in: harness.window)
            #expect(historyMisses.isEmpty, "历史：\(historyMisses)")
            await Self.expectRowsClickableWhileScrolled(history, padding: CommitTable.bottomPadding, in: harness.window, "历史")

            _ = try await harness.table(GraphTable.self, section: .graph, rows: 60)
            Self.expectPinned(graph, "图谱（变化后）")
            #expect(Self.firstRowGap(graph) == 0, "图谱首行被往下推了 \(Self.firstRowGap(graph))pt")
            let graphMisses = Self.hitMisses(graph, in: harness.window)
            #expect(graphMisses.isEmpty, "图谱：\(graphMisses)")
            await Self.expectRowsClickableWhileScrolled(graph, padding: GraphTable.bottomPadding, in: harness.window, "图谱")
        }

        /// 画出来的位置（layer）与 AppKit 认为的位置（frame）对不上的视图：滚动视图、clip view、表格、每个可见行。
        static func layerMismatches(_ table: NSTableView, in window: NSWindow) -> [String] {
            guard let content = window.contentView, let scroll = table.enclosingScrollView else { return ["无内容视图"] }
            var result: [String] = []
            func check(_ view: NSView, _ name: String) {
                guard let delta = GeometryDiagnostics.layerDelta(of: view, in: content) else {
                    result.append("\(name) 没有 layer")
                    return
                }
                if abs(delta.x) > 0.5 || abs(delta.y) > 0.5 { result.append("\(name) 的 layer 偏了 \(delta)") }
            }
            check(scroll, "滚动视图")
            check(scroll.contentView, "clip view")
            check(table, "表格")
            let rows = table.rows(in: table.visibleRect)
            for row in rows.location..<(rows.location + rows.length) {
                guard let view = table.rowView(atRow: row, makeIfNecessary: false) else { continue }
                check(view, "第 \(row) 行")
                if view.frame != table.rect(ofRow: row) {
                    result.append("第 \(row) 行的视图在 \(view.frame)，表格算的是 \(table.rect(ofRow: row))")
                }
                if view.isHidden { result.append("第 \(row) 行的视图被藏起来了") }
            }
            return result
        }

        /// 滚动视图顶边离窗口内容顶边多远（窗口坐标）。
        static func topInset(_ table: NSTableView, in window: NSWindow) -> CGFloat {
            guard let content = window.contentView, let scroll = table.enclosingScrollView else { return -1 }
            return (content.convert(content.bounds, to: nil).maxY - scroll.convert(scroll.bounds, to: nil).maxY).rounded()
        }

        /// 「画出来的位置」与「`row(at:)` / 窗口级命中测试」一致：
        /// 1. 每个可见行在三个水平位置的窗口级命中都落在这一行自己的视图上；
        /// 2. 滚动视图、clip view、表格、行视图的 layer 位置与 frame 一致，行视图就在 `rect(ofRow:)` 上；
        /// 3. clip view 铺满滚动视图；
        /// 4. 给了 `top` 时，滚动视图顶边就在 SwiftUI 布局该放的地方（标题栏 + 状态条 + 列表标题之下）。
        static func expectAligned(_ table: NSTableView, in window: NSWindow, top: CGFloat? = nil, _ label: String) {
            let misses = hitMisses(table, in: window)
            #expect(misses.isEmpty, "\(label)：\(misses)")
            let layers = layerMismatches(table, in: window)
            #expect(layers.isEmpty, "\(label)：\(layers)")
            if let scroll = table.enclosingScrollView {
                #expect(scroll.contentView.frame == scroll.bounds, "\(label)：clip view \(scroll.contentView.frame) 没铺满滚动视图 \(scroll.bounds)")
                #expect(scroll.frame.height > table.rowHeight * 4, "\(label)：滚动视图只有 \(scroll.frame.height) 高")
            }
            if let top {
                #expect(topInset(table, in: window) == top, "\(label)：表格顶边离窗口顶 \(topInset(table, in: window))，应为 \(top)")
            }
        }

        /// 历史页表格顶边：自绘标题栏 + 「历史」列表标题（40pt）。
        static let historyTop = TitleBar.height + 40

        @Test("窗口尺寸不变：首次布局、切页、选中提交、滚动、拖分栏、开合助手面板、状态条出没、行数变化、切仓库之后，表格都与画面对齐")
        func tablesStayAlignedWithoutWindowResize() async throws {
            let harness = try await Harness(assistant: true)
            defer { harness.close() }
            let window = harness.window
            let frame = window.frame

            // 1. 启动后首次布局。
            var history = try await harness.table(CommitTable.self, section: .history, rows: 60)
            Self.expectAligned(history, in: window, top: Self.historyTop, "首次布局")

            // 2. 切页：更改 → 历史 → 图谱 → 历史（保活的页只是藏起来再露出来）。
            harness.model.selectSection(.changes)
            await UIProbe.settle(300)
            history = try await harness.table(CommitTable.self, section: .history, rows: 60)
            Self.expectAligned(history, in: window, top: Self.historyTop, "更改 → 历史")
            let graph = try await harness.table(GraphTable.self, section: .graph, rows: 60)
            Self.expectAligned(graph, in: window, "历史 → 图谱")
            history = try await harness.table(CommitTable.self, section: .history, rows: 60)
            Self.expectAligned(history, in: window, top: Self.historyTop, "图谱 → 历史")

            // 3. 选中提交，等详情栏加载完。
            let repository = try #require(harness.model.repository)
            let sha = repository.history.commits[5].sha
            repository.history.select(sha: sha, repository: repository.root, client: repository.client)
            #expect(await UIProbe.waitUntil { repository.history.detail?.commit.sha == sha })
            await UIProbe.settle(300)
            Self.expectAligned(history, in: window, top: Self.historyTop, "选中提交、详情加载后")

            // 4. 滚动（停在半行处）再滚回来。
            let scroll = try #require(history.enclosingScrollView)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: history.rowHeight * 7.5))
            scroll.reflectScrolledClipView(scroll.contentView)
            await UIProbe.settle(200)
            Self.expectAligned(history, in: window, top: Self.historyTop, "滚动后")
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
            await UIProbe.settle(200)
            Self.expectAligned(history, in: window, top: Self.historyTop, "滚回顶部")

            // 5. 拖分栏：列表栏变宽、变窄（窗口不变）。
            for width in [480.0, 260.0] {
                harness.fixture.defaults.set(width, forKey: DefaultsKey.paneWidthHistoryList)
                #expect(await UIProbe.waitUntil { abs(scroll.frame.width - width) < 1 }, "列表栏没有变成 \(width)，现在 \(scroll.frame.width)")
                await UIProbe.settle(200)
                Self.expectAligned(history, in: window, top: Self.historyTop, "列表栏拖到 \(Int(width))")
            }

            // 6. 右侧助手面板开合（卡片里的内容整体变窄再变回来）。
            let assistant = try #require(harness.model.assistant)
            assistant.isPresented = true
            await UIProbe.settle(400)
            Self.expectAligned(history, in: window, top: Self.historyTop, "助手面板打开")
            assistant.isPresented = false
            await UIProbe.settle(400)
            Self.expectAligned(history, in: window, top: Self.historyTop, "助手面板收起")

            // 7. 「进行中」状态条出现 / 消失：表格上方的内容高了 41pt（40 + 分隔线）又矮回去。
            try await harness.startConflictingMerge()
            history = try await harness.table(CommitTable.self, section: .history, rows: 61)
            Self.expectAligned(history, in: window, top: Self.historyTop + 41, "状态条出现")
            try await harness.abortMerge()
            await UIProbe.settle(400)
            Self.expectAligned(history, in: window, top: Self.historyTop, "状态条消失")

            // 8. 列表数据刷新：多了一个提交。
            try await harness.fixture.commit(["g.txt": "new\n"], message: "one more", in: repository.root)
            repository.refreshNow()
            history = try await harness.table(CommitTable.self, section: .history, rows: 62)
            Self.expectAligned(history, in: window, top: Self.historyTop, "行数变化")

            // 9. 同一个窗口切到另一个仓库（行数少于一屏）。
            let other = try await harness.fixture.makeRepository("other")
            for index in 0..<9 {
                try await harness.fixture.commit(["o.txt": "\(index)\n"], message: "other \(index)", in: other)
            }
            harness.model.open(path: other.path)
            #expect(await UIProbe.waitUntil { harness.model.repository?.root.lastPathComponent == "other" })
            history = try await harness.table(CommitTable.self, section: .history, rows: 9)
            Self.expectAligned(history, in: window, top: Self.historyTop, "切换仓库")

            #expect(window.frame == frame, "场景无效：窗口尺寸变了")
        }

        @Test("拖动重排时行不挪位：从第 3 行拖起，上下各走一遍，没有行被藏起来或叠在一起，提议的插入点跟着光标")
        func rowsStayPutWhileReordering() async throws {
            let harness = try await Harness(commits: 20)
            defer { harness.close() }
            let table = try await harness.table(CommitTable.self, section: .history, rows: 20)
            let coordinator = try #require(table.delegate as? CommitTableView.Coordinator)
            let repository = try #require(harness.model.repository)
            let source = 3
            let dragged = repository.history.commits[source]
            CommitDragSession.shared.begin([dragged], repository: repository.root)
            defer { CommitDragSession.shared.end() }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("uGitTests.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(dragged.sha, forType: CommitDragSession.pasteboardType)
            pasteboard.writeObjects([item])

            // 真实的表内拖拽会话起拖时 AppKit 会调这个私有方法（gap 风格下它把被拖的行从布局里拿掉）。
            // 进程内起不了真会话（拖拽循环要等真的松开鼠标），这里补调它，尽量贴近真实的起拖状态；系统改了名就跳过。
            let selector = Selector(("_beginGapFeedbackDragIfNeededForRows:startRow:"))
            if let method = class_getInstanceMethod(NSTableView.self, selector) {
                typealias Begin = @convention(c) (AnyObject, Selector, NSIndexSet, Int) -> Void
                unsafeBitCast(method_getImplementation(method), to: Begin.self)(table, selector, NSIndexSet(index: source), source)
                await UIProbe.settle(300)
            }
            #expect(Self.layerMismatches(table, in: harness.window).isEmpty, "起拖后：\(Self.layerMismatches(table, in: harness.window))")

            var wrong: [String] = []
            var entered = false
            var lastAccepted: Int?
            // 以被拖行顶边为 0：先往下走到第 6 行，再往上走到第 0 行，最后回到原位。
            let offsets: [CGFloat] = [23, 40, 60, 80, 100, 130, 150, 100, 60, 23, 0, -10, -23, -30, -50, -70, -100, -130, -60, -20, 10, 23]
            for offset in offsets {
                let y = CGFloat(source) * table.rowHeight + offset
                let point = table.convert(NSPoint(x: 120, y: y), to: nil)
                let info = LocatedDraggingInfo(location: point, window: harness.window, source: table, pasteboard: pasteboard)
                coordinator.proposedDrops = []
                if !entered {
                    _ = table.draggingEntered(info)
                    entered = true
                }
                let operation = table.draggingUpdated(info)
                await UIProbe.settle(120)
                let layout = Self.layerMismatches(table, in: harness.window)
                if !layout.isEmpty { wrong.append("y=\(Int(y))：\(layout)") }
                // AppKit 的规则：行的上 / 下四分之一直接提议插在上 / 下沿，中段先提议「落在行上」，被拒后改提上沿或下沿；
                // 首选落点没变就不再来问。所以判据是：被接受的插入点总是光标所在行的上沿或下沿（离光标不超过一行）；
                // 被拒只发生在紧挨原位的行上（放回原位 = 插在第 3、4 行上方，不算重排）。
                let cursorRow = Int((y / table.rowHeight).rounded(.down))
                let edges = [cursorRow, cursorRow + 1]
                if operation == .move {
                    if let accepted = coordinator.proposedDrops.last(where: { $0.operation == .above }) {
                        lastAccepted = accepted.row
                    }
                    if let lastAccepted, !edges.contains(lastAccepted) {
                        wrong.append("y=\(Int(y))：插在第 \(lastAccepted) 行上方，光标却在第 \(cursorRow) 行")
                    }
                    if let lastAccepted, lastAccepted == source || lastAccepted == source + 1 {
                        wrong.append("y=\(Int(y))：放回原位（第 \(lastAccepted) 行上方）却被接受")
                    }
                } else {
                    lastAccepted = nil
                    if !edges.contains(source) && !edges.contains(source + 1) {
                        wrong.append("y=\(Int(y))：光标在第 \(cursorRow) 行，离原位不挨着，却没有可放的位置（结果 \(operation.rawValue)）")
                    }
                }
            }
            table.draggingExited(LocatedDraggingInfo(location: .zero, window: harness.window, source: table, pasteboard: pasteboard))
            await UIProbe.settle(200)
            #expect(wrong.isEmpty, "\(wrong)")
            #expect(Self.hitMisses(table, in: harness.window).isEmpty)
        }

        /// 收日志行的盒子（闭包里攒）。
        @MainActor
        final class LogBox {
            var lines: [String] = []
            func last(_ event: String) -> String? { lines.last { $0.hasPrefix(event + " ") } }
        }

        @Test("坐标诊断：默认关、不建探针；开着时记下表格几何、按下的命中链、落点提议，以及切页 / 滚动 / 布局变化")
        func geometryDiagnosticsLog() async throws {
            #expect(!GeometryDiagnostics.isEnabled, "测试宿主里诊断应当默认关着")
            do {
                let coordinator = CommitTableView.Coordinator()
                _ = CommitTableView.makeScrollView(coordinator: coordinator)
                #expect(coordinator.geometryProbe == nil, "诊断关着时不该建探针")
            }

            let box = LogBox()
            GeometryDiagnostics.overrideEnabled = true
            GeometryDiagnostics.sink = { box.lines.append($0) }
            defer {
                GeometryDiagnostics.overrideEnabled = nil
                GeometryDiagnostics.sink = nil
            }
            let harness = try await Harness()
            defer { harness.close() }
            let table = try await harness.table(CommitTable.self, section: .history, rows: 60)
            let coordinator = try #require(table.delegate as? CommitTableView.Coordinator)
            #expect(coordinator.geometryProbe != nil)
            await UIProbe.settle(300)

            // 表格几何：画的位置与 frame 一致、AppKit 的窗口位置与 WindowServer 一致。
            let snapshot = try #require(coordinator.geometryProbe?.snapshot())
            #expect(snapshot.contains("table=history"))
            #expect(snapshot.contains("layerDelta=(0,0)"), "\(snapshot)")
            #expect(snapshot.contains("tableLayerDelta=(0,0)"), "\(snapshot)")
            #expect(snapshot.contains("rows=60"))
            #expect(snapshot.contains("insets=(0,0,0,0) autoInsets=false"), "\(snapshot)")
            if !snapshot.contains("wsFrame=unknown") {
                #expect(snapshot.contains("wsDelta=(0,0)"), "\(snapshot)")
            }
            #expect(box.last("attach")?.contains("table=history") == true, "\(box.lines.map { $0.prefix(40) })")
            #expect(box.last("reload") != nil)

            // 按下：命中链从行里的视图一路到表格，落点算出的行就是按的那一行。
            let rowCenter = table.convert(NSPoint(x: 120, y: table.rect(ofRow: 2).midY), to: nil)
            GeometryDiagnostics.logMouseDown(UIProbe.mouseEvent(.leftMouseDown, at: rowCenter, in: harness.window))
            let down = try #require(box.last("mouseDown"))
            #expect(down.contains("hit=CommitCellView<CommitRowView<CommitTable<"), "\(down)")
            #expect(down.contains("[history hidden=false inScroll=true"), "\(down)")
            #expect(down.contains("row=2 hitOnTable=true"), "\(down)")

            // 落点提议：行号、方式、结果、拖放位置算出的行。
            let repository = try #require(harness.model.repository)
            CommitDragSession.shared.begin([repository.history.commits[40]], repository: repository.root)
            defer { CommitDragSession.shared.end() }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("uGitTests.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            let info = LocatedDraggingInfo(location: rowCenter, window: harness.window, source: table, pasteboard: pasteboard)
            _ = coordinator.tableView(table, validateDrop: info, proposedRow: 2, proposedDropOperation: .above)
            let drop = try #require(box.last("drop"))
            #expect(drop.contains("proposed=2^above result=\(NSDragOperation.move.rawValue)"), "\(drop)")
            #expect(drop.contains("rowAtPoint=2"), "\(drop)")

            // 滚动停下、切页、滚动视图 frame 变化（这里用栏宽）各有一条。
            let scroll = try #require(table.enclosingScrollView)
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 200))
            scroll.reflectScrolledClipView(scroll.contentView)
            #expect(await UIProbe.waitUntil(timeout: .seconds(3)) { box.last("scroll")?.contains("clipBounds={0,200,") == true })
            harness.fixture.defaults.set(460.0, forKey: DefaultsKey.paneWidthHistoryList)
            #expect(await UIProbe.waitUntil(timeout: .seconds(3)) { box.last("layout") != nil })
            harness.model.selectSection(.changes)
            #expect(await UIProbe.waitUntil(timeout: .seconds(3)) { box.last("pageHidden=true")?.contains("hidden=true") == true })

            // 不接 sink 时写统一日志（subsystem com.uozi.uGit / category geometry）：这里只走一遍真实的那条路，
            // 内容用 `log show --predicate 'subsystem == "com.uozi.uGit" AND category == "geometry"'` 看。
            GeometryDiagnostics.sink = nil
            coordinator.geometryProbe?.logNow("selftest")
        }

        /// 第 `row` 行 CI 图标的命中矩形（表格坐标），同 `CommitTable.statusIconHit` 报给 `onStatusHover` 的那个。
        static func statusIconRect(_ table: NSTableView, row: Int) -> NSRect {
            let rect = table.rect(ofRow: row)
            return NSRect(x: rect.maxX - 16 - 56 - 6 - 12, y: rect.minY + 27, width: 12, height: 12).insetBy(dx: -3, dy: -3)
        }

        @Test("悬停过某行的 CI 图标之后：浮层的锚点不挡表格，从首行到那一行照样点得到")
        func statusPanelAnchorDoesNotBlockRows() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            let table = try await harness.table(CommitTable.self, section: .history, rows: 60)
            #expect(Self.hitMisses(table, in: harness.window).isEmpty)

            // 鼠标移到第 8 行的 CI 图标上（浮层出现）再移开（浮层收起）。
            table.onStatusHover?(8, Self.statusIconRect(table, row: 8))
            await UIProbe.settle(400)
            let whileShown = Self.hitMisses(table, in: harness.window)
            #expect(whileShown.isEmpty, "浮层开着时：\(whileShown)")
            table.onStatusHover?(nil, .zero)
            await UIProbe.settle(400)
            let afterHover = Self.hitMisses(table, in: harness.window)
            #expect(afterHover.isEmpty, "悬停结束后：\(afterHover)")
        }

        @Test("表格内拖动重排：屏幕参数变化后，按光标位置提议的插入点就是光标所在的行边界")
        func dropTargetFollowsCursor() async throws {
            let harness = try await Harness()
            defer { harness.close() }
            let table = try await harness.table(CommitTable.self, section: .history, rows: 60)
            await harness.changeScreenGeometry()
            let coordinator = try #require(table.delegate as? CommitTableView.Coordinator)
            #expect(table.draggingDestinationFeedbackStyle == .regular)

            // 拖的是屏外的一条（第 40 行），可见范围里每个行边界都是有效的重排位置。
            let repository = try #require(harness.model.repository)
            let dragged = repository.history.commits[40]
            CommitDragSession.shared.begin([dragged], repository: repository.root)
            defer { CommitDragSession.shared.end() }
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("uGitTests.\(UUID().uuidString)"))
            defer { pasteboard.releaseGlobally() }
            pasteboard.clearContents()
            let item = NSPasteboardItem()
            item.setString(dragged.sha, forType: CommitDragSession.pasteboardType)
            pasteboard.writeObjects([item])

            let visible = table.rows(in: table.visibleRect)
            var wrong: [String] = []
            for row in visible.location..<(visible.location + visible.length) {
                let rect = table.rect(ofRow: row)
                guard table.visibleRect.contains(rect) else { continue }
                // 行的上半：插在这一行上方；下半：插在下一行上方（AppKit 先提议「落在行上」，被拒后改提「上方」）。
                for (y, expected) in [(rect.minY + 4, row), (rect.minY + rect.height * 0.3, row),
                                      (rect.minY + rect.height * 0.8, row + 1), (rect.maxY - 4, row + 1)] {
                    let point = table.convert(NSPoint(x: rect.midX, y: y), to: nil)
                    let info = LocatedDraggingInfo(location: point, window: harness.window, source: table, pasteboard: pasteboard)
                    coordinator.proposedDrops = []
                    _ = table.draggingEntered(info)
                    let operation = table.draggingUpdated(info)
                    table.draggingExited(info)
                    let accepted = coordinator.proposedDrops.last { $0.operation == .above }
                    if operation != .move || accepted?.row != expected {
                        wrong.append("第 \(row) 行 y=\(Int(y))：提议 \(coordinator.proposedDrops.map(\.row))、结果 \(operation.rawValue)，应为插在第 \(expected) 行上方")
                    }
                }
            }
            #expect(visible.length > 5)
            #expect(wrong.isEmpty, "\(wrong)")
        }
    }
}

/// 带位置的假拖放信息：表格按 `draggingLocation`（窗口坐标）算落点。
@MainActor
final class LocatedDraggingInfo: NSObject, NSDraggingInfo {
    private let location: NSPoint
    private weak var window: NSWindow?
    private weak var source: AnyObject?
    private let pasteboard: NSPasteboard

    init(location: NSPoint, window: NSWindow, source: AnyObject?, pasteboard: NSPasteboard) {
        self.location = location
        self.window = window
        self.source = source
        self.pasteboard = pasteboard
    }

    var draggingDestinationWindow: NSWindow? { window }
    var draggingSourceOperationMask: NSDragOperation { .move }
    var draggingLocation: NSPoint { location }
    var draggedImageLocation: NSPoint { location }
    var draggedImage: NSImage? { nil }
    var draggingPasteboard: NSPasteboard { pasteboard }
    var draggingSource: Any? { source }
    var draggingSequenceNumber: Int { 1 }
    func slideDraggedImage(to screenPoint: NSPoint) {}
    var draggingFormation: NSDraggingFormation = .default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1
    func enumerateDraggingItems(options enumOpts: NSDraggingItemEnumerationOptions = [], for view: NSView?,
                                classes classArray: [AnyClass], searchOptions: [NSPasteboard.ReadingOptionKey: Any] = [:],
                                using block: (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void) {}
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }
    func resetSpringLoading() {}
}
