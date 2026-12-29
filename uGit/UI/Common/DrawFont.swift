import AppKit

/// AppKit 自绘视图（diff、提交表格）取字体的唯一入口（照 uTable `DrawFont`，ux-lessons U19 / B1）。
///
/// 1. **保证非 nil。** `NSFont.monospacedSystemFont` / `systemFont` 在头文件里标了 nonnull，但 uTable 实测
///    满载时真的回过 nil；`[.font: nil]` 进 attributes 字典，CoreText 一读就抛异常。拿不到等宽就退系统字体，
///    带 weight 的拿不到就退不带 weight 的 `systemFont(ofSize:)`。宁可字形不对，也不能让 nil 进字典。
/// 2. **只造一次。** 调用方一律把结果存成 `static let`；`draw` 是每行每帧都要跑的路径。
///
/// `SourceGuardTests` 拦 `uGit/UI` 里绕过这里直接调 `NSFont.*SystemFont`。
enum DrawFont {
    /// 等宽（diff 正文、行号、短 sha）。
    static func mono(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        firstNonNil([NSFont.monospacedSystemFont(ofSize: size, weight: weight),
                     NSFont.systemFont(ofSize: size, weight: weight)], size: size)
    }

    /// 正文。
    static func system(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        firstNonNil([NSFont.systemFont(ofSize: size, weight: weight)], size: size)
    }

    /// 数字等宽的正文（计数、`↑2 ↓1`）。
    static func digits(_ size: CGFloat, _ weight: NSFont.Weight = .regular) -> NSFont {
        firstNonNil([NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight),
                     NSFont.systemFont(ofSize: size, weight: weight)], size: size)
    }

    /// 候选逐个试；全落空时退最基础的 `systemFont(ofSize:)`。候选数组元素是 `NSFont?`：nonnull 注解会让
    /// `if let` 报「非可选」警告，只有经这一层拓宽才检查得到真正的 nil。
    static func firstNonNil(_ candidates: [NSFont?], size: CGFloat) -> NSFont {
        for case let font? in candidates { return font }
        return NSFont.systemFont(ofSize: size)
    }
}
