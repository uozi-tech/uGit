import AppKit
import CoreImage
import UDesignKit

/// 图片 diff：上面是画布（自绘，`DiffImageCanvasView`），下面是两侧的尺寸 / 大小，滑动与叠加模式
/// 多一条滑块。四种看法照 GitHub Desktop：并排、滑动、叠加、差异。只有一侧（新增 / 删除）时只画那一侧。
final class DiffImagePaneView: NSView {
    private let canvas = DiffImageCanvasView(frame: .zero)
    private let old = DiffImageInfoView(title: String(localized: "旧"), tint: UDNSColor.danger)
    private let new = DiffImageInfoView(title: String(localized: "新"), tint: UDNSColor.success)
    private let delta = UDLabel(style: .metric, lines: 1)
    private let slider = UDSliderView(value: 0.5)
    private var pair: DiffImagePair?
    private var mode = DiffImageMode.twoUp
    private var fraction = 0.5

    init() {
        super.init(frame: .zero)
        slider.widthAnchor.constraint(equalToConstant: 180).isActive = true
        delta.setContentCompressionResistancePriority(.init(489), for: .horizontal)
        let footer = NSView()
        footer.heightAnchor.constraint(equalToConstant: 36).isActive = true
        footer.pin(UDDialogStack.row([old, new, delta, UDDialogStack.spacer(), slider], spacing: UD.Space.lg), vertical: 0, horizontal: UD.Space.md)
        canvas.setContentHuggingPriority(.init(1), for: .vertical)
        pin(UDDialogStack.group([canvas, HairlineView(), footer], spacing: 0))
        slider.onChange = { [weak self] in self?.setFraction($0) }
        canvas.onFractionChange = { [weak self] in self?.setFraction($0) }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ pair: DiffImagePair, mode: DiffImageMode) {
        let isAnother = self.pair?.id != pair.id
        self.pair = pair
        self.mode = pair.old?.decoded == true && pair.new?.decoded == true ? mode : .twoUp
        slider.isHidden = self.mode != .swipe && self.mode != .onionSkin
        slider.setAccessibilityLabel(self.mode == .swipe ? String(localized: "分割位置") : String(localized: "新图不透明度"))
        if isAnother {
            old.show(pair.old)
            new.show(pair.new)
            let bytes = pair.byteDelta ?? 0
            delta.isHidden = bytes == 0
            delta.text = bytes > 0 ? "+\(UFormat.bytes(bytes))" : "−\(UFormat.bytes(-bytes))"
            delta.color = bytes > 0 ? UDNSColor.success : UDNSColor.danger
        }
        setFraction(fraction)
    }

    private func setFraction(_ value: Double) {
        fraction = min(max(value, 0), 1)
        slider.value = fraction
        if let pair { canvas.set(pair: pair, mode: mode, fraction: CGFloat(fraction)) }
    }
}

/// 一侧的「● 旧 120 × 80 3 KB」。
private final class DiffImageInfoView: NSView {
    private let title: String
    private let size = UDLabel(style: .metric, color: UDNSColor.text2, lines: 1, yieldsWidth: true)
    private let bytes = UDLabel(style: .metric, color: UDNSColor.text3, lines: 1, yieldsWidth: true)

    init(title: String, tint: NSColor) {
        self.title = title
        super.init(frame: .zero)
        let name = UDLabel(title, style: UDTextStyle(size: 11.5, line: 16, weight: .medium), color: UDNSColor.text2, lines: 1)
        pin(UDDialogStack.row([UDStatusDotView(color: tint, diameter: 6), name, size, bytes], spacing: 5))
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityChildren([])
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func show(_ side: DiffImageSide?) {
        if let side {
            size.text = side.decoded ? "\(side.pixelWidth) × \(side.pixelHeight)" : String(localized: "无法解码")
            bytes.text = UFormat.bytes(side.byteCount)
        } else {
            size.text = String(localized: "无")
            bytes.text = ""
        }
        bytes.isHidden = side == nil
        setAccessibilityLabel([title, size.text, bytes.text].filter { !$0.isEmpty }.joined(separator: " "))
    }
}

/// 图片 diff 的画布：棋盘格底 + 按模式画新旧两图（同一缩放比例，尺寸变化看得出来）。差异图用 Core Image
/// 的 difference 混合算一次后缓存，不在 SwiftUI body 里建任何图像处理对象。
final class DiffImageCanvasView: NSView {
    private(set) var pair: DiffImagePair?
    private(set) var mode: DiffImageMode = .twoUp
    private(set) var fraction: CGFloat = 0.5
    var onFractionChange: ((Double) -> Void)?

    /// 差异图缓存（按图片对 id）。
    private var differenceCache: (id: UUID, image: CGImage)?
    /// 累计算过几次差异图（测试用：切模式 / 重画不该重复算）。
    private(set) var differenceRenderCount = 0
    private static let ciContext = CIContext(options: [.cacheIntermediates: false])
    private static let gap: CGFloat = 16
    private static let checker: CGFloat = 8
    /// 滑动模式的分割线是强调色：强调色变了要重画。
    private var accentObserver: AccentChangeObserver?

    override var isFlipped: Bool { true }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        layerContentsRedrawPolicy = .onSetNeedsDisplay
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func set(pair: DiffImagePair, mode: DiffImageMode, fraction: CGFloat) {
        let changed = self.pair?.id != pair.id || self.mode != mode || self.fraction != fraction
        self.pair = pair
        self.mode = mode
        self.fraction = min(max(fraction, 0), 1)
        if changed { needsDisplay = true }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        if accentObserver == nil {
            accentObserver = AccentChangeObserver { [weak self] in self?.needsDisplay = true }
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    // MARK: 几何

    /// 两图共用的缩放：较大的那张放得下，不放大超过 1:1（像素按点画）。
    private func scale(for size: CGSize, in area: CGSize) -> CGFloat {
        guard size.width > 0, size.height > 0 else { return 1 }
        return min(1, area.width / size.width, area.height / size.height)
    }

    private static func pointSize(_ side: DiffImageSide?) -> CGSize {
        guard let side, side.decoded else { return .zero }
        return CGSize(width: side.pixelWidth, height: side.pixelHeight)
    }

    /// 单画面模式（滑动 / 叠加 / 差异）里两图共用的外框（居中），以及各自的矩形（左上对齐）。
    func overlayRects() -> (frame: CGRect, old: CGRect, new: CGRect) {
        let area = bounds.insetBy(dx: Self.gap, dy: Self.gap)
        let old = Self.pointSize(pair?.old)
        let new = Self.pointSize(pair?.new)
        let union = CGSize(width: max(old.width, new.width), height: max(old.height, new.height))
        let s = scale(for: union, in: area.size)
        let frame = CGRect(x: area.midX - union.width * s / 2, y: area.midY - union.height * s / 2,
                           width: union.width * s, height: union.height * s).integral
        return (frame,
                CGRect(x: frame.minX, y: frame.minY, width: old.width * s, height: old.height * s),
                CGRect(x: frame.minX, y: frame.minY, width: new.width * s, height: new.height * s))
    }

    /// 并排模式：左旧右新各占一半，同一缩放。
    func twoUpRects() -> (old: CGRect, new: CGRect) {
        let area = bounds.insetBy(dx: Self.gap, dy: Self.gap)
        let paneWidth = (area.width - Self.gap) / 2
        let old = Self.pointSize(pair?.old)
        let new = Self.pointSize(pair?.new)
        let union = CGSize(width: max(old.width, new.width), height: max(old.height, new.height))
        let s = scale(for: union, in: CGSize(width: paneWidth, height: area.height))
        func place(_ size: CGSize, paneX: CGFloat) -> CGRect {
            CGRect(x: paneX + (paneWidth - size.width * s) / 2, y: area.midY - size.height * s / 2,
                   width: size.width * s, height: size.height * s).integral
        }
        // 只有一侧时居中放那一侧。
        if pair?.old?.decoded != true { return (.zero, place(new, paneX: area.midX - paneWidth / 2)) }
        if pair?.new?.decoded != true { return (place(old, paneX: area.midX - paneWidth / 2), .zero) }
        return (place(old, paneX: area.minX), place(new, paneX: area.minX + paneWidth + Self.gap))
    }

    // MARK: 绘制

    override func draw(_ dirtyRect: NSRect) {
        guard let context = NSGraphicsContext.current?.cgContext, let pair else { return }
        let checkerLight = DiffPalette.checkerLight.cgColor
        let checkerDark = DiffPalette.checkerDark.cgColor
        context.interpolationQuality = .high
        switch mode {
        case .twoUp:
            let rects = twoUpRects()
            for (side, rect) in [(pair.old, rects.old), (pair.new, rects.new)] where !rect.isEmpty {
                drawChecker(rect, light: checkerLight, dark: checkerDark, in: context)
                draw(side?.image?.cgImage, in: rect, context: context)
            }
        case .swipe:
            let rects = overlayRects()
            drawChecker(rects.frame, light: checkerLight, dark: checkerDark, in: context)
            let split = rects.frame.minX + rects.frame.width * fraction
            // 分割线左边是旧图、右边是新图。
            context.saveGState()
            context.clip(to: CGRect(x: split, y: rects.frame.minY, width: rects.frame.maxX - split, height: rects.frame.height))
            draw(pair.new?.image?.cgImage, in: rects.new, context: context)
            context.restoreGState()
            context.saveGState()
            context.clip(to: CGRect(x: rects.frame.minX, y: rects.frame.minY, width: split - rects.frame.minX, height: rects.frame.height))
            draw(pair.old?.image?.cgImage, in: rects.old, context: context)
            context.restoreGState()
            context.setFillColor(AccentNSPalette.resolve().ink.cgColor)
            context.fill(CGRect(x: split - 1, y: rects.frame.minY - 6, width: 2, height: rects.frame.height + 12))
        case .onionSkin:
            let rects = overlayRects()
            drawChecker(rects.frame, light: checkerLight, dark: checkerDark, in: context)
            draw(pair.old?.image?.cgImage, in: rects.old, context: context)
            context.setAlpha(fraction)
            draw(pair.new?.image?.cgImage, in: rects.new, context: context)
            context.setAlpha(1)
        case .difference:
            let rects = overlayRects()
            context.setFillColor(CGColor(gray: 0, alpha: 1))
            context.fill(rects.frame)
            if let image = differenceImage(pair: pair) {
                draw(image, in: rects.frame, context: context)
            }
        }
    }

    /// 图片画进 flipped 视图：CGImage 的原点在左下，翻一下。
    private func draw(_ image: CGImage?, in rect: CGRect, context: CGContext) {
        guard let image, !rect.isEmpty else { return }
        context.saveGState()
        context.translateBy(x: rect.minX, y: rect.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: rect.size))
        context.restoreGState()
    }

    private func drawChecker(_ rect: CGRect, light: CGColor, dark: CGColor, in context: CGContext) {
        guard !rect.isEmpty else { return }
        context.saveGState()
        context.clip(to: rect)
        context.setFillColor(light)
        context.fill(rect)
        context.setFillColor(dark)
        let size = Self.checker
        var y = rect.minY
        var row = 0
        while y < rect.maxY {
            var x = rect.minX + (row % 2 == 0 ? 0 : size)
            while x < rect.maxX {
                context.fill(CGRect(x: x, y: y, width: size, height: size))
                x += size * 2
            }
            y += size
            row += 1
        }
        context.restoreGState()
    }

    /// 两图左上对齐、按原始像素尺寸放进同一块画布，逐像素取差（Core Image `CIDifferenceBlendMode`）。
    /// 画布长边限制在 `DiffImageDecoder.maxPixelSize`；结果按图片对缓存。
    func differenceImage(pair: DiffImagePair) -> CGImage? {
        if let cache = differenceCache, cache.id == pair.id { return cache.image }
        guard let old = pair.old, let new = pair.new, let oldImage = old.image?.cgImage, let newImage = new.image?.cgImage else { return nil }
        let width = CGFloat(max(old.pixelWidth, new.pixelWidth))
        let height = CGFloat(max(old.pixelHeight, new.pixelHeight))
        guard width > 0, height > 0 else { return nil }
        let k = min(1, CGFloat(DiffImageDecoder.maxPixelSize) / max(width, height))
        let canvas = CGRect(x: 0, y: 0, width: (width * k).rounded(), height: (height * k).rounded())
        // Core Image 的原点在左下：左上对齐 = 往上平移「画布高 − 图高」。
        func placed(_ image: CGImage, _ side: DiffImageSide) -> CIImage {
            let targetWidth = CGFloat(side.pixelWidth) * k
            let targetHeight = CGFloat(side.pixelHeight) * k
            return CIImage(cgImage: image)
                .transformed(by: CGAffineTransform(scaleX: targetWidth / CGFloat(image.width), y: targetHeight / CGFloat(image.height)))
                .transformed(by: CGAffineTransform(translationX: 0, y: canvas.height - targetHeight))
        }
        let black = CIImage(color: CIColor.black).cropped(to: canvas)
        let background = placed(oldImage, old).composited(over: black)
        let foreground = placed(newImage, new).composited(over: black)
        guard let filter = CIFilter(name: "CIDifferenceBlendMode") else { return nil }
        filter.setValue(foreground, forKey: kCIInputImageKey)
        filter.setValue(background, forKey: kCIInputBackgroundImageKey)
        guard let output = filter.outputImage?.cropped(to: canvas),
              let image = Self.ciContext.createCGImage(output, from: canvas)
        else { return nil }
        differenceRenderCount += 1
        differenceCache = (pair.id, image)
        return image
    }

    // MARK: 滑动模式拖分割线

    override func mouseDown(with event: NSEvent) { updateSwipe(with: event) }
    override func mouseDragged(with event: NSEvent) { updateSwipe(with: event) }

    private func updateSwipe(with event: NSEvent) {
        guard mode == .swipe else { return }
        let frame = overlayRects().frame
        guard frame.width > 0 else { return }
        let x = convert(event.locationInWindow, from: nil).x
        let value = min(max((x - frame.minX) / frame.width, 0), 1)
        fraction = value
        needsDisplay = true
        onFractionChange?(Double(value))
    }
}
