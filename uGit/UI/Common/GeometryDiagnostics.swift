import AppKit
import OSLog

/// 表格坐标诊断（默认关）：把「画在哪」「AppKit 认为在哪」「点击 / 拖放落在谁身上」写进统一日志，真机上一跑就有证据。
///
/// 起因是历史页两条进程内久查不出的报告（部分提交行点不动、拖动重排时拖影偏离光标），见
/// `docs/native-swift-plan.md` §0「界面打磨第三轮」。开着时记录：
///
/// - `attach` / `pageHidden` / `reload` / `layout` / `scroll`：表格挂上窗口、所在页切到前后台、行数变化、
///   滚动视图 frame 变化（窗口没变而上方内容变高、拖分栏、开合助手面板都会走到这里）、滚动停下；
/// - `window`：窗口改尺寸 / 移动 / 换屏 / backing 变化、屏幕参数变化；
/// - `mouseDown`：每次按下——窗口坐标、屏幕坐标、命中的视图链，以及落点在各张表格里算出的行；
/// - `dragBegin` / `drop` / `dragEnd`：提交拖拽的起点、每次落点提议（去重）与结果。
///
/// 每条里的几组对照就是判据：
/// - `wsDelta`：AppKit 的窗口 frame 减去 WindowServer 实际的窗口位置（应为 0）；
/// - `layerDelta`：滚动视图的 layer 位置减去它的 frame（都换到窗口内容视图坐标，应为 0）；
/// - `screenDelta`：系统报告的鼠标屏幕位置减去「事件的窗口坐标换算到屏幕」（应接近 0）；
/// - `hit`：窗口级命中测试的结果（按在表格行上却不是 `…RowView<…Table`，就是被别的视图挡了）。
///
/// 打开（Debug、Release 构建都认，改完重启 App）：
/// ```
/// defaults write com.uozi.uGit UGitGeometryDiagnostics -bool YES
/// /usr/bin/log stream --level info --predicate 'subsystem == "com.uozi.uGit" AND category == "geometry"'
/// ```
/// 也可以只开这一次：`open -n uGit.app --args -UGitGeometryDiagnostics YES`，或环境变量 `UGIT_GEOMETRY_DIAGNOSTICS=1`。
/// 关着时不装任何监听，表格上只多一个 nil 判断。
enum GeometryDiagnostics {
    static let environmentKey = "UGIT_GEOMETRY_DIAGNOSTICS"

    /// 测试注入：非 nil 时以它为准（测试不读用户的偏好域）。
    static var overrideEnabled: Bool?
    /// 测试接走日志行；nil 时写统一日志。
    static var sink: ((String) -> Void)?

    /// 启动时读一次：环境变量或偏好 / 启动参数。测试宿主里恒为关。
    private static let launchEnabled: Bool = {
        guard !AppServices.isRunningTests else { return false }
        if ProcessInfo.processInfo.environment[environmentKey] == "1" { return true }
        return UserDefaults.standard.bool(forKey: DefaultsKey.geometryDiagnostics)
    }()

    static var isEnabled: Bool { overrideEnabled ?? launchEnabled }

    private static let logger = Logger(subsystem: "com.uozi.uGit", category: "geometry")

    static func log(_ event: String, _ fields: @autoclosure () -> String) {
        guard isEnabled else { return }
        let line = "\(event) \(fields())"
        if let sink {
            sink(line)
        } else {
            logger.notice("\(line, privacy: .public)")
        }
    }

    // MARK: - 表格登记与按下监听

    private static var probes: [WeakProbe] = []
    private static var mouseMonitor: Any?

    private struct WeakProbe {
        weak var probe: TableGeometryProbe?
    }

    fileprivate static func register(_ probe: TableGeometryProbe) {
        probes.removeAll { $0.probe == nil }
        probes.append(WeakProbe(probe: probe))
        guard mouseMonitor == nil, sink == nil else { return }
        // 只旁观、原样放行。测试里（有 sink）不装全局监听，直接调 `logMouseDown`。
        mouseMonitor = NSEvent.addLocalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { event in
            logMouseDown(event)
            return event
        }
    }

    /// 一次按下：窗口 / 屏幕坐标、命中的视图链、落点在各张表格里的行。
    static func logMouseDown(_ event: NSEvent) {
        guard isEnabled, let window = event.window else { return }
        let location = event.locationInWindow
        let viaWindow = window.convertPoint(toScreen: location)
        let mouse = NSEvent.mouseLocation
        let root = window.contentView?.superview ?? window.contentView
        let hit = root?.hitTest(location)
        var fields = [
            "win=#\(window.windowNumber)",
            "button=\(event.type == .rightMouseDown ? "right" : "left")",
            "loc=\(text(location))",
            "screen=\(text(mouse))",
            "screenDelta=\(text(NSPoint(x: mouse.x - viaWindow.x, y: mouse.y - viaWindow.y)))",
            "hit=\(viewChain(hit))",
        ]
        for probe in probes.compactMap(\.probe) where probe.window === window {
            fields.append(probe.describeHit(at: location, hit: hit))
        }
        log("mouseDown", fields.joined(separator: " "))
    }

    // MARK: - 文本化

    static func text(_ point: NSPoint) -> String {
        "(\(number(point.x)),\(number(point.y)))"
    }

    static func text(_ rect: NSRect) -> String {
        "{\(number(rect.minX)),\(number(rect.minY)),\(number(rect.width)),\(number(rect.height))}"
    }

    static func text(_ insets: NSEdgeInsets) -> String {
        "(\(number(insets.top)),\(number(insets.left)),\(number(insets.bottom)),\(number(insets.right)))"
    }

    private static func number(_ value: CGFloat) -> String {
        value == value.rounded() ? String(Int(value)) : String(format: "%.1f", value)
    }

    /// 命中的视图及其祖先（最多 6 层）的类名：`CommitRowView<CommitTable<NSClipView<…`。
    static func viewChain(_ view: NSView?) -> String {
        guard let view else { return "nil" }
        var names: [String] = []
        var current: NSView? = view
        while let node = current, names.count < 6 {
            names.append(String(describing: type(of: node)))
            current = node.superview
        }
        return names.joined(separator: "<")
    }

    /// WindowServer 眼里这个窗口的位置，换成 AppKit 的屏幕坐标（左下原点）。取不到时为 nil。
    static func windowServerFrame(of window: NSWindow) -> NSRect? {
        guard window.windowNumber > 0,
              let list = CGWindowListCopyWindowInfo([.optionIncludingWindow], CGWindowID(window.windowNumber)) as? [[String: Any]],
              let bounds = list.first?[kCGWindowBounds as String] as? NSDictionary,
              let rect = CGRect(dictionaryRepresentation: bounds),
              // CG 的全局坐标以主屏左上角为原点；AppKit 以主屏左下角为原点。
              let primary = NSScreen.screens.first(where: { $0.frame.origin == .zero }) ?? NSScreen.screens.first
        else { return nil }
        return NSRect(x: rect.minX, y: primary.frame.height - rect.maxY, width: rect.width, height: rect.height)
    }

    /// `view` 的 layer 位置减去它的 frame，都换到 `ancestor` 的坐标里（画出来的位置与 AppKit 认为的位置之差）。
    /// 没有 layer 时为 nil。
    static func layerDelta(of view: NSView, in ancestor: NSView) -> NSPoint? {
        guard let layer = view.layer, let ancestorLayer = ancestor.layer else { return nil }
        let byFrame = view.convert(view.bounds, to: ancestor)
        let byLayer = layer.convert(layer.bounds, to: ancestorLayer)
        return NSPoint(x: byLayer.minX - byFrame.minX, y: byLayer.minY - byFrame.minY)
    }
}

/// 一张表格的几何探针。诊断开着时由表格的 coordinator 持有；关着时根本不建。
final class TableGeometryProbe {
    let label: String
    private weak var table: NSTableView?
    private weak var scrollView: NSScrollView?
    private var observers: [NSObjectProtocol] = []
    private var pendingScroll: DispatchWorkItem?
    private var pendingLayout: DispatchWorkItem?
    private var lastDrop = ""

    var window: NSWindow? { scrollView?.window }

    /// 诊断关着时返回 nil。
    static func attachIfEnabled(table: NSTableView, scrollView: NSScrollView, label: String) -> TableGeometryProbe? {
        guard GeometryDiagnostics.isEnabled else { return nil }
        let probe = TableGeometryProbe(table: table, scrollView: scrollView, label: label)
        GeometryDiagnostics.register(probe)
        return probe
    }

    private init(table: NSTableView, scrollView: NSScrollView, label: String) {
        self.table = table
        self.scrollView = scrollView
        self.label = label
        let center = NotificationCenter.default
        scrollView.postsFrameChangedNotifications = true
        scrollView.contentView.postsBoundsChangedNotifications = true
        observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: scrollView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.debounce(\.pendingLayout, 0.15, "layout") }
        })
        observers.append(center.addObserver(forName: NSView.boundsDidChangeNotification, object: scrollView.contentView, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.debounce(\.pendingScroll, 0.3, "scroll") }
        })
        let windowEvents: [(Notification.Name, String)] = [
            (NSWindow.didResizeNotification, "resize"),
            (NSWindow.didMoveNotification, "move"),
            (NSWindow.didChangeScreenNotification, "screen"),
            (NSWindow.didChangeBackingPropertiesNotification, "backing"),
            (NSWindow.didEnterFullScreenNotification, "enterFullScreen"),
            (NSWindow.didExitFullScreenNotification, "exitFullScreen"),
        ]
        for (name, reason) in windowEvents {
            observers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                // 通知对象不是 Sendable：只带它的身份进主 actor。
                let sender = (note.object as AnyObject?).map(ObjectIdentifier.init)
                MainActor.assumeIsolated {
                    guard let self, let window = self.window, sender == ObjectIdentifier(window) else { return }
                    // 改尺寸 / 拖窗口期间一帧一条太吵：合并到停下后。
                    self.debounce(\.pendingLayout, 0.15, "window reason=\(reason)")
                }
            })
        }
        observers.append(center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.logSoon("window reason=screenParameters") }
        })
        logSoon("attach")
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
        pendingScroll?.cancel()
        pendingLayout?.cancel()
    }

    private func debounce(_ slot: ReferenceWritableKeyPath<TableGeometryProbe, DispatchWorkItem?>, _ delay: TimeInterval, _ event: String) {
        self[keyPath: slot]?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated { self?.logNow(event) }
        }
        self[keyPath: slot] = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }

    /// 等这一轮布局落定再记（切页、重载之后表格的 frame 要到下一轮才对）。
    func logSoon(_ event: String) {
        DispatchQueue.main.async { [weak self] in self?.logNow(event) }
    }

    func logNow(_ event: String) {
        GeometryDiagnostics.log(event, snapshot())
    }

    /// 表格此刻的几何：窗口、滚动视图（frame 与 layer）、clip view、表格、首个可见行。
    func snapshot() -> String {
        guard let table, let scrollView else { return "table=\(label) gone" }
        var fields = ["table=\(label)"]
        guard let window = scrollView.window else {
            fields.append("window=nil rows=\(table.numberOfRows) hidden=\(scrollView.isHidden)")
            return fields.joined(separator: " ")
        }
        fields.append("win=#\(window.windowNumber)")
        fields.append("winFrame=\(GeometryDiagnostics.text(window.frame))")
        if let server = GeometryDiagnostics.windowServerFrame(of: window) {
            fields.append("wsFrame=\(GeometryDiagnostics.text(server))")
            fields.append("wsDelta=\(GeometryDiagnostics.text(NSPoint(x: window.frame.minX - server.minX, y: window.frame.minY - server.minY)))")
        } else {
            fields.append("wsFrame=unknown")
        }
        fields.append("layoutRect=\(GeometryDiagnostics.text(window.contentLayoutRect))")
        fields.append("scale=\(window.backingScaleFactor)")
        if let screen = window.screen {
            fields.append("screen=\(GeometryDiagnostics.text(screen.frame))")
        }
        fields.append("screens=\(NSScreen.screens.count)")
        fields.append("hidden=\(scrollView.isHiddenOrHasHiddenAncestor)")

        let clip = scrollView.contentView
        fields.append("scroll=\(GeometryDiagnostics.text(scrollView.convert(scrollView.bounds, to: nil)))")
        if let content = window.contentView {
            fields.append("content=\(GeometryDiagnostics.text(content.frame))")
            let delta = GeometryDiagnostics.layerDelta(of: scrollView, in: content)
            fields.append("layerDelta=\(delta.map { GeometryDiagnostics.text($0) } ?? "nolayer")")
            let tableDelta = GeometryDiagnostics.layerDelta(of: table, in: content)
            fields.append("tableLayerDelta=\(tableDelta.map { GeometryDiagnostics.text($0) } ?? "nolayer")")
        }
        if let layer = scrollView.layer, let presentation = layer.presentation(), presentation.frame != layer.frame {
            fields.append("animating=\(GeometryDiagnostics.text(presentation.frame))")
        }
        fields.append("clip=\(GeometryDiagnostics.text(clip.convert(clip.bounds, to: nil)))")
        fields.append("clipBounds=\(GeometryDiagnostics.text(clip.bounds))")
        fields.append("insets=\(GeometryDiagnostics.text(scrollView.contentInsets))")
        fields.append("autoInsets=\(scrollView.automaticallyAdjustsContentInsets)")
        fields.append("tableFrame=\(GeometryDiagnostics.text(table.frame))")
        fields.append("rows=\(table.numberOfRows)")
        let visible = table.rows(in: table.visibleRect)
        fields.append("visibleRows=\(visible.location)..<\(visible.location + visible.length)")
        if visible.length > 0 {
            let row = visible.location
            fields.append("firstRow=\(row)")
            fields.append("firstRowRect=\(GeometryDiagnostics.text(table.convert(table.rect(ofRow: row), to: nil)))")
            if let rowView = table.rowView(atRow: row, makeIfNecessary: false) {
                fields.append("firstRowView=\(GeometryDiagnostics.text(rowView.convert(rowView.bounds, to: nil)))")
            }
        }
        return fields.joined(separator: " ")
    }

    /// 按下的落点在这张表格里是哪一行、命中测试有没有落到表格上。
    fileprivate func describeHit(at location: NSPoint, hit: NSView?) -> String {
        guard let table, let scrollView else { return "[\(label) gone]" }
        let inScroll = scrollView.convert(scrollView.bounds, to: nil).contains(location)
        let point = table.convert(location, from: nil)
        let row = table.row(at: point)
        let onTable = hit.map { $0 === table || $0.isDescendant(of: table) } ?? false
        return "[\(label) hidden=\(scrollView.isHiddenOrHasHiddenAncestor) inScroll=\(inScroll) point=\(GeometryDiagnostics.text(point)) row=\(row) hitOnTable=\(onTable)]"
    }

    // MARK: - 拖拽

    func dragBegan(rows: IndexSet, screenPoint: NSPoint) {
        lastDrop = ""
        GeometryDiagnostics.log("dragBegin", "table=\(label) rows=\(Array(rows)) screenPoint=\(GeometryDiagnostics.text(screenPoint)) mouse=\(GeometryDiagnostics.text(NSEvent.mouseLocation)) \(snapshot())")
    }

    /// 一次落点提议。同一个（行、方式、结果）只记一条。
    func dropProposed(_ info: any NSDraggingInfo, row: Int, operation: NSTableView.DropOperation, result: NSDragOperation) {
        guard let table, let window = table.window else { return }
        let key = "\(row)|\(operation.rawValue)|\(result.rawValue)"
        guard key != lastDrop else { return }
        lastDrop = key
        let location = info.draggingLocation
        let point = table.convert(location, from: nil)
        // 另一条路：系统报告的鼠标屏幕位置 → 窗口 → 表格。两条路差得多，就是窗口坐标与屏幕坐标对不上。
        let viaScreen = table.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        GeometryDiagnostics.log("drop", [
            "table=\(label)",
            "proposed=\(row)\(operation == .above ? "^above" : "@on")",
            "result=\(result.rawValue)",
            "dragLoc=\(GeometryDiagnostics.text(location))",
            "point=\(GeometryDiagnostics.text(point))",
            "rowAtPoint=\(table.row(at: point))",
            "pointViaScreen=\(GeometryDiagnostics.text(viaScreen))",
            "screenDelta=\(GeometryDiagnostics.text(NSPoint(x: viaScreen.x - point.x, y: viaScreen.y - point.y)))",
            "clipBounds=\(GeometryDiagnostics.text(table.enclosingScrollView?.contentView.bounds ?? .zero))",
        ].joined(separator: " "))
    }

    func dragEnded(screenPoint: NSPoint, operation: NSDragOperation) {
        GeometryDiagnostics.log("dragEnd", "table=\(label) screenPoint=\(GeometryDiagnostics.text(screenPoint)) operation=\(operation.rawValue)")
        lastDrop = ""
    }
}
