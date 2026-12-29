import SwiftUI
import UDesignKit

/// 标签颜色：平台给的十六进制（`HostingLabel` 已规范成 6 位），按值缓存成 `Color`（视图 body 里不现建颜色）；
/// 没给颜色时用中性灰。
enum IssueLabelColor {
    struct Style {
        let fill: Color
        let text: Color
        let stroke: Color
    }

    private static var cache: [String: Color] = [:]
    private static var styles: [String: Style] = [:]
    private static let neutral = Style(fill: UD.uw06, text: UD.text2, stroke: .clear)

    /// 标签本色（筛选菜单、选择面板里的色点）。
    static func color(_ hex: String?) -> Color {
        guard let hex else { return UD.text4 }
        if let cached = cache[hex] { return cached }
        guard let value = UInt32(hex, radix: 16) else { return UD.text4 }
        let color = UD.ColorSpec.hex(value).color()
        cache[hex] = color
        return color
    }

    /// 胶囊的底、字、边（随外观切换）。
    static func style(_ hex: String?) -> Style {
        guard let hex, let value = UInt32(hex, radix: 16) else { return neutral }
        if let cached = styles[hex] { return cached }
        let style = makeStyle(UD.ColorSpec.hex(value))
        styles[hex] = style
        return style
    }

    /// 感知亮度（0…1，Rec. 709 权重）。
    static func lightness(_ c: UD.ColorSpec) -> CGFloat {
        0.2126 * c.r + 0.7152 * c.g + 0.0722 * c.b
    }

    /// 日间：本色铺底，亮度 > 0.453（GitHub 的分界）用黑字否则白字，不加边。
    /// 暗夜：本色 18% 作底、30% 作边，字往白里调到亮度约 0.6 以上，在深底上读得清。
    private static func makeStyle(_ c: UD.ColorSpec) -> Style {
        let l = lightness(c)
        let lightText: UD.ColorSpec = l > 0.453 ? .black(0.85) : .white(1)
        let mix = l < 0.6 ? (0.6 - l) / max(1 - l, 0.0001) : 0
        let darkText = UD.ColorSpec(r: c.r + (1 - c.r) * mix, g: c.g + (1 - c.g) * mix, b: c.b + (1 - c.b) * mix, a: 1)
        return Style(
            fill: UD.dyn(UD.ColorSpec(r: c.r, g: c.g, b: c.b, a: 0.18), c),
            text: UD.dyn(darkText, lightText),
            stroke: UD.dyn(UD.ColorSpec(r: darkText.r, g: darkText.g, b: darkText.b, a: 0.3), .black(0))
        )
    }
}
