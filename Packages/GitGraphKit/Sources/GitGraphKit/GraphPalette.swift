import Foundation

/// 泳道配色：相邻序号的色相隔得远，并排时好分辨。
public enum GraphPalette {
    /// 0xRRGGBB。
    public static let hexColors: [UInt32] = [
        0x5B9DFF, // 蓝
        0xF2935C, // 橙
        0x45C48A, // 绿
        0xD97BE0, // 紫红
        0xE0B83F, // 金
        0x3FC1D0, // 青
        0xF0717A, // 红
        0xA08CFF, // 紫
    ]

    public static var colorCount: Int { hexColors.count }

    /// 颜色序号没有上限，超出后循环使用。
    public static func paletteIndex(for colorIndex: Int) -> Int {
        colorIndex % colorCount
    }
}
