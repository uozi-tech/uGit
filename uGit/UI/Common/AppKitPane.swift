import AppKit
import SwiftUI
import UDesignKit

/// 把一块 AppKit 界面铺进还是 SwiftUI 的外壳：填满给它的地方，SwiftUI 不量它的内容。只建一次，之后靠 `UDObservation` 跟着模型走。
///
/// 要换对象重建（换了仓库）时在外面挂 `.id(…)`；由 SwiftUI 算好的值经 `update` 送进去。
///
/// 放在 `LayoutBarrier` 里：里面任何一处约束变动（表格滚动时每一行换位置都算）都会让 SwiftUI 认为这块的尺寸可能变了，
/// 不隔开的话整个窗口会跟着重新量一遍，滚动每一帧都多付这笔。
struct AppKitPane<Content: NSView>: View {
    let make: () -> Content
    var update: (Content) -> Void = { _ in }

    var body: some View {
        LayoutBarrier { AppKitPaneHost(make: make, update: update) }
    }
}

private struct AppKitPaneHost<Content: NSView>: NSViewRepresentable {
    let make: () -> Content
    let update: (Content) -> Void

    func makeNSView(context: Context) -> Content { make() }
    func updateNSView(_ view: Content, context: Context) {
        // 切到别的页时这一页保活着：藏起整块，里面的表格和输入框才不会继续占光标、悬停。
        view.applyScreenHidden(context.environment.appKitScreenHidden)
        update(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Content, context: Context) -> CGSize? {
        proposal.replacingUnspecifiedDimensions()
    }
}

/// 放进 SwiftUI 一行里的单个 AppKit 控件：按自己的内容大小排，内容变了跟着变；放不下时缩到给它的宽度。
///
/// `update` 在 SwiftUI 重算时调用，把环境值这类 AppKit 观察不到的东西送进去。
struct AppKitIntrinsic<Content: NSView>: NSViewRepresentable {
    let make: () -> Content
    var update: (Content) -> Void = { _ in }

    func makeNSView(context: Context) -> Content { make() }
    func updateNSView(_ view: Content, context: Context) {
        // 切到别的页时这一页保活着：藏起整块，里面的表格和输入框才不会继续占光标、悬停。
        view.applyScreenHidden(context.environment.appKitScreenHidden)
        update(view)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Content, context: Context) -> CGSize? {
        let ideal = nsView.fittingSize
        return CGSize(width: min(ideal.width, proposal.width ?? ideal.width), height: ideal.height)
    }
}

/// 铺满宽度、高度贴内容的一块（页头、信息区）。
struct AppKitBlock<Content: BlockView>: NSViewRepresentable {
    let make: () -> Content
    /// 不给的，内容只由它自己观察模型来变（变了自己调 `heightChanged()`），SwiftUI 更新时不用重新量。
    var update: ((Content) -> Void)?

    func makeNSView(context: Context) -> Content { make() }

    func updateNSView(_ view: Content, context: Context) {
        let hidden = context.environment.appKitScreenHidden
        view.applyScreenHidden(hidden)
        update?(view)
        view.setScreenHidden(hidden, mayHaveChanged: update != nil)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: Content, context: Context) -> CGSize? {
        let width = min(max(proposal.width ?? 400, 1), 10_000)
        return CGSize(width: width, height: nsView.height(for: width))
    }
}

/// `AppKitBlock` 的内容。自己观察模型、内容变了时调 `heightChanged()`，SwiftUI 才会重新量高度。
///
/// 量高度要改约束、排一次版，而约束一动 SwiftUI 就会再来量（一轮里会试好几个宽度）：量过的每个宽度都要记住，
/// 不然在窗口布局里来回触发，直到 AppKit 抛「Update Constraints 次数过多」。里面不能直接套 `NSHostingView`：SwiftUI 量高度的途中再排另一棵
/// SwiftUI 会崩（AttributeGraph 断言）；非用不可时用 `DeferredHostingView`。
class BlockView: NSView {
    private var measured: [CGFloat: CGFloat] = [:]
    /// 真正排版量过几次（测试用它守着「不来回触发」）。
    private(set) final var measureCount = 0

    /// 正在量高度（SwiftUI 的更新还没结束）。
    fileprivate(set) static var isMeasuring = false

    /// 所在的页切走了：看不见，不用量。
    private var isScreenHidden = false
    private var lastHeight: CGFloat?
    /// 切走期间 SwiftUI 来问过、拿旧高度应付了：它会记住，切回来要主动叫它重新问。
    private var servedStaleHeight = false

    final func forgetHeight() { measured = [:] }

    /// SwiftUI 每更新一次都要来说一声。切走的页沿用上次的高度（切页时整页的块都会被更新一遍，挨个重新量要多花几毫秒），切回来再量。
    fileprivate final func setScreenHidden(_ hidden: Bool, mayHaveChanged: Bool) {
        isScreenHidden = hidden
        guard !hidden else { return }
        if mayHaveChanged { forgetHeight() }
        if servedStaleHeight {
            servedStaleHeight = false
            heightChanged()
        }
    }

    /// 内容变了，高度可能跟着变：忘掉量过的，叫 SwiftUI 重新问。
    ///
    /// 不接管 `invalidateIntrinsicContentSize()`：挂上窗口、换外观时 AppKit 自己也会调它，内容没变，不必重新量。
    final func heightChanged() {
        measured = [:]
        invalidateIntrinsicContentSize()
    }

    /// 量之前按这个宽度把内容调好（要不要显示「展开」、滚动区多高）；真正排版时也会按实际宽度再调一次。
    func adapt(to width: CGFloat) {}

    override func layout() {
        if bounds.width > 0 { adapt(to: bounds.width) }
        super.layout()
    }

    final func height(for width: CGFloat) -> CGFloat {
        if let height = measured[width] { return height }
        if isScreenHidden, let lastHeight {
            servedStaleHeight = true
            return lastHeight
        }
        measureCount += 1
        let wasMeasuring = Self.isMeasuring
        Self.isMeasuring = true
        defer { Self.isMeasuring = wasMeasuring }
        adapt(to: width)
        // 折行的文字要先知道宽度才算得出高度。
        let limit = widthAnchor.constraint(equalToConstant: width)
        limit.priority = .defaultHigh
        limit.isActive = true
        setFrameSize(NSSize(width: width, height: max(frame.height, 1)))
        layoutSubtreeIfNeeded()
        let height = fittingSize.height
        limit.isActive = false
        measured[width] = height
        lastHeight = height
        return height
    }
}

/// 放在 `BlockView` 里的 SwiftUI 内容：量高度时不排版，等这一轮更新结束再排。大小由外面给。
final class DeferredHostingView<Content: View>: NSHostingView<Content> {
    required init(rootView: Content) {
        super.init(rootView: rootView)
        sizingOptions = []
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layout() {
        guard BlockView.isMeasuring else { return super.layout() }
        DispatchQueue.main.async { [weak self] in self?.needsLayout = true }
    }
}

/// 整块可点的区域（图标 + 两行字），读屏里是一个按钮。
final class PressableView: NSView {
    var onPress: (() -> Void)?

    /// 悬停底色比内容左右各多出多少；nil 时没有悬停底色。
    private let hoverOutset: CGFloat?
    private var isHovering = false { didSet { if isHovering != oldValue { needsDisplay = true } } }
    private var hoverArea: NSTrackingArea?

    init(_ content: NSView, hoverOutset: CGFloat? = nil) {
        self.hoverOutset = hoverOutset
        super.init(frame: .zero)
        clipsToBounds = false
        pin(content)
        setAccessibilityElement(true)
        setAccessibilityRole(.button)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        guard hoverOutset != nil else { return }
        if hoverArea == nil {
            let area = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeInActiveApp, .inVisibleRect], owner: self)
            addTrackingArea(area)
            hoverArea = area
        }
        // 滚动把这一行从指针下挪走时收不到 exited。
        if isHovering, let window, !visibleRect.contains(convert(window.mouseLocationOutsideOfEventStream, from: nil)) { isHovering = false }
    }

    override func mouseEntered(with event: NSEvent) { isHovering = true }
    override func mouseExited(with event: NSEvent) { isHovering = false }

    override func viewDidHide() {
        super.viewDidHide()
        isHovering = false
    }

    override func draw(_ dirtyRect: NSRect) {
        guard isHovering, let hoverOutset else { return }
        UDNSColor.rowHover.setFill()
        NSBezierPath(roundedRect: bounds.insetBy(dx: -hoverOutset, dy: 0), xRadius: UD.Radius.sm, yRadius: UD.Radius.sm).fill()
    }

    override func hitTest(_ point: NSPoint) -> NSView? { frame.contains(point) ? self : nil }
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {}
    override func mouseUp(with event: NSEvent) { if bounds.contains(convert(event.locationInWindow, from: nil)) { onPress?() } }
    override func accessibilityChildren() -> [Any]? { [] }

    override func accessibilityPerformPress() -> Bool {
        onPress?()
        return onPress != nil
    }
}

/// 一排放不下就换行的小控件（芯片）。高度跟着宽度算。
final class FlowView: NSView {
    var views: [NSView] = [] {
        didSet {
            oldValue.forEach { $0.removeFromSuperview() }
            views.forEach(addSubview)
            arrange()
        }
    }

    private let spacing: CGFloat
    private lazy var height = heightAnchor.constraint(equalToConstant: 0)

    init(spacing: CGFloat) {
        self.spacing = spacing
        super.init(frame: .zero)
        height.isActive = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var isFlipped: Bool { true }

    override func layout() {
        super.layout()
        arrange()
    }

    private func arrange() {
        guard bounds.width > 0 else { return }
        var origin = NSPoint.zero, rowHeight: CGFloat = 0
        for view in views {
            let size = view.fittingSize, width = min(size.width, bounds.width)
            if origin.x > 0, origin.x + width > bounds.width { origin = NSPoint(x: 0, y: origin.y + rowHeight + spacing); rowHeight = 0 }
            view.frame = NSRect(origin: origin, size: NSSize(width: width, height: size.height))
            origin.x += width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        let total = origin.y + rowHeight
        if height.constant != total { height.constant = total }
    }
}

/// 从上往下滚的一页：内容和可视区等宽，高度贴内容。
final class ScrollPageView: OverlayScrollView {
    init(_ content: NSView, inset: CGFloat) {
        super.init(frame: .zero)
        drawsBackground = false
        hasVerticalScroller = true
        autohidesScrollers = true
        pinContentInsets(NSEdgeInsetsZero)
        let page = FlippedView()
        page.translatesAutoresizingMaskIntoConstraints = false
        page.pin(content, inset: inset)
        documentView = page
        NSLayoutConstraint.activate([
            page.leadingAnchor.constraint(equalTo: contentView.leadingAnchor), page.topAnchor.constraint(equalTo: contentView.topAnchor),
            page.widthAnchor.constraint(equalTo: contentView.widthAnchor),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}

/// 1pt 分隔线；粗细由约束给。
final class BorderLineView: NSView {
    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.border.setFill()
        bounds.fill()
    }
}

/// 一圈细边框住的内容（代替铺灰底的凹槽）。
final class BorderBoxView: NSView {
    init(_ content: NSView, inset: CGFloat = UD.Space.md) {
        super.init(frame: .zero)
        pin(content, inset: inset)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        UDNSColor.border.setStroke()
        NSBezierPath(roundedRect: bounds.insetBy(dx: 0.5, dy: 0.5), xRadius: UD.Radius.md, yRadius: UD.Radius.md).stroke()
    }
}

/// 滚动区的文档视图：从顶上往下排。
final class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

extension UDLabel {
    /// VoiceOver 按标题跳转时能停在这里（文字控件的无障碍元素是它的 cell）。
    func markAsHeading() {
        cell?.setAccessibilityRole(NSAccessibility.Role(rawValue: "AXHeading"))
        cell?.setAccessibilityLabel(text)
    }
}

/// 列表栏：40 高的标题行（没有标题时只留一点空）、几块附加内容（过滤框、摘要条），下面是列表或居中提示，填满余下的高度。
final class ListColumnView: NSView {
    private let content = NSView()
    private var shownKey: AnyHashable?

    /// - Parameter blocks: 标题行和列表之间的内容，左右各缩进 `UD.Space.md`；`isHidden` 的不占位。
    init(header: [NSView], blocks: [NSView]) {
        super.init(frame: .zero)
        let title = UDDialogStack.row(header, spacing: UD.Space.xs)
        let column = NSStackView(views: [title] + blocks + [content])
        column.orientation = .vertical
        column.alignment = .leading
        column.distribution = .fill
        column.spacing = 0
        for block in blocks { column.setCustomSpacing(UD.Space.sm, after: block) }
        content.setContentHuggingPriority(.init(1), for: .vertical)
        pin(column)
        func indent(_ view: NSView, _ inset: CGFloat) -> [NSLayoutConstraint] {
            [view.leadingAnchor.constraint(equalTo: leadingAnchor, constant: inset), view.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -inset)]
        }
        NSLayoutConstraint.activate([title.heightAnchor.constraint(equalToConstant: header.isEmpty ? UD.Space.md : 40), content.widthAnchor.constraint(equalTo: widthAnchor)]
            + indent(title, UD.Space.lg) + blocks.flatMap { indent($0, UD.Space.md) })
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    /// 换下面的内容；`key` 没变就不重建。
    func show(_ key: AnyHashable, make: () -> NSView) {
        guard key != shownKey else { return }
        shownKey = key
        content.subviews.forEach { $0.removeFromSuperview() }
        content.pin(make())
    }

    /// 还是 SwiftUI 的列表（`NativeList`）。
    func showList(_ list: some View) {
        show("list") {
            let host = NSHostingView(rootView: LayoutBarrier { list })
            host.sizingOptions = []
            return host
        }
    }

    /// 分支、储藏这类列表共用：引用还没读到时显示载入中，读失败时给原因和「重试」。已经读到返回 `false`。
    func showRefsPlaceholder(_ repository: RepositoryModel) -> Bool {
        guard !repository.refsLoaded else { return false }
        if let error = repository.refsError {
            show(["failed", error]) {
                PlaceholderView(symbol: "exclamationmark.triangle", symbolColor: UDNSColor.danger, title: error, titleColor: UDNSColor.text2,
                                button: UDButtonView(String(localized: "重试"), style: .secondary, height: 28) { repository.refreshNow() })
            }
        } else {
            show("loading") { PlaceholderView(symbol: nil, title: String(localized: "正在载入…")) }
        }
        return true
    }
}

/// 栏里没内容时居中的一块：符号（或转子）、一两句话、附加内容（`extras`）、可选按钮。
final class PlaceholderView: NSView {
    init(symbol: String?, symbolColor: NSColor = UDNSColor.text4, title: String, titleStyle: UDTextStyle = .note, titleColor: NSColor = UDNSColor.text3, detail: String? = nil,
         extras: [NSView] = [], button: UDButtonView? = nil) {
        super.init(frame: .zero)
        let mark: NSView
        if let symbol {
            mark = UDSymbolView(symbol, size: 26, weight: .light, color: symbolColor)
        } else {
            let spinner = NSProgressIndicator()
            spinner.style = .spinning
            spinner.controlSize = .small
            spinner.startAnimation(nil)
            mark = spinner
        }
        func label(_ text: String, _ style: UDTextStyle, _ color: NSColor) -> UDLabel {
            let label = UDLabel(text, style: style, color: color)
            label.alignment = .center
            return label
        }
        let stack = NSStackView(views: [mark, label(title, titleStyle, titleColor)] + (detail.map { [label($0, .label, UDNSColor.text4)] } ?? []) + extras + (button.map { [$0] } ?? []))
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = UD.Space.sm
        stack.translatesAutoresizingMaskIntoConstraints = false
        addSubview(stack)
        NSLayoutConstraint.activate([
            stack.centerXAnchor.constraint(equalTo: centerXAnchor), stack.centerYAnchor.constraint(equalTo: centerYAnchor),
            stack.leadingAnchor.constraint(greaterThanOrEqualTo: leadingAnchor, constant: UD.Space.xl),
            stack.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -UD.Space.xl),
            stack.widthAnchor.constraint(lessThanOrEqualToConstant: 480),
        ])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
}
