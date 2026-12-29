import AppKit
import SwiftUI
@testable import uGit

/// 界面画廊的**目录**（照 uTable 的 `UICatalog`）：uGit 每一个页面 / 二级区域 / 三级状态一条记录。
/// 全量清单见 `docs/ui-catalog.md`；这里先收各区的一级、二级主状态，往后按那份清单补。
///
/// 记录 = 层级路径 ID（`更改/冲突/合并中`、`分支/弹窗/新建`…）+ 构造闭包 + 渲染尺寸 + 源码位置
/// （文件 + 类型名；行号由 `scripts/ui-gallery.py` 现查，免得失效）。
///
/// 渲染见 `UICatalogSnapshotTests`（设 `UI_GALLERY_OUT` 才跑），出图拼页见 `make gallery`。
/// 往这里加界面：在对应 `UICatalog+*.swift` 的数组里加一条即可。
struct UICatalogEntry {
    enum Kind: String { case window, sheet, popover, panel, menu, component, alert }

    /// 层级路径，`/` 分隔。画廊左侧的树就按它建；评论里也拿它当引用。
    let id: String
    let kind: Kind
    /// 仓库相对路径。
    let source: String
    /// 源码里的类型 / 函数名（脚本据此 grep 出行号）。
    let symbol: String
    let size: CGSize
    let note: String?
    let build: @MainActor (UICatalogStage) async throws -> UICatalogRender

    init(_ id: String, _ kind: Kind = .window, source: String, symbol: String,
         size: CGSize = UICatalogEntry.windowSize, note: String? = nil,
         build: @escaping @MainActor (UICatalogStage) async throws -> UICatalogRender) {
        self.id = id; self.kind = kind; self.source = source; self.symbol = symbol
        self.size = size; self.note = note; self.build = build
    }

    /// 主窗口（同宣传片）。`MainWindowView` 的最小尺寸是 900×520。
    static let windowSize = CGSize(width: 1280, height: 800)
    static let settingsSize = CGSize(width: 860, height: 620)
}

/// 一条记录造出来的东西：要挂的视图 + 挂上之后要做的事（点开下拉、等异步加载…）。
struct UICatalogRender {
    var view: AnyView
    /// 挂载并定型之后调用；可以改模型、点控件、等异步加载落地。
    var after: (@MainActor (NSView) async -> Void)?
    /// 截完图后调用（关仓库、停监听）。
    var cleanup: (@MainActor () async -> Void)?

    init(_ view: some View, after: (@MainActor (NSView) async -> Void)? = nil,
         cleanup: (@MainActor () async -> Void)? = nil) {
        self.view = AnyView(view); self.after = after; self.cleanup = cleanup
    }
}

/// 全部目录。新增分区文件后在这里登记。
enum UICatalog {
    @MainActor static var all: [UICatalogEntry] {
        welcome + shell + modals + changes + diff + history + graph + branches + stash
            + worktrees + config + pullRequests + issues + sheets + assistant + settings + cleanup
    }

    /// 等一个条件成立（最多 `seconds` 秒），期间让出主线程给 SwiftUI / 异步加载。
    @MainActor static func wait(_ seconds: Double = 6, _ condition: @MainActor () -> Bool) async {
        let deadline = Date().addingTimeInterval(seconds)
        while !condition(), Date() < deadline { try? await Task.sleep(for: .milliseconds(30)) }
    }
}

// MARK: - 窗口

/// 画廊专用的离屏窗口（同 uTable 的 `UICatalogWindow`）。
///
/// - 横向对齐主屏、纵向远在所有屏幕之下：看不见，浮层面板（`UDAnchoredPanel` 会把横坐标夹进屏幕可见区）
///   不会被横向挪位，合成回主图的位置才对。
/// - **自称 key window**：SwiftUI 的 `onTapGesture`（`UDDropdown` 的触发器）在非 key 窗口里不响应，
///   而测试宿主 app 不该被激活去抢用户的前台。
/// - 鼠标位置谎报在窗外，用户的真光标亮不起 hover。
final class UICatalogWindow: NSWindow {
    override var isKeyWindow: Bool { true }
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    override var mouseLocationOutsideOfEventStream: NSPoint { NSPoint(x: -1_000_000, y: -1_000_000) }

    static func make(size: CGSize, host: NSView) -> UICatalogWindow {
        let x = NSScreen.main?.visibleFrame.minX ?? 0
        let window = UICatalogWindow(contentRect: NSRect(x: x, y: -20_000, width: size.width, height: size.height),
                                     styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                     backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.titlebarAppearsTransparent = true
        window.titleVisibility = .hidden
        window.setFrameOrigin(NSPoint(x: x, y: -20_000))
        window.contentView = host
        window.orderFrontRegardless()
        return window
    }
}

// MARK: - 点控件

/// 画廊里「点一下才出来」的界面（下拉面板、浮层）：按无障碍标签找到控件，把真 mouseDown / mouseUp
/// 经 app 事件队列派发（SwiftUI 手势只认这条路上的事件），弹出来的子窗口由 `UICatalogRenderer` 合成回主图。
@MainActor
enum UICatalogInteract {
    /// 最近一次点击的位置（窗口坐标）：浮层被翻到窗口外时，合成按「锚点正下方」摆回去。
    static var lastClick: NSPoint?

    /// 点击窗口坐标系里的一点。
    static func click(at point: NSPoint, in window: NSWindow) async {
        lastClick = point
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            guard let event = NSEvent.mouseEvent(
                with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1,
                pressure: type == .leftMouseDown ? 1 : 0) else { continue }
            NSApp.postEvent(event, atStart: false)
            try? await Task.sleep(for: .milliseconds(60))
        }
        try? await Task.sleep(for: .milliseconds(450))
    }

    /// 按无障碍标签找控件并点它（走 `UIProbe` 的 AX 遍历）；找不到返回 false（打一行日志，不让整轮失败）。
    /// 先按控件的位置发真点击（`UDDropdown` 的触发器是 `onTapGesture`，AX press 不一定接得住）；
    /// 点完没有新窗口弹出再退回 AX press。
    @discardableResult
    static func click(_ label: String, in host: NSView, exact: Bool = false) async -> Bool {
        guard let window = host.window else { return false }
        let node = await UIProbe.waitForNode(in: window, timeout: .seconds(2)) { node in
            exact ? node.label == label : node.label.contains(label)
        }
        guard let node else {
            print("[ui-gallery]   没找到「\(label)」")
            return false
        }
        let before = NSApp.windows.filter(\.isVisible).count
        if let frame = UIProbe.windowFrame(of: node, in: window) {
            await click(at: NSPoint(x: frame.midX, y: frame.midY), in: window)
        }
        if NSApp.windows.filter(\.isVisible).count == before {
            node.press()
            try? await Task.sleep(for: .milliseconds(450))
        }
        return true
    }
}

// MARK: - 渲染

@MainActor
enum UICatalogRenderer {
    struct Shot {
        let entry: UICatalogEntry
        var files: [String: String] = [:]   // theme → 文件名
        var error: String?
        var millis: Int = 0
    }

    static let themes: [(name: String, appearance: NSAppearance.Name)] = [("light", .aqua), ("dark", .darkAqua)]

    /// 文件名：层级 ID 里的分隔符换成 `__`，别的保持原样（中文文件名 OK）。
    static func fileStem(_ id: String) -> String {
        id.replacingOccurrences(of: "/", with: "__")
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: ":", with: "-")
    }

    /// 每个主题都重新 build 一次（新会话、新窗口），两张图互不串状态。
    static func render(_ entry: UICatalogEntry, stage: UICatalogStage, outDir: URL) async -> Shot {
        var shot = Shot(entry: entry)
        let t0 = Date()
        for theme in themes {
            var cleanup: (@MainActor () async -> Void)?
            do {
                UICatalogInteract.lastClick = nil
                let render = try await entry.build(stage)
                cleanup = render.cleanup
                let host = NSHostingView(rootView: render.view.frame(width: entry.size.width, height: entry.size.height))
                host.frame = NSRect(origin: .zero, size: entry.size)
                // 外观要在挂上窗口之前定：AppKit 自绘视图（diff、表格）建层时就按当时的外观取色。
                host.appearance = NSAppearance(named: theme.appearance)
                let window = UICatalogWindow.make(size: entry.size, host: host)
                window.appearance = NSAppearance(named: theme.appearance)
                try? await Task.sleep(for: .milliseconds(500))
                // 挂载时就有的子窗口（diff 的原生面板等）不算浮层：只合成 `after` 点出来的新窗口。
                let windowsBefore = Set(NSApp.windows.map(ObjectIdentifier.init))
                if let after = render.after {
                    await after(host)
                    try? await Task.sleep(for: .milliseconds(350))
                }
                // 窗口框架（含红绿灯）；拿不到就退回内容视图。
                let frameView = window.contentView?.superview ?? host
                frameView.layoutSubtreeIfNeeded()
                frameView.displayIfNeeded()
                let name = "\(fileStem(entry.id))--\(theme.name).png"
                // 点出来的下拉面板 / 浮层是别的窗口：按相对位置合成回主图。
                let overlays = NSApp.windows.filter {
                    $0 !== window && $0.isVisible && !windowsBefore.contains(ObjectIdentifier($0))
                }
                if write(frameView, overlays: overlays, to: outDir.appendingPathComponent(name)) {
                    shot.files[theme.name] = name
                } else {
                    shot.error = "cacheDisplay 没出图"
                }
                for overlay in overlays { overlay.orderOut(nil) }
                for child in window.childWindows ?? [] {
                    window.removeChildWindow(child)
                    child.orderOut(nil)
                }
                window.contentView = NSView()
                window.orderOut(nil)
            } catch {
                shot.error = "\(error)"
            }
            await cleanup?()
        }
        shot.millis = Int(Date().timeIntervalSince(t0) * 1000)
        return shot
    }

    private static func write(_ view: NSView, overlays: [NSWindow], to url: URL) -> Bool {
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return false }
        view.cacheDisplay(in: view.bounds, to: rep)
        var out = rep
        if !overlays.isEmpty, let window = view.window,
           let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                         bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                         colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) {
            canvas.size = view.bounds.size
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
            rep.draw(in: view.bounds)
            let origin = window.convertToScreen(view.convert(view.bounds, to: nil)).origin
            for overlay in overlays {
                guard let source = overlay.contentView?.superview ?? overlay.contentView,
                      let image = source.bitmapImageRepForCachingDisplay(in: source.bounds) else { continue }
                source.cacheDisplay(in: source.bounds, to: image)
                var rect = NSRect(x: overlay.frame.minX - origin.x, y: overlay.frame.minY - origin.y,
                                  width: source.bounds.width, height: source.bounds.height)
                // 窗口在屏幕外，`UDAnchoredPanel` 以为下方没空间，会把面板翻到锚点上方（跑出窗口）：摆回点击处正下方。
                if rect.maxY > view.bounds.height, let click = UICatalogInteract.lastClick {
                    rect.origin.y = click.y - 16 - rect.height
                }
                image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: false, hints: nil)
            }
            NSGraphicsContext.restoreGraphicsState()
            out = canvas
        }
        if let rounded = roundedWindowCorners(out, size: view.bounds.size) { out = rounded }
        guard let png = out.representation(using: .png, properties: [:]) else { return false }
        return (try? png.write(to: url)) != nil
    }

    /// 整窗截图补系统窗口的 16pt 圆角（同 uTable）：角外透明，沿边一道淡描边。
    private static func roundedWindowCorners(_ rep: NSBitmapImageRep, size: CGSize) -> NSBitmapImageRep? {
        guard let canvas = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: rep.pixelsWide, pixelsHigh: rep.pixelsHigh,
                                            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { return nil }
        canvas.size = size
        let bounds = NSRect(origin: .zero, size: size)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: canvas)
        NSBezierPath(roundedRect: bounds, xRadius: 16, yRadius: 16).addClip()
        rep.draw(in: bounds)
        NSColor.black.withAlphaComponent(0.12).setStroke()
        let edge = NSBezierPath(roundedRect: bounds.insetBy(dx: 0.25, dy: 0.25), xRadius: 16, yRadius: 16)
        edge.lineWidth = 0.5
        edge.stroke()
        NSGraphicsContext.restoreGraphicsState()
        return canvas
    }

    static func writeManifest(_ shots: [Shot], to dir: URL) throws {
        let items: [[String: Any]] = shots.map { s in
            var d: [String: Any] = [
                "id": s.entry.id,
                "path": s.entry.id.split(separator: "/").map(String.init),
                "kind": s.entry.kind.rawValue,
                "source": s.entry.source,
                "symbol": s.entry.symbol,
                "width": Int(s.entry.size.width), "height": Int(s.entry.size.height),
                "images": s.files,
                "ms": s.millis,
            ]
            if let note = s.entry.note { d["note"] = note }
            if let error = s.error { d["error"] = error }
            return d
        }
        let root: [String: Any] = [
            "generatedAt": ISO8601DateFormatter().string(from: Date()),
            "count": shots.count,
            "entries": items,
        ]
        let data = try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: dir.appendingPathComponent("manifest.json"))
    }
}
