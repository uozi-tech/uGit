import AppKit

/// 全应用的滚动条一律 overlay（滚动时浮现、浮在内容上）——ux-lessons U18 / B5，与 uTable 一致。
///
/// 系统「显示滚动条：根据鼠标或触控板自动」在判断接着普通鼠标时会切成传统滚动条：常驻一条轨道，还从可视区
/// 里实扣 15–17pt，列宽取 `contentSize.width` 的表右侧内容被压到滚动条下面。逐个 scroll view 去钉要覆盖
/// SwiftUI `ScrollView` / `TextEditor`、原生表、diff 和 uAppKit 组件，漏一个就露一条。
///
/// `NSScroller.preferredScrollerStyle` 读的是 `AppleShowScrollBars`，参数域（`-AppleShowScrollBars
/// WhenScrolling` 那一层）优先级最高，所以在创建任何窗口之前往**进程内的**参数域写一份就够了：所有 scroll
/// view 的默认样式都是 overlay，系统偏好再变时 AppKit 重读到的也还是它。不写进用户的偏好文件。
enum OverlayScrollers {
    static let value = "WhenScrolling"

    static func install(into defaults: UserDefaults = .standard) {
        var arguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
        arguments[DefaultsKey.appleShowScrollBars] = value
        defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }
}

/// 自建的 AppKit 滚动视图（提交表格、diff）：`scrollerStyle` 钉死 overlay，setter 也拦住——系统偏好一变，
/// AppKit 会主动往每个 `NSScrollView` 回写 `scrollerStyle`，不拦的话跑着跑着就又变回 legacy（照 uTable
/// `SidebarNativeScrollView`）。
class OverlayScrollView: NSScrollView {
    override var scrollerStyle: NSScroller.Style {
        get { .overlay }
        set { super.scrollerStyle = .overlay }
    }

    /// 钉死的内边距（`pinContentInsets` 设过才有）。
    private(set) var pinnedInsets: NSEdgeInsets?
    private var screenObservers: [NSObjectProtocol] = []
    private weak var observedWindow: NSWindow?

    /// 内边距由调用方定死，不让 AppKit 按窗口自动算。
    ///
    /// `automaticallyAdjustsContentInsets` 默认开着：AppKit 按窗口的 `contentLayoutRect`（全尺寸内容 + 透明标题栏时
    /// 就是标题栏以下）给滚动视图算内边距，并且**走 `contentInsets` 的 setter 覆盖**调用方设的值——挂上窗口、改窗口
    /// 尺寸、进出全屏都会重算一遍（2026-11-18 在测试宿主里逐次记录过：显式设的 `bottom: 6` 挂上窗口就被改写成 0）。
    /// 表格顶边一旦落进 AppKit 认为的「标题栏 / 窗口铬」区域（换屏、改分辨率后窗口铬变化），表格内容就被平白下推一截。
    /// 自己的 SwiftUI 布局已经避开了标题栏，这里一律关掉。
    ///
    /// 列表类视图应传全 0：内边距那一条归滚动视图自己——滚动时压在里面的行照样画出来，命中却落到滚动视图或 AppKit
    /// 为它插的边缘效果层（`NSVisualEffectView`）上，点不到（2026-11-18 实测）。末行下的留白交给文档视图自己的高度
    /// （`CommitTable` / `GraphTable` 的 `bottomPadding`）。
    func pinContentInsets(_ insets: NSEdgeInsets) {
        automaticallyAdjustsContentInsets = false
        pinnedInsets = insets
        contentInsets = insets
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window !== observedWindow else { return }
        screenObservers.forEach(NotificationCenter.default.removeObserver)
        screenObservers = []
        observedWindow = window
        guard let window else { return }
        // 换屏、改分辨率 / 缩放倍率、系统挪动窗口之后：按钉死的内边距重新铺一遍 clip view 与滚动条，
        // 表格的跟踪区按新几何重装（不等 AppKit 自己想起来）。
        let center = NotificationCenter.default
        let handler: @Sendable (Notification) -> Void = { [weak self] _ in
            MainActor.assumeIsolated { self?.screenGeometryDidChange() }
        }
        screenObservers = [
            center.addObserver(forName: NSWindow.didChangeScreenNotification, object: window, queue: .main, using: handler),
            center.addObserver(forName: NSWindow.didChangeBackingPropertiesNotification, object: window, queue: .main, using: handler),
            center.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main, using: handler),
        ]
    }

    /// 屏幕参数变化后的重排（测试也经此驱动）。
    func screenGeometryDidChange() {
        if let pinnedInsets, !NSEdgeInsetsEqual(contentInsets, pinnedInsets) || automaticallyAdjustsContentInsets {
            automaticallyAdjustsContentInsets = false
            contentInsets = pinnedInsets
        }
        tile()
        reflectScrolledClipView(contentView)
        documentView?.updateTrackingAreas()
    }

    isolated deinit {
        screenObservers.forEach(NotificationCenter.default.removeObserver)
    }
}
