import AppKit
import ApplicationServices
import SwiftUI
import Testing
@testable import uGit

/// 界面测试的公共件：在 App 宿主进程里把视图挂进测试窗口，用无障碍（AX）树找控件并按下、
/// 往文本框里打字、发按键，以及把视图渲染成位图做像素统计。
///
/// ## 进程内能驱动什么（2026-11-16 原型实测，见 `docs/native-swift-plan.md` §0）
///
/// | 控件 | 驱动方式 |
/// |---|---|
/// | AppKit 自绘视图（diff 正文） | 直接调 `mouseDown(with:)` / `mouseDragged(with:)`。宿主不在前台时 `window.sendEvent` 的 mouseDown 会被当成 first-mouse 吞掉 |
/// | `NSEvent` 本地按键监视器（⌘K 切换器） | `NSApp.sendEvent(keyDown)`（`postEvent` 不走监视器） |
/// | SwiftUI 文本框 | 先 `makeFirstResponder` 到底层 `NSTextField`，再往字段编辑器 `insertText` 逐字（不经输入法），↩ 用 `NSApp.sendEvent` |
/// | `Button` / `UDButton` | AX 树里找 `AXButton`，`accessibilityPerformPress()` |
/// | `onTapGesture` | 只有挂了 `.accessibilityElement(children: .combine)` + `.isButton` + `.accessibilityAction` 才按得动 |
/// | `onHover` | 驱动不了（悬停才出现的按钮要另给无障碍动作） |
/// | 主菜单快捷键（⌘C / ⌘A）、esc → `cancelOperation:` | 驱动不了：都要宿主是前台 App、测试窗口是 key window（`NSApp.keyWindow` 为空时菜单动作没有目标，窗口也不把 esc 翻成 `cancelOperation:`）。改从第一响应者 `tryToPerform` 走同一条响应链 |
///
/// 窗口摆法照 uTable 的 `ProbeWindow`：判据是结构 / 几何 / 像素的放屏幕外；判据是时间的
/// 放在屏内但 `alphaValue = 0`（屏外计时方差大得多，见 uTable `ProbeWindow` 的 A/B 数据）。
/// 两档都把用户的真鼠标挡在窗外，不让光标恰好停在窗口上时触发 `.onHover`。
enum UIProbe {
    enum Placement: Equatable {
        /// 所有屏幕之外。判据是结构 / 几何 / 像素时用。
        case offScreen
        /// 落在刷新率最高的屏上，`alphaValue = 0`。判据是时间时用。
        ///
        /// `cursorAt`（窗口坐标系）给一个点时，谎报鼠标**就停在这个点上**（U29，照 uTable / uTerm 的
        /// `ProbeWindow`）：AppKit 算跟踪区的 enter / exit 时问的就是这个值，列表滚动时每一行经过这个点都会
        /// 真的触发一次悬停——量的是「用户把光标停在列表上滚轮」的真实账（E1 曾是 17ms 对 3ms 的差别）。
        /// `nil`（静态成员 `.transparentOnScreen`）谎报在窗外，用户的真光标停在哪都点不亮悬停。
        case transparentOnScreen(cursorAt: NSPoint?)

        /// 谎报鼠标在窗外的透明屏内档。
        static let transparentOnScreen = Placement.transparentOnScreen(cursorAt: nil)
    }

    /// 谎报「鼠标在窗外」时用的点。
    static let mouseBlindOrigin = NSPoint(x: -1_000_000, y: -1_000_000)

    /// 不受屏幕约束、不被真鼠标悬停到的测试窗口。
    final class Window: NSWindow {
        /// 非 nil 时谎报「鼠标就停在这个点」（窗口坐标系，合成光标）；否则谎报在窗外。
        var fakedMouseLocation: NSPoint?

        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
            frameRect
        }

        /// AppKit / SwiftUI 合成 enter / exit 时问的是这个值：谎报一个窗外的点，
        /// 用户的光标恰好停在窗口上也不会点亮 `.onHover`；谎报一个窗内的点，等价于「光标停在那里」。
        override var mouseLocationOutsideOfEventStream: NSPoint {
            fakedMouseLocation ?? UIProbe.mouseBlindOrigin
        }
    }

    /// 内容区正中的一点（窗口坐标系），`.transparentOnScreen(cursorAt:)` 的常用实参。
    static func contentCenter(of size: NSSize) -> NSPoint {
        NSPoint(x: size.width / 2, y: size.height / 2)
    }

    /// 让合成光标「本来就停在这里」：给窗口里每个 enter / exit 跟踪区的属主补发一次 `mouseEntered` + `mouseMoved`。
    ///
    /// 谎报的位置只管得到「视图几何变了、重算 enter / exit」那条路（滚动时每行经过光标都会亮）；视图刚上屏、
    /// 光标已经在里面的那次初始判定不问它（uTerm 在 macOS 27 上实测：静置 500ms 一次 enter 都没有），这里补上。
    /// 只对带合成光标的窗口生效。
    static func deliverRestingCursor(_ window: Window) {
        guard let location = window.fakedMouseLocation, let root = window.contentView else { return }
        root.layoutSubtreeIfNeeded()
        func views(_ view: NSView) -> [NSView] { [view] + view.subviews.flatMap(views) }
        let timestamp = ProcessInfo.processInfo.systemUptime
        for area in views(root).flatMap(\.trackingAreas) where area.options.contains(.mouseEnteredAndExited) {
            guard let owner = area.owner as? NSResponder,
                  let entered = NSEvent.enterExitEvent(with: .mouseEntered, location: location, modifierFlags: [], timestamp: timestamp,
                                                       windowNumber: window.windowNumber, context: nil, eventNumber: 0,
                                                       trackingNumber: 0, userData: nil)
            else { continue }
            owner.mouseEntered(with: entered)
            owner.mouseMoved(with: mouseEvent(.mouseMoved, at: location, in: window))
        }
    }

    static let offScreenOrigin = NSPoint(x: -20_000, y: -20_000)

    /// 刷新率最高的屏（通常是内建屏）。
    static var fastestScreen: NSScreen? {
        NSScreen.screens.max { $0.maximumFramesPerSecond < $1.maximumFramesPerSecond }
    }

    // MARK: - 窗口

    /// 建一个测试窗口并设为 key（文本框要拿到字段编辑器）。
    static func makeWindow(size: NSSize,
                           styleMask: NSWindow.StyleMask = [.titled, .closable, .resizable],
                           placement: Placement = .offScreen) -> Window {
        let screen = placement == .offScreen ? nil : fastestScreen
        let origin = screen.map { NSPoint(x: $0.visibleFrame.minX + 40, y: $0.visibleFrame.minY + 40) } ?? offScreenOrigin
        let window = Window(contentRect: NSRect(origin: origin, size: size), styleMask: styleMask,
                            backing: .buffered, defer: false, screen: screen)
        window.isReleasedWhenClosed = false
        window.setFrameOrigin(origin)
        if case .transparentOnScreen(let cursor) = placement {
            window.alphaValue = 0
            window.fakedMouseLocation = cursor
        }
        return window
    }

    /// 把 SwiftUI 视图挂进测试窗口，等首轮布局完成。
    static func mount(_ view: some View, size: NSSize, placement: Placement = .offScreen) async -> Window {
        await mount(nsView: NSHostingView(rootView: view), size: size, placement: placement)
    }

    /// 把 AppKit 视图挂进测试窗口。
    static func mount(nsView: NSView, size: NSSize, placement: Placement = .offScreen) async -> Window {
        enableAccessibilityTree()
        let window = makeWindow(size: size, placement: placement)
        window.contentView = nsView
        window.makeKeyAndOrderFront(nil)
        await settle()
        deliverRestingCursor(window)
        return window
    }

    /// 收起窗口（连同下拉之类的子面板），拆掉内容让 SwiftUI 释放状态。
    static func close(_ window: NSWindow) {
        for child in window.childWindows ?? [] {
            window.removeChildWindow(child)
            child.orderOut(nil)
        }
        window.contentView = NSView()
        window.orderOut(nil)
    }

    // MARK: - 等待

    /// 让出主线程一会儿：SwiftUI 的状态更新、布局、AX 树重建都在主 runloop 上发生。
    static func settle(_ milliseconds: Int = 150) async {
        try? await Task.sleep(for: .milliseconds(milliseconds))
    }

    /// 轮询条件直到成立或超时，返回最终结果。
    @discardableResult
    static func waitUntil(timeout: Duration = .seconds(10), _ condition: () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline { return false }
            try? await Task.sleep(for: .milliseconds(25))
        }
        return true
    }

    // MARK: - 无障碍树

    /// 本进程是否已让 SwiftUI 建出无障碍树。打开后关不掉，同一轮后面的用例都带着它跑。
    private(set) static var isAccessibilityTreeEnabled = false

    /// 让 SwiftUI 建出无障碍树（照 uTable 的 `ProbeAccessibility.enable()`）。
    ///
    /// SwiftUI 的 AX 树是懒的：进程没被无障碍客户端碰过时，`NSHostingView` 的 `accessibilityChildren()`
    /// 恒为空，和窗口摆在哪、是不是 key 都无关。机器上正好开着辅助工具时用例能过，换个环境就全红
    /// （2026-11-24 发 1.2.0 前实测：「界面行为」198 个问题，单独跑一个也红）。在进程内对自己查一次就打开，
    /// 不需要系统的辅助功能授权。
    static func enableAccessibilityTree() {
        guard !isAccessibilityTreeEnabled else { return }
        isAccessibilityTreeEnabled = true
        let app = AXUIElementCreateApplication(getpid())
        var windows: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(app, kAXWindowsAttribute as CFString, &windows)
    }

    /// AX 树上的一个节点（SwiftUI 的无障碍元素或 AppKit 视图）。
    struct Node {
        let object: NSObject
        var role: String { (UIProbe.value("accessibilityRole", of: object) as? String) ?? "" }
        var label: String {
            let label = UIProbe.value("accessibilityLabel", of: object) as? String
            let title = UIProbe.value("accessibilityTitle", of: object) as? String
            // 静态文本的文字在 value 里。
            let value = role == NSAccessibility.Role.staticText.rawValue ? UIProbe.value("accessibilityValue", of: object) as? String : nil
            return [label, title, value].compactMap { $0 }.first { !$0.isEmpty } ?? ""
        }
        var identifier: String { (UIProbe.value("accessibilityIdentifier", of: object) as? String) ?? "" }
        var customActions: [NSAccessibilityCustomAction] {
            (UIProbe.value("accessibilityCustomActions", of: object) as? [NSAccessibilityCustomAction]) ?? []
        }
        var isButton: Bool { role == NSAccessibility.Role.button.rawValue }

        /// 默认动作（`Button` 的点击、`.accessibilityAction { }`）。
        @discardableResult
        func press() -> Bool {
            (object as AnyObject).accessibilityPerformPress?() ?? false
        }

        /// 命名动作（`.accessibilityAction(named:)`）。
        @discardableResult
        func perform(_ name: String) -> Bool {
            guard let action = customActions.first(where: { $0.name == name }) else { return false }
            if let handler = action.handler { return handler() }
            if let target = action.target as? NSObject, let selector = action.selector {
                return target.perform(selector, with: action) != nil
            }
            return false
        }
    }

    /// 读一个 AX 属性。先看对象认不认这个 getter：`NSTableView` 的行元素（私有类 `NSTableRow`）不支持 KVC，
    /// 直接 `value(forKey:)` 会抛 `NSUnknownKeyException` 把测试进程带走。
    static func value(_ key: String, of object: NSObject) -> Any? {
        guard object.responds(to: NSSelectorFromString(key)) else { return nil }
        return object.value(forKey: key)
    }

    /// 深度优先列出 `root`（窗口内容视图或子面板）下的所有 AX 节点。
    static func nodes(in root: NSObject) -> [Node] {
        enableAccessibilityTree()
        var result: [Node] = []
        func walk(_ object: NSObject, depth: Int) {
            guard depth < 60 else { return }
            result.append(Node(object: object))
            for child in (value("accessibilityChildren", of: object) as? [NSObject]) ?? [] {
                walk(child, depth: depth + 1)
            }
            // `UDMenu` / `UDModelPicker` 的列表是原生表格（uAppKit 2.3.3 起）。行的 AX 元素是私有代理，不响应
            // `accessibilityChildren`，走不到里面的菜单项；直接从已挂出来的行视图往下走。
            // App 自己的 `NativeListTable` 同理。
            if let table = object as? NSTableView, table is NativeListTable || String(describing: Swift.type(of: table)) == "UDPanelNativeTableView" {
                table.enumerateAvailableRowViews { row, _ in
                    for cell in row.subviews { walk(cell, depth: depth + 1) }
                }
            }
        }
        walk(root, depth: 0)
        return result
    }

    static func nodes(in window: NSWindow) -> [Node] {
        window.contentView.map { nodes(in: $0) } ?? []
    }

    /// 按 `accessibilityIdentifier` 找节点。
    static func node(identifier: String, in window: NSWindow) -> Node? {
        nodes(in: window).first { $0.identifier == identifier }
    }

    /// 按标签找按钮（`exact: false` 时标签包含即可）。
    static func button(_ label: String, exact: Bool = true, in window: NSWindow) -> Node? {
        nodes(in: window).first { $0.isButton && (exact ? $0.label == label : $0.label.contains(label)) }
    }

    /// 等某个节点出现（SwiftUI 的 AX 树在状态变化后的下一轮才重建）。
    static func waitForNode(in window: NSWindow, timeout: Duration = .seconds(5),
                            where predicate: (Node) -> Bool) async -> Node? {
        var found: Node?
        await waitUntil(timeout: timeout) {
            found = nodes(in: window).first(where: predicate)
            return found != nil
        }
        return found
    }

    /// 窗口里所有可编辑的 `NSTextField`（SwiftUI `TextField` 的底层控件），按视图树顺序。
    /// 可编辑、可用的文本框。保活但不在前台的页（`MainWindowView` 的 ZStack 里）整页 `.disabled`，
    /// 那里的文本框 `isEnabled == false`，不算。
    static func editableTextFields(in view: NSView) -> [NSTextField] {
        let own = (view as? NSTextField).map { $0.isEditable && $0.isEnabled && !$0.isHiddenOrHasHiddenAncestor ? [$0] : [] } ?? []
        return own + view.subviews.flatMap(editableTextFields)
    }

    /// 在窗口坐标处右键会弹出的菜单：从点中的视图往上找第一个给菜单的（AppKit 派发右键就是这么走的）。
    static func contextMenu(at point: NSPoint, in window: NSWindow) -> NSMenu? {
        let event = mouseEvent(.rightMouseDown, at: point, in: window)
        var view = hitView(at: point, in: window)
        while let current = view {
            if let menu = current.menu(for: event) { return menu }
            view = current.superview
        }
        return nil
    }

    /// 窗口里所有某种类型的视图。
    static func views<T: NSView>(of type: T.Type, in view: NSView) -> [T] {
        ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap { views(of: type, in: $0) }
    }

    // MARK: - 键盘

    enum Key {
        static let returnKey: UInt16 = 36
        static let escape: UInt16 = 53
        static let down: UInt16 = 125
        static let up: UInt16 = 126
    }

    static func keyEvent(_ keyCode: UInt16, characters: String, in window: NSWindow,
                         modifiers: NSEvent.ModifierFlags = []) -> NSEvent {
        NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                         timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                         context: nil, characters: characters, charactersIgnoringModifiers: characters,
                         isARepeat: false, keyCode: keyCode)!
    }

    /// 经 `NSApp.sendEvent` 发一个按键（本地按键监视器、字段编辑器都能收到）。
    static func press(_ keyCode: UInt16, characters: String = "", in window: NSWindow) async {
        let characters = characters.isEmpty ? defaultCharacters(keyCode) : characters
        NSApp.sendEvent(keyEvent(keyCode, characters: characters, in: window))
        await settle(60)
    }

    /// 把按键直接交给窗口的第一响应者（`NSWindow.sendEvent` 的 keyDown 路径）。宿主不在前台、测试窗口不是
    /// key window 时 `NSApp.sendEvent` 找不到目标，SwiftUI 的 `onKeyPress` / AppKit 表格的 ↑↓ 走这条。
    static func keyDown(_ keyCode: UInt16, characters: String = "", in window: NSWindow) async {
        let characters = characters.isEmpty ? defaultCharacters(keyCode) : characters
        window.sendEvent(keyEvent(keyCode, characters: characters, in: window))
        await settle(40)
    }

    /// 在文本框里按回车（字段编辑器的 `insertNewline:`，与真按 ↩ 同一条路径，不经输入法）。
    static func pressReturn(in field: NSTextField, in window: NSWindow) async {
        if field.currentEditor() == nil { window.makeFirstResponder(field) }
        (field.currentEditor() as? NSTextView)?.doCommand(by: #selector(NSResponder.insertNewline(_:)))
        await settle(80)
    }

    /// 视图里所有 AX 节点在窗口坐标里的矩形（`accessibilityFrame` 是屏幕坐标）。
    static func windowFrame(of node: Node, in window: NSWindow) -> NSRect? {
        // `NSButton` 报给 AX 的框四边各大 1pt；本身就是视图的直接量视图。
        if let view = node.object as? NSButton, view.window === window { return view.convert(view.bounds, to: nil) }
        guard let frame = node.object.value(forKey: "accessibilityFrame") as? NSRect, !frame.isEmpty else { return nil }
        return window.convertFromScreen(frame)
    }

    private static func defaultCharacters(_ keyCode: UInt16) -> String {
        switch keyCode {
        case Key.returnKey: "\r"
        case Key.escape: "\u{1B}"
        case Key.down: String(UnicodeScalar(NSDownArrowFunctionKey)!)
        case Key.up: String(UnicodeScalar(NSUpArrowFunctionKey)!)
        default: ""
        }
    }

    /// 聚焦文本框后逐字输入（已在编辑时接着往后打，不重新聚焦——重新聚焦会全选已有文字）。
    ///
    /// 字直接交给字段编辑器的 `insertText(_:replacementRange:)`（输入法提交文字时走的就是它），不合成
    /// 按键事件：按键会先过当前输入法，用户切到拼音等输入法时字母进了候选（marked text），文本框是空的。
    static func type(_ text: String, into field: NSTextField, in window: NSWindow) async {
        if field.currentEditor() == nil { window.makeFirstResponder(field) }
        guard let editor = field.currentEditor() as? NSTextView else {
            Issue.record("文本框没进入编辑状态：\(field)")
            return
        }
        for character in text {
            editor.insertText(String(character), replacementRange: NSRange(location: NSNotFound, length: 0))
        }
        await settle(60)
    }

    // MARK: - 鼠标

    /// 窗口坐标处的鼠标事件。直接交给视图的 `mouseDown(with:)` 等方法用，不经 `window.sendEvent`
    /// （宿主不在前台时 mouseDown 会被当成 first-mouse 吞掉，见类型注释）。
    static func mouseEvent(_ type: NSEvent.EventType, at locationInWindow: NSPoint, in window: NSWindow,
                           modifiers: NSEvent.ModifierFlags = [], clickCount: Int = 1) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: locationInWindow, modifierFlags: modifiers,
                           timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                           context: nil, eventNumber: 0, clickCount: clickCount, pressure: 1)!
    }

    /// 窗口坐标处点中的视图。
    static func hitView(at point: NSPoint, in window: NSWindow) -> NSView? {
        window.contentView.flatMap { $0.hitTest($0.superview?.convert(point, from: nil) ?? point) }
    }

    /// 在窗口坐标处点一下（按下 + 抬起，直接交给点中的视图）。
    static func click(at point: NSPoint, in window: NSWindow, modifiers: NSEvent.ModifierFlags = [], clickCount: Int = 1) {
        guard let view = hitView(at: point, in: window) else { return }
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: point, in: window, modifiers: modifiers, clickCount: clickCount))
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: point, in: window, modifiers: modifiers, clickCount: clickCount))
    }

    /// 在 `view` 里从 `points` 的第一个点按下、依次拖过其余各点、在最后一个点松开（都是视图坐标）。
    /// 只按一下就传一个点。
    static func drag(_ view: NSView, through points: [NSPoint], modifiers: NSEvent.ModifierFlags = []) {
        guard let window = view.window, let first = points.first else { return }
        let location = { (point: NSPoint) -> NSPoint in view.convert(point, to: nil) }
        view.mouseDown(with: mouseEvent(.leftMouseDown, at: location(first), in: window, modifiers: modifiers))
        for point in points.dropFirst() {
            view.mouseDragged(with: mouseEvent(.leftMouseDragged, at: location(point), in: window, modifiers: modifiers))
        }
        view.mouseUp(with: mouseEvent(.leftMouseUp, at: location(points.last ?? first), in: window, modifiers: modifiers))
    }

    // MARK: - 渲染与像素

    /// 在指定外观下把视图渲染成位图（离屏窗口也能画）。换外观后等一轮，SwiftUI 才按新的
    /// `colorScheme` 重建视图。
    static func render(_ view: NSView, appearance: NSAppearance.Name) async -> NSBitmapImageRep {
        view.window?.appearance = NSAppearance(named: appearance)
        await settle(200)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds)!
        view.cacheDisplay(in: view.bounds, to: rep)
        return rep
    }

    /// 亮度统计：每隔 `step` 像素采一点，只统计不透明像素。
    struct Luminance {
        /// 不透明像素占采样点的比例（视图有没有把自己画满）。
        var opaque: Double
        var mean: Double
        /// 亮度 > 0.85 的像素占不透明像素的比例。
        var bright: Double
        /// 亮度 < 0.2 的像素占不透明像素的比例。
        var dark: Double
    }

    static func luminance(_ rep: NSBitmapImageRep, step: Int = 3) -> Luminance {
        var samples = 0, opaque = 0, bright = 0, dark = 0
        var sum = 0.0
        for y in stride(from: 0, to: rep.pixelsHigh, by: step) {
            for x in stride(from: 0, to: rep.pixelsWide, by: step) {
                samples += 1
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.9 else { continue }
                opaque += 1
                let value = relativeLuminance(color)
                sum += value
                if value > 0.85 { bright += 1 }
                if value < 0.2 { dark += 1 }
            }
        }
        let count = Double(max(opaque, 1))
        return Luminance(opaque: Double(opaque) / Double(max(samples, 1)), mean: sum / count,
                         bright: Double(bright) / count, dark: Double(dark) / count)
    }

    /// sRGB 分量的加权亮度（不做线性化，够用来分深浅）。
    static func relativeLuminance(_ color: NSColor) -> Double {
        0.2126 * color.redComponent + 0.7152 * color.greenComponent + 0.0722 * color.blueComponent
    }

    /// 视图坐标（点）处的像素颜色。`flipped` 视图的 y 从上往下，位图也是从上往下。
    static func color(at point: NSPoint, in view: NSView, rep: NSBitmapImageRep) -> NSColor? {
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        let y = view.isFlipped ? point.y : view.bounds.height - point.y
        return rep.colorAt(x: Int(point.x * scale), y: Int(y * scale))?.usingColorSpace(.sRGB)
    }

    /// 动态颜色在某个外观下解析出的 sRGB 分量。
    static func resolve(_ color: NSColor, in appearance: NSAppearance.Name) -> NSColor {
        var resolved = color
        NSAppearance(named: appearance)!.performAsCurrentDrawingAppearance {
            resolved = NSColor(cgColor: color.cgColor)!.usingColorSpace(.sRGB)!
        }
        return resolved
    }
}
