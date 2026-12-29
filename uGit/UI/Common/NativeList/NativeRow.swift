import AppKit
import SwiftUI
import UDesignKit

/// `NativeList` 一行的内容：从左到右排开的几样东西（图标、文字、状态徽标、勾选框…）。纯值，行视图按它自绘。
///
/// 只为可见行现建；和上一次相等就不重画，所以数据里不放闭包——点击、菜单由 `NativeList` 的回调给。
struct NativeRow: Equatable {
    enum Item: Equatable {
        case text(NativeRowText)
        /// SF Symbol，在 `width` 里居中；`rotation` 是顺时针角度（折叠箭头）。
        case symbol(NativeRowSymbol)
        /// 文件状态字母（同 `FileStatusBadge`）。
        case badge(Character)
        /// 三态勾选框（样子同 `UDTriCheckbox`），点它走 `NativeList.onCheckbox`；不能勾的变淡，点它等于点行。
        case checkbox(UDTriState, style: NativeRowCheckboxStyle = .tri, isEnabled: Bool = true)
        /// 圆角底的小字（`↑2 ↓1`、「已合并」）。
        case chip(NativeRowChip)
        /// 圆头像，叠着排（PR 作者一个，Issue 负责人最多三个）。
        case avatars(NativeRowAvatars)
        /// 实心小圆点。
        case dot(NSColor, CGFloat)
        /// 上下几行，行间 `NativeRow.linePitch`。
        case lines([[Item]])
        /// 固定空档。
        case gap(CGFloat)
        /// 吃掉剩余宽度，把后面的推到右边。
        case spacer(min: CGFloat)
    }

    var items: [Item]
    var spacing: CGFloat = UD.Space.xs
    /// `lines` 里各项的间距。
    var lineSpacing: CGFloat = 4
    /// `lines` 上下两行的间隔。
    var linePitch: CGFloat = 1
    /// 内容从行顶往下多少开始排；nil 是上下居中。
    var topInset: CGFloat?
    var leading: CGFloat = UD.Space.sm
    var trailing: CGFloat = UD.Space.sm
    var isSelected = false
    var opacity: CGFloat = 1
    /// 悬停时出底色（点不动的行不出）。
    var highlightsOnHover = true
    /// 点了会离开这里（在浏览器里打开）：指针变小手。
    var usesLinkCursor = false
    var toolTip = ""
    /// 勾选框上另有说明时用它，其余地方用 `toolTip`。
    var checkboxToolTip: String?
    var accessibility: Accessibility

    struct Accessibility: Equatable {
        var label: String
        var value: String?
        var identifier: String?
        var isSelected = false
        var hint: String?
        /// 点了没反应的行（只读信息）不报成按钮。
        var isButton = true
    }
}

struct NativeRowText: Equatable {
    var string: String
    var font: NSFont
    var color: NSColor
    var truncation: NSLineBreakMode = .byTruncatingTail
    /// 放不下时先压缩小的（同 SwiftUI 的 `layoutPriority`）。
    var priority = 0
    /// 定宽；nil 按文字宽。
    var width: CGFloat?
    var alignment: NSTextAlignment = .left
    /// 大于 1 时折行（要单独占 `lines` 的一行），行高由 `NativeList.elementHeight` 给够。
    var maxLines = 1
    /// 右对齐定宽的数字前面点一个 5pt 小圆点。
    var leadingDot: NSColor?
}

struct NativeRowSymbol: Equatable {
    var name: String
    var size: CGFloat
    var weight: NSFont.Weight = .regular
    var color: NSColor
    var width: CGFloat
    var rotation: CGFloat = 0
    /// 从行顶排时再往下多少（`NativeRow.topInset`）。
    var topOffset: CGFloat = 0
}

/// 勾选框的样子：`tri` 同 `UDTriCheckbox`（14pt，可以半选），`box` 同 `UDCheckbox`（16pt）。
enum NativeRowCheckboxStyle {
    case tri, box

    var size: CGFloat { self == .tri ? 14 : 16 }
    var cornerScale: CGFloat { self == .tri ? 0.27 : 0.3 }
    var glyphScale: CGFloat { self == .tri ? 0.45 : 0.62 }
}

struct NativeRowChip: Equatable {
    var string: String
    var font: NSFont
    var color: NSColor
    var fill: NSColor
    var symbol: String?
    var height: CGFloat = 16
    var radius: CGFloat = 4
    var padding: CGFloat = 5
    var stroke: NSColor?
    /// 放不下时可以压窄，文字截断。
    var isFlexible = false
    var toolTip: String?
    var truncation: NSLineBreakMode = .byTruncatingTail
    var maxWidth: CGFloat = .greatestFiniteMagnitude
}

struct NativeRowAvatars: Equatable {
    var people: [NativeRowAvatar]
    var size: CGFloat
    /// 后一个压住前一个多少。
    var overlap: CGFloat = 0
    var topOffset: CGFloat = 0
    var toolTip: String?

    var width: CGFloat { CGFloat(people.count) * (size - overlap) + overlap }
}

/// 一个头像：缓存里有图就画图，没有先画首字母、去拉，到了自动重画（同 `AccountAvatar`）。
struct NativeRowAvatar: Equatable {
    var fallback: String
    /// `NSImage` 的相等是同一个对象，到货后这一行就算变了。
    var image: NSImage?

    init(url: URL?, fallback: String) {
        self.fallback = String(fallback.trimmingCharacters(in: .whitespaces).prefix(1)).uppercased()
        image = url.flatMap { NativeRowAvatarLoader.shared.image(for: $0) }
    }
}

/// 替自绘行取头像：没有就去拉；`arrivals` 被行内容读到，图到了读过它的列表各自重算可见行。
@Observable
final class NativeRowAvatarLoader {
    static let shared = NativeRowAvatarLoader()
    private var arrivals = 0
    @ObservationIgnored private var requested: Set<URL> = []
    /// 拉失败的地址隔一会儿再试，不在每次重画时都请求。
    @ObservationIgnored private var failedAt: [URL: Date] = [:]
    private static let retryInterval: TimeInterval = 60

    func image(for url: URL) -> NSImage? {
        if let image = AvatarURLCache.shared.image(for: url) { return image }
        _ = arrivals
        guard !requested.contains(url), Date().timeIntervalSince(failedAt[url] ?? .distantPast) > Self.retryInterval else { return nil }
        requested.insert(url)
        Task {
            let image = await AvatarURLCache.shared.load(url)
            requested.remove(url)
            failedAt[url] = image == nil ? Date() : nil
            if image != nil { arrivals += 1 }
        }
        return nil
    }
}

/// 行里用的颜色（动态色，按当前绘制外观解析）。跟随强调色的几个每次从 `AccentNSPalette` 取。
enum NativeRowInk {
    static let text = NSColor(UD.text)
    static let text2 = NSColor(UD.text2)
    static let text3 = NSColor(UD.text3)
    static let text4 = NSColor(UD.text4)
    static let success = NSColor(UD.success)
    static let warning = NSColor(UD.warning)
    static let caution = NSColor(UD.caution)
    static let danger = NSColor(UD.danger)
    static let chip = NSColor(UD.uw03)
    static let badge = NSColor(UD.uw04)
    static let monogram = NSColor(UD.uw06)
    static let hover = NSColor(UD.rowHover)
    static let triCheckboxOff = NSColor(UD.uw05)
    static let checkboxOff = NSColor(UD.uw08)
    static var accent: NSColor { AccentNSPalette.resolve().ink }
    static func title(selected: Bool) -> NSColor { selected ? accent : text }
    /// 再淡一层（同 SwiftUI `.opacity`）：和颜色自己的透明度相乘。`withAlphaComponent` 是换掉，次要文字的颜色本来就半透明，会等于没变淡。
    static func faded(_ color: NSColor, _ opacity: CGFloat) -> NSColor {
        NSColor(name: nil) { appearance in
            var result = color
            appearance.performAsCurrentDrawingAppearance { result = color.usingColorSpace(.sRGB) ?? color }
            return result.withAlphaComponent(result.alphaComponent * opacity)
        }
    }
}

/// 行的排版：给定宽度，算出每样东西的矩形；画出来。
enum NativeRowPainter {
    struct Placed {
        var item: NativeRow.Item
        var rect: NSRect
    }


    static let badgeSize: CGFloat = 16
    /// 压到比这还窄的文字不画（只剩半个省略号）。
    private static let minimumTextWidth: CGFloat = 10

    static func lineHeight(_ font: NSFont) -> CGFloat { ceil(font.ascender - font.descender + font.leading) }

    /// 各项的矩形（`bounds` 坐标，`lines` 已展开成单项）。
    static func layout(_ row: NativeRow, in bounds: NSRect) -> [Placed] {
        let content = NSRect(x: bounds.minX + row.leading, y: bounds.minY,
                             width: max(0, bounds.width - row.leading - row.trailing), height: bounds.height)
        return layout(row.items, row: row, spacing: row.spacing, topInset: row.topInset, in: content)
    }

    private static func layout(_ items: [NativeRow.Item], row: NativeRow, spacing: CGFloat, topInset: CGFloat?, in area: NSRect) -> [Placed] {
        let lineSpacing = row.lineSpacing
        var widths = items.map { naturalWidth($0, lineSpacing: lineSpacing) }
        let gaps = spacing * CGFloat(max(items.count - 1, 0))
        var overflow = widths.reduce(0, +) + gaps - area.width
        if overflow > 0 {
            for priority in Set(items.compactMap(flexiblePriority)).sorted() where overflow > 0 {
                overflow -= shrink(&widths, by: overflow, at: items.indices.filter { flexiblePriority(items[$0]) == priority })
            }
        } else if let spacer = items.firstIndex(where: { if case .spacer = $0 { true } else { false } }) {
            widths[spacer] -= overflow
        } else if let lines = items.firstIndex(where: { if case .lines = $0 { true } else { false } }) {
            // 没有 `spacer` 时多行块占满剩余宽度，行里的 `spacer` 才推得到右边。
            widths[lines] -= overflow
        }
        var placed: [Placed] = []
        var x = area.minX
        for (item, width) in zip(items, widths) {
            if case .lines(let lines) = item {
                let heights = lines.map { line in line.map { height($0, width: width) }.max() ?? 0 }
                var y = topInset.map { area.minY + $0 }
                    ?? area.midY - (heights.reduce(0, +) + CGFloat(max(lines.count - 1, 0)) * row.linePitch) / 2
                for (line, height) in zip(lines, heights) {
                    placed += layout(line, row: row, spacing: lineSpacing, topInset: nil,
                                     in: NSRect(x: x, y: y, width: width, height: height))
                    y += height + row.linePitch
                }
            } else {
                let height = height(item, width: width)
                let y = topInset.map { area.minY + $0 + topOffset(item) } ?? area.midY - height / 2
                placed.append(Placed(item: item, rect: NSRect(x: x, y: y, width: max(width, 0), height: height)))
            }
            x += width + spacing
        }
        return placed
    }

    /// 从最宽的削起，直到削够 `amount` 或都到底；返回削掉的宽度。
    private static func shrink(_ widths: inout [CGFloat], by amount: CGFloat, at indices: [Int]) -> CGFloat {
        var remaining = amount
        while remaining > 0.5 {
            let candidates = indices.filter { widths[$0] > 0 }
            guard let widest = candidates.map({ widths[$0] }).max() else { break }
            let top = candidates.filter { widths[$0] > widest - 0.5 }
            let next = candidates.map { widths[$0] }.filter { $0 <= widest - 0.5 }.max() ?? 0
            let step = min((widest - next), remaining / CGFloat(top.count))
            for index in top { widths[index] = max(0, widths[index] - step) }
            remaining -= step * CGFloat(top.count)
        }
        return amount - max(remaining, 0)
    }

    private static func flexiblePriority(_ item: NativeRow.Item) -> Int? {
        switch item {
        case .text(let text) where text.width == nil: text.priority
        case .chip(let chip) where chip.isFlexible: 0
        case .lines: 0
        default: nil
        }
    }

    private static func naturalWidth(_ item: NativeRow.Item, lineSpacing: CGFloat) -> CGFloat {
        switch item {
        case .text(let text): text.width ?? measure(text.string, text.font)
        case .symbol(let symbol): symbol.width
        case .badge: badgeSize
        case .checkbox(_, let style, _): style.size
        case .chip(let chip): min(chip.maxWidth, measure(chip.string, chip.font) + chip.padding * 2 + (chip.symbol == nil ? 0 : chip.font.pointSize + 3))
        case .avatars(let avatars): avatars.width
        case .dot(_, let size): size
        case .lines(let lines):
            lines.map { line in
                line.reduce(0) { $0 + naturalWidth($1, lineSpacing: lineSpacing) } + lineSpacing * CGFloat(max(line.count - 1, 0))
            }.max() ?? 0
        case .gap(let width): width
        case .spacer(let min): min
        }
    }

    private static func topOffset(_ item: NativeRow.Item) -> CGFloat {
        switch item {
        case .symbol(let symbol): symbol.topOffset
        case .avatars(let avatars): avatars.topOffset
        default: 0
        }
    }

    /// 折行文字在 `width` 里占多高（最多 `maxLines` 行）。
    static func height(_ text: NativeRowText, width: CGFloat) -> CGFloat {
        let line = lineHeight(text.font)
        guard text.maxLines > 1, width > 0, measure(text.string, text.font) > width else { return line }
        let size = (text.string as NSString).boundingRect(
            with: NSSize(width: width, height: .greatestFiniteMagnitude), options: [.usesLineFragmentOrigin],
            attributes: [.font: text.font]).height
        return min(max((size / line).rounded(), 1), CGFloat(text.maxLines)) * line
    }

    private static func height(_ item: NativeRow.Item, width: CGFloat) -> CGFloat {
        switch item {
        case .text(let text): height(text, width: width)
        case .symbol(let symbol): symbol.size + 4
        case .badge: badgeSize
        case .checkbox(_, let style, _): style.size
        case .chip(let chip): chip.height
        case .avatars(let avatars): avatars.size
        case .dot(_, let size): size
        case .lines, .gap, .spacer: 0
        }
    }

    private struct WidthKey: Hashable {
        let string: String
        let font: NSFont
    }

    /// 量过的文字宽度。来回滚同一段、只换选中时，同样的字不用再排一遍。
    private static var widths: [WidthKey: CGFloat] = [:]
    private static let widthCacheLimit = 4_000

    static func measure(_ string: String, _ font: NSFont) -> CGFloat {
        guard !string.isEmpty else { return 0 }
        let key = WidthKey(string: string, font: font)
        if let width = widths[key] { return width }
        let width = ceil((string as NSString).size(withAttributes: [.font: font]).width)
        if widths.count >= widthCacheLimit { widths = [:] }
        widths[key] = width
        return width
    }

    /// 不在列表里、单独画一行（评论的头部）。
    static func draw(_ items: [NativeRow.Item], spacing: CGFloat, in rect: NSRect) {
        let row = NativeRow(items: items, spacing: spacing, leading: 0, trailing: 0, accessibility: .init(label: ""))
        draw(layout(row, in: rect))
    }

    // MARK: 画

    static func draw(_ placed: [Placed]) {
        for entry in placed where entry.rect.width > 0 {
            switch entry.item {
            case .text(let text): draw(text, in: entry.rect)
            case .symbol(let symbol): draw(symbol, in: entry.rect)
            case .badge(let code): drawBadge(code, in: entry.rect)
            case .checkbox(let state, let style, let isEnabled): drawCheckbox(state, style: style, isEnabled: isEnabled, in: entry.rect)
            case .chip(let chip): draw(chip, in: entry.rect)
            case .avatars(let avatars): draw(avatars, in: entry.rect)
            case .dot(let color, _):
                color.setFill()
                NSBezierPath(ovalIn: entry.rect).fill()
            case .lines, .gap, .spacer: break
            }
        }
    }

    private static let dotSize: CGFloat = 5
    private static let dotGap: CGFloat = 3

    private static func draw(_ text: NativeRowText, in rect: NSRect) {
        guard !text.string.isEmpty else { return }
        var rect = rect
        if text.width != nil, text.alignment == .right {
            // 右对齐的数字比列宽一点时往左让，不截。
            let natural = measure(text.string, text.font)
            if natural > rect.width { rect = NSRect(x: rect.maxX - natural, y: rect.minY, width: natural, height: rect.height) }
            if let dot = text.leadingDot {
                dot.setFill()
                NSBezierPath(ovalIn: NSRect(x: rect.maxX - natural - dotGap - dotSize, y: rect.midY - dotSize / 2, width: dotSize, height: dotSize)).fill()
            }
        }
        guard rect.width >= minimumTextWidth || rect.width >= measure(text.string, text.font) else { return }
        (text.string as NSString).draw(
            with: NSRect(x: rect.minX, y: rect.minY, width: rect.width, height: rect.height + 1),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: text.font, .foregroundColor: text.color,
                         .paragraphStyle: NativeRowParagraph.style(text.maxLines > 1 ? .byWordWrapping : text.truncation, text.alignment)])
    }

    /// 一个圆头像：有图画图，没有画首字母。
    static func drawAvatar(_ image: NSImage?, fallback: String, in frame: NSRect) {
        if let image = image, image.size.width > 0, image.size.height > 0 {
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(ovalIn: frame).addClip()
            NSGraphicsContext.current?.imageInterpolation = .high
            let scale = max(frame.width / image.size.width, frame.height / image.size.height)
            let size = NSSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: NSRect(x: frame.midX - size.width / 2, y: frame.midY - size.height / 2, width: size.width, height: size.height),
                       from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            NSGraphicsContext.restoreGraphicsState()
        } else {
            NativeRowInk.monogram.setFill()
            NSBezierPath(ovalIn: frame).fill()
            drawCentered(fallback, font: DrawFont.system(frame.height * 0.45, .medium), color: NativeRowInk.text2, in: frame)
        }
    }

    private static func draw(_ avatars: NativeRowAvatars, in rect: NSRect) {
        var frame = NSRect(x: rect.minX, y: rect.minY, width: avatars.size, height: avatars.size)
        for person in avatars.people {
            drawAvatar(person.image, fallback: person.fallback, in: frame)
            frame.origin.x += avatars.size - avatars.overlap
        }
    }

    private static func draw(_ symbol: NativeRowSymbol, in rect: NSRect) {
        guard let image = NativeRowSymbolCache.image(symbol.name, size: symbol.size, weight: symbol.weight, color: symbol.color) else { return }
        let target = NSRect(origin: pixelAligned(NSPoint(x: rect.midX - image.size.width / 2, y: rect.midY - image.size.height / 2)), size: image.size)
        guard symbol.rotation != 0 else {
            image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
            return
        }
        NSGraphicsContext.saveGraphicsState()
        let transform = NSAffineTransform()
        transform.translateX(by: rect.midX, yBy: rect.midY)
        transform.rotate(byDegrees: symbol.rotation)
        transform.translateX(by: -rect.midX, yBy: -rect.midY)
        transform.concat()
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
        NSGraphicsContext.restoreGraphicsState()
    }

    /// 对到整像素：居中算出来常差半个像素，1x 屏上细线图标会糊成两列灰的。
    private static func pixelAligned(_ point: NSPoint) -> NSPoint {
        guard let context = NSGraphicsContext.current?.cgContext else { return point }
        let device = context.convertToDeviceSpace(point)
        return context.convertToUserSpace(CGPoint(x: device.x.rounded(), y: device.y.rounded()))
    }

    private static let badgeFont = DrawFont.mono(10, .semibold)

    private static func drawBadge(_ code: Character, in rect: NSRect) {
        let style = FileStatusBadge.nativeStyle(for: code)
        style.fill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).fill()
        drawCentered(code == "?" ? "+" : String(code), font: badgeFont, color: style.ink, in: rect)
    }

    /// 整组一起变淡（同 SwiftUI `.opacity`）：先合成再乘透明度。只设 `setAlpha` 会被里面的绘制改掉，嵌套时也不相乘。
    static func withOpacity(_ opacity: CGFloat, draw: () -> Void) {
        guard opacity < 1, let context = NSGraphicsContext.current?.cgContext else { return draw() }
        context.saveGState()
        context.setAlpha(opacity)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        draw()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    private static func drawCheckbox(_ state: UDTriState, style: NativeRowCheckboxStyle, isEnabled: Bool, in rect: NSRect) {
        guard isEnabled else {
            return withOpacity(0.45) { drawCheckbox(state, style: style, isEnabled: true, in: rect) }
        }
        let checkboxSize = rect.width
        let radius = checkboxSize * style.cornerScale
        let path = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
        let isDark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        let accent = AccentNSPalette.resolve().accent
        switch state {
        case .off:
            (style == .tri ? NativeRowInk.triCheckboxOff : NativeRowInk.checkboxOff).setFill()
            path.fill()
        case .on:
            accent.setFill()
            path.fill()
            draw(NativeRowSymbol(name: "checkmark", size: checkboxSize * style.glyphScale, weight: .bold, color: .white, width: checkboxSize), in: rect)
        case .part:
            // 暗夜是实心底白横杠，日间淡底强调色横杠（同 `UDTriCheckbox`）。
            accent.withAlphaComponent(isDark ? 1 : 0.22).setFill()
            path.fill()
            if !isDark {
                accent.withAlphaComponent(0.35).setStroke()
                path.stroke()
            }
            (isDark ? NSColor.white : accent).setFill()
            let bar = NSRect(x: rect.midX - checkboxSize * 0.225, y: rect.midY - 0.9, width: checkboxSize * 0.45, height: 1.8)
            NSBezierPath(roundedRect: bar, xRadius: 0.9, yRadius: 0.9).fill()
        }
    }

    private static func draw(_ chip: NativeRowChip, in rect: NSRect) {
        chip.fill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: chip.radius, yRadius: chip.radius).fill()
        if let stroke = chip.stroke {
            stroke.setStroke()
            NSBezierPath(roundedRect: rect.insetBy(dx: 0.5, dy: 0.5), xRadius: chip.radius - 0.5, yRadius: chip.radius - 0.5).stroke()
        }
        var x = rect.minX + chip.padding
        if let symbol = chip.symbol {
            draw(NativeRowSymbol(name: symbol, size: chip.font.pointSize - 1, weight: .semibold, color: chip.color, width: chip.font.pointSize),
                 in: NSRect(x: x, y: rect.minY, width: chip.font.pointSize, height: rect.height))
            x += chip.font.pointSize + 3
        }
        let height = lineHeight(chip.font)
        (chip.string as NSString).draw(
            with: NSRect(x: x, y: rect.midY - height / 2, width: max(0, rect.maxX - chip.padding - x) + 0.5, height: height + 1),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine],
            attributes: [.font: chip.font, .foregroundColor: chip.color,
                         .paragraphStyle: NativeRowParagraph.style(chip.truncation, .left)])
    }

    /// 状态徽标、首字母只有几种，量过的尺寸记着。
    private static var glyphSizes: [String: NSSize] = [:]

    private static func drawCentered(_ string: String, font: NSFont, color: NSColor, in rect: NSRect) {
        let attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: color]
        let key = "\(font.pointSize)|\(string)"
        let size = glyphSizes[key] ?? (string as NSString).size(withAttributes: attributes)
        if glyphSizes.count > 200 { glyphSizes = [:] }
        glyphSizes[key] = size
        (string as NSString).draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2), withAttributes: attributes)
    }
}

/// 段落样式只有几种，建一次复用。
private enum NativeRowParagraph {
    private struct Key: Hashable {
        var mode: UInt
        var alignment: Int
    }

    private static var styles: [Key: NSParagraphStyle] = [:]

    static func style(_ mode: NSLineBreakMode, _ alignment: NSTextAlignment) -> NSParagraphStyle {
        let key = Key(mode: mode.rawValue, alignment: alignment.rawValue)
        if let style = styles[key] { return style }
        let style = NSMutableParagraphStyle()
        style.lineBreakMode = mode
        // 默认会先试着收紧字距再截断：放不下的每一行都多排一遍，占了滚动时画字的三分之一，换来的只是多露一两个字。
        style.allowsDefaultTighteningForTruncation = false
        style.alignment = alignment
        styles[key] = style
        return style
    }
}

/// 着好色的 SF Symbol。按解析后的颜色分开存：换外观、换强调色都会落到另一个键上，不会拿到旧颜色。
private enum NativeRowSymbolCache {
    private struct Key: Hashable {
        var name: String
        var size: CGFloat
        var weight: CGFloat
        var color: NSColor
    }

    private static var images: [Key: NSImage] = [:]

    static func image(_ name: String, size: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
        guard let resolved = color.usingColorSpace(.sRGB) else { return nil }
        let key = Key(name: name, size: size, weight: weight.rawValue, color: resolved)
        if let image = images[key] { return image }
        let configuration = NSImage.SymbolConfiguration(pointSize: size, weight: weight)
        guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration) else { return nil }
        // 单色（同 SwiftUI 默认）：实心圆里的勾是镂空的。`paletteColors` 会把每一层都涂成同一个颜色，勾就没了；半透明的颜色还会叠两次。
        let image = NSImage(size: NSSize(width: ceil(symbol.size.width), height: ceil(symbol.size.height)), flipped: false) { rect in
            symbol.draw(in: NSRect(origin: .zero, size: symbol.size))
            resolved.setFill()
            rect.fill(using: .sourceIn)
            return true
        }
        if images.count > 400 { images.removeAll() }
        images[key] = image
        return image
    }
}
