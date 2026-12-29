import AppKit
import SwiftUI
import UDesignKit

/// 深浅外观各取一个已有 token 合成的颜色（例如暗夜要更亮的 `UD.dangerHover`、日间仍用 `UD.danger`）。
///
/// 只拼 UDesignKit 的 token，不引入新色值。返回的动态 `NSColor` 每次解析只做一次 `bestMatch`，
/// 不新建颜色对象；调用方一律提成 `static let`（见 CLAUDE.md：`body` 里不现建颜色）。
enum AppearanceColor {
    private static let candidates: [NSAppearance.Name] = [.aqua, .darkAqua]

    static func nsColor(dark: NSColor, light: NSColor) -> NSColor {
        NSColor(name: nil) { appearance in
            // 两边多半本身也是动态色，交给系统在同一外观下再解析一次即可。
            appearance.bestMatch(from: candidates) == .darkAqua ? dark : light
        }
    }

    static func nsColor(dark: Color, light: Color) -> NSColor {
        nsColor(dark: NSColor(dark), light: NSColor(light))
    }
}

/// WCAG 2 的相对亮度与对比度（sRGB 线性化）。自绘配色按对比度派生 / 测试守卫用。
enum WCAG {
    static func relativeLuminance(_ spec: UD.ColorSpec) -> CGFloat {
        func linear(_ c: CGFloat) -> CGFloat { c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4) }
        return 0.2126 * linear(spec.r) + 0.7152 * linear(spec.g) + 0.0722 * linear(spec.b)
    }

    static func contrast(_ a: UD.ColorSpec, _ b: UD.ColorSpec) -> CGFloat {
        let la = relativeLuminance(a), lb = relativeLuminance(b)
        return (max(la, lb) + 0.05) / (min(la, lb) + 0.05)
    }

    /// 把 `spec` 按比例压暗，直到落在白底上至少 `ratio`（日间版的线条 / 图标色用）。不透明度不变。
    static func darkened(_ spec: UD.ColorSpec, toContrast ratio: CGFloat, against background: UD.ColorSpec = .hex(0xFFFFFF)) -> UD.ColorSpec {
        var factor: CGFloat = 1
        var result = spec
        while contrast(result, background) < ratio, factor > 0.2 {
            factor -= 0.01
            result = spec.brightened(factor)
        }
        return result
    }
}
