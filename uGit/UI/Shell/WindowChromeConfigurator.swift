import AppKit
import SwiftUI
import UAppKitBridge

/// 自绘标题栏窗口（主窗口、清理窗口）的 `NSWindow` 设置：不开整窗背景拖拽、不参与系统窗口标签、红绿灯在自绘标题栏里垂直居中。
///
/// - macOS 26 上 `isMovableByWindowBackground` 是个「兜底手势」：按点上没有存活到位移阶段的手势时，
///   鼠标一动就拖窗口，会和列表拖选、分栏拖拽抢事件（uTable `UTableWindowChrome` / uTerm 同款结论）。
///   移窗只由标题栏上的 `WindowDragGesture` 承担。
/// - 系统标签栏画在标题栏下方，而 uGit 的标题栏是自绘的、内容铺满整窗，合并成标签后标签栏会压在内容区上
///   （导航轨顶端、内容卡片被挡）。GitHub Desktop 也没有标签；多仓库靠多窗口 + ⌘K（同 uTerm）。
///   进程级的 `NSWindow.allowsAutomaticWindowTabbing = false` 在 `UGitApp.init` 里设，这里再按窗口兜底。
/// - 红绿灯：系统按自己的标题栏高度摆放，和 `TitleBar.height` 不一致时偏上。照 uTable
///   `UTableTrafficLightCenterer` 把三个按钮的中心挪到自绘标题栏的垂直中线上；AppKit 在改窗口大小、
///   切 key、退出全屏时会把按钮摆回去，所以监听这些时机和按钮自身的 frame 重新套用（已居中时不动）。
/// - 窗口列表（`listsInWindowsMenu`）：SwiftUI 的单例 `Window` 场景把自己的 NSWindow 标成
///   `isExcludedFromWindowsMenu = true`，改在「窗口」菜单里放一条「打开它」的命令（2026-11-23 在测试宿主里读到的，
///   见 `CleanupWindowChromeTests`）。于是窗口开着时 Dock 右键菜单和「窗口」菜单的窗口列表里都没有它。
///   这类窗口要传 `true`：取消排除并补进窗口列表；场景那边配 `.commandsRemoved()` 去掉那条打开命令，免得同名两条。
struct WindowChromeConfigurator: NSViewRepresentable {
    var listsInWindowsMenu = false

    func makeNSView(context: Context) -> NSView {
        let view = ProbeView(frame: .zero)
        view.listsInWindowsMenu = listsInWindowsMenu
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    final class ProbeView: NSView {
        private var centerer: TrafficLightCenterer?
        var listsInWindowsMenu = false
        private var keyObserver: NSObjectProtocol?

        /// 当窗口的初始第一响应者：否则窗口第一次成为 key 时焦点进了 SwiftUI 的 hosting view，再被转给第一个
        /// 可聚焦控件——更改页的提交标题框，一打开就是输入态。它自己不处理按键，事件照常沿响应链上传。
        override var acceptsFirstResponder: Bool { true }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.isMovableByWindowBackground = false
            window.titlebarSeparatorStyle = .none
            window.tabbingMode = .disallowed
            // SwiftUI 默认把整个 NSHostingView 设成初始第一响应者，它拿到焦点后会转给里面第一个可聚焦的控件。
            window.initialFirstResponder = self
            if centerer?.window !== window {
                centerer = TrafficLightCenterer(window: window, barHeight: WindowChromeMetrics.titleBarHeight)
            }
            if listsInWindowsMenu {
                listInWindowsMenu(window)
                // SwiftUI 更新场景时可能把标记写回去：成为 key 时再核一次（已在列表里就不动）。
                if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
                keyObserver = NotificationCenter.default.addObserver(forName: NSWindow.didBecomeKeyNotification, object: window,
                                                                     queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated {
                        guard let window = self?.window else { return }
                        self?.listInWindowsMenu(window)
                    }
                }
            }
        }

        private func listInWindowsMenu(_ window: NSWindow) {
            guard window.isExcludedFromWindowsMenu else { return }
            window.isExcludedFromWindowsMenu = false
            // 窗口已经排到前面了：AppKit 只在排入时登记窗口列表，这里补登一次（同一个窗口不会重复）。
            if window.isVisible { NSApp.addWindowsItem(window, title: window.title, filename: false) }
        }

        isolated deinit {
            if let keyObserver { NotificationCenter.default.removeObserver(keyObserver) }
        }
    }
}

extension View {
    /// 自绘标题栏窗口的根视图外壳：`WindowChromeConfigurator` + 把系统标题栏带从拖动区摘掉（`TitlebarDragRegion`，
    /// 只让自绘标题栏的 `WindowDragGesture` 移窗，见 WindowMoveFix.swift）。
    ///
    /// 要挂在所有铺满窗口的 `.background` 外层；场景那边配 `.windowStyle(.hiddenTitleBar)`，内容 `.ignoresSafeArea()`
    /// 顶到窗口上沿，第一行放 `WindowTitleBar`。
    func customWindowChrome(listsInWindowsMenu: Bool = false) -> some View {
        background(WindowChromeConfigurator(listsInWindowsMenu: listsInWindowsMenu))
            .modifier(TitlebarDragRegion())
    }
}

/// 把红绿灯的中心放到高 `barHeight` 的自绘标题栏中线上（全屏时不动：按钮在自动显隐的浮层里）。
@MainActor
final class TrafficLightCenterer {
    private static let buttonTypes: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    private(set) weak var window: NSWindow?
    private let barHeight: CGFloat
    private var observers: [NSObjectProtocol] = []

    init(window: NSWindow, barHeight: CGFloat) {
        self.window = window
        self.barHeight = barHeight
        apply()
        let center = NotificationCenter.default
        for name in [NSWindow.didResizeNotification, NSWindow.didBecomeKeyNotification, NSWindow.didExitFullScreenNotification] {
            observers.append(center.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            })
        }
        for type in Self.buttonTypes {
            guard let button = window.standardWindowButton(type) else { continue }
            button.postsFrameChangedNotifications = true
            observers.append(center.addObserver(forName: NSView.frameDidChangeNotification, object: button, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            })
        }
    }

    isolated deinit {
        observers.forEach(NotificationCenter.default.removeObserver)
    }

    func apply() {
        guard let window, !window.styleMask.contains(.fullScreen) else { return }
        for type in Self.buttonTypes {
            guard let button = window.standardWindowButton(type), let container = button.superview,
                  container.bounds.height < 80 else { continue }  // 不是标准标题栏容器就不动，免得算到窗口中间
            // 标题栏容器贴着窗口顶边：从顶边往下 (barHeight - 按钮高) / 2 处放按钮。
            let fromTop = (barHeight - button.frame.height) / 2
            let target = container.isFlipped ? fromTop : container.bounds.height - fromTop - button.frame.height
            if abs(button.frame.origin.y - target) > 0.5 {
                button.setFrameOrigin(NSPoint(x: button.frame.origin.x, y: target))
            }
        }
    }
}
