import AppKit
import SwiftUI
import UDesignKit

/// 围栏代码：浅底圆角框里一段等宽文字，可选中；比框宽时横向滚动。
final class MarkdownCodeView: NSView {
    private let textView = MarkdownNSTextView.dequeue()
    /// 放得下时文字直接放在框里；放不下才要滚动视图（建它不便宜，多数代码块放得下）。
    private var scrollView: HorizontalScrollView?
    private static let padding = UD.Space.md
    private static let fill = NSColor(UD.uw03)

    init() {
        super.init(frame: .zero)
        wantsLayer = true
        layer?.cornerRadius = UD.Layout.wellRadius
        layer?.cornerCurve = .continuous
        layer?.masksToBounds = true
        addSubview(textView)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    override var isFlipped: Bool { true }
    override var wantsUpdateLayer: Bool { true }

    override func updateLayer() {
        effectiveAppearance.performAsCurrentDrawingAppearance { layer?.backgroundColor = Self.fill.cgColor }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    func show(_ text: String) {
        textView.apply(.init(source: text, style: .code, linkColor: AccentNSPalette.resolve().ink))
        needsLayout = true
    }

    var naturalSize: CGSize {
        let size = textView.fittingSize(width: nil)
        return CGSize(width: size.width + Self.padding * 2, height: size.height + Self.padding * 2)
    }

    override func layout() {
        super.layout()
        let natural = naturalSize
        let frame = NSRect(x: Self.padding, y: Self.padding, width: natural.width - Self.padding * 2, height: natural.height - Self.padding * 2)
        if natural.width <= bounds.width {
            if let scrollView {
                addSubview(textView)
                scrollView.removeFromSuperview()
                self.scrollView = nil
            }
            textView.frame = NSRect(origin: frame.origin, size: NSSize(width: bounds.width - Self.padding * 2, height: frame.height))
        } else {
            let scrollView = self.scrollView ?? makeScrollView()
            scrollView.frame = bounds
            scrollView.documentView?.frame = NSRect(origin: .zero, size: NSSize(width: natural.width, height: bounds.height))
            textView.frame = frame
        }
    }

    private func makeScrollView() -> HorizontalScrollView {
        let scrollView = HorizontalScrollView()
        scrollView.drawsBackground = false
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.verticalScrollElasticity = .none
        let document = FlippedView()
        document.addSubview(textView)
        scrollView.documentView = document
        addSubview(scrollView)
        self.scrollView = scrollView
        return scrollView
    }

    private final class FlippedView: NSView {
        override var isFlipped: Bool { true }
    }

    /// 用完把文本视图还回去；之后这个视图不再用。
    func recycle() {
        textView.removeFromSuperview()
        textView.enqueue()
    }
}

/// 只管横向的滚动视图：竖着滑交给外面的页面滚动。方向在一次手势开始时定，惯性阶段跟着它走。
class HorizontalScrollView: OverlayScrollView {
    private var forwards = false

    override func scrollWheel(with event: NSEvent) {
        let isLegacyWheel = event.phase.isEmpty && event.momentumPhase.isEmpty
        if event.phase.contains(.began) || event.phase.contains(.mayBegin) || isLegacyWheel || (event.phase.contains(.changed) && undecided) {
            let vertical = abs(event.scrollingDeltaY), horizontal = abs(event.scrollingDeltaX)
            undecided = vertical == 0 && horizontal == 0
            forwards = vertical >= horizontal
        }
        if forwards { nextResponder?.scrollWheel(with: event) } else { super.scrollWheel(with: event) }
    }

    /// 手势刚按下、还没有位移。
    private var undecided = false
}
