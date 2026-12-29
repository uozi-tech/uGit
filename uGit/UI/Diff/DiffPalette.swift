import AppKit
import UDesignKit

/// diff 视图（AppKit 自绘）用的颜色与字体。
///
/// 颜色都是 `UD.dynNS` 建的动态 `NSColor`，只建一次（静态常量；强调色按色预建在 `AccentNSPalette`），
/// 随外观自动切换；绘制时按当前外观与强调色解析成 `CGColor` 并缓存在 `Resolved` 里，外观或强调色变化
/// 才重新解析，滚动时不分配颜色对象。
/// 色值与 UD 的语义 token 对应（success / danger / info / warning / text* / CodeSpec），见各行注释。
enum DiffPalette {
    // UD.text / text2 / text3 / text4
    static let text = UD.dynNS(.hex(0xD9D9D9), .hex(0x1F1F1F))
    static let textSecondary = UD.dynNS(.white(0.55), .hex(0x8C8C8C))
    // 行号：暗夜取 text3 档（白 30% 落在槽底上只有 ≈2.6:1）；日间仍介于 text3 / text4。
    static let lineNumber = UD.dynNS(.white(0.45), .hex(0xA6A6A6))
    // UD.success / UD.danger 的 10–22% 叠加
    static let addedBackground = UD.dynNS(.hex(0x6ABE39, 0.11), .hex(0x52C41A, 0.12))
    static let removedBackground = UD.dynNS(.hex(0xF07070, 0.13), .hex(0xFF4D4F, 0.10))
    static let addedGutter = UD.dynNS(.hex(0x6ABE39, 0.17), .hex(0x52C41A, 0.20))
    static let removedGutter = UD.dynNS(.hex(0xF07070, 0.19), .hex(0xFF4D4F, 0.17))
    static let addedMarker = UD.dynNS(.hex(0x6ABE39), .hex(0x389E0D))
    static let removedMarker = UD.dynNS(.hex(0xF07070), .hex(0xCF1322))
    // 行内逐词高亮：叠在行底色上的同色相再一层（success / danger），改动的词比整行更显眼。
    // 暗夜 30% 的绿底会把同为绿色的注释（语法色）吃掉，降到 17%（success 提亮到 #6ABE39 后按亮度折算）。
    static let addedInline = UD.dynNS(.hex(0x6ABE39, 0.17), .hex(0x52C41A, 0.28))
    static let removedInline = UD.dynNS(.hex(0xF07070, 0.26), .hex(0xFF4D4F, 0.22))
    // UD.info 叠加：hunk 头
    static let hunkBackground = UD.dynNS(.hex(0x4C9BF5, 0.07), .hex(0x1677FF, 0.06))
    static let hunkText = UD.dynNS(.hex(0x4C9BF5), .hex(0x0958D9))
    // UD.uw02：行号栏底
    static let gutterBackground = UD.dynNS(.white(0.035), .black(0.025))
    // 折叠行：比 hunk 头再淡一档（UD.info 5% / 3%）
    static let gapBackground = UD.dynNS(.hex(0x4C9BF5, 0.04), .hex(0x1677FF, 0.03))
    // 并排视图里没有对应行的空位：UD.uw03 斜纹底
    static let emptyCell = UD.dynNS(.white(0.045), .black(0.04))
    // 分栏线：UD.border
    static let divider = UD.dynNS(.white(0.09), .black(0.065))
    // 查找：UD.warning 叠加。全部匹配 24% / 30%；当前匹配 42% / 55% 底 + 1pt 实色描边——
    // 底不能太实（75% 时深色下正文对比只剩 1.3–3:1），靠描边和其余匹配区分开。
    static let findMatch = UD.dynNS(.hex(0xD89614, 0.24), .hex(0xFAAD14, 0.30))
    static let findCurrent = UD.dynNS(.hex(0xD89614, 0.42), .hex(0xFAAD14, 0.55))
    // 当前匹配的描边：UD.warning（日间加深一档 #D48806，同提交表格的 tag 文字）。
    static let findCurrentOutline = UD.dynNS(.hex(0xD89614), .hex(0xD48806))
    // 查找条底：UD.uw02
    /// 浮动查找框：浮层底（比正文亮一档，深色下才分得出层级）+ 细边。
    static let findPanelBackground = UD.dynNS(.hex(0x2A2A2C), .hex(0xFFFFFF))
    static let findPanelBorder = UD.dynNS(.white(0.12), .black(0.12))
    // 图片 diff 的棋盘格（透明区）。日间 UD.uw03 / uw06 两档；暗夜两档中灰（#3A3A3A / #2C2C2C）——
    // 白 4.5% / 9% 叠在深底上几乎分不出格子，透明区看着像黑底。
    static let checkerLight = UD.dynNS(.hex(0x3A3A3A), .black(0.03))
    static let checkerDark = UD.dynNS(.hex(0x2C2C2C), .black(0.08))
    // 图片 diff 的旧 / 新标记色：UD.danger / UD.success
    static let oldTint = UD.dynNS(.hex(0xF07070), .hex(0xFF4D4F))
    static let newTint = UD.dynNS(.hex(0x6ABE39), .hex(0x52C41A))
    // 选中行：当前强调色 28% / 20%（`AccentNSPalette.diffSelection`，跟随 AccentState）。
    // 键盘当前行的竖条：当前强调色的文字 / 指示档（`AccentNSPalette.ink`）。

    /// `UD.monoTerminal`（12.5 系统等宽）。
    static let font = DrawFont.mono(12.5)
    static let gutterFont = DrawFont.mono(11)
    /// 折叠行的说明 / 按钮文字。
    static let gapFont = DrawFont.system(11)
    static let gapActionFont = DrawFont.system(11, .medium)
    /// 查找条。
    static let findFont = DrawFont.system(12)

    /// 当前外观与强调色下解析好的颜色。
    struct Resolved {
        let text: CGColor
        let textSecondary: CGColor
        let lineNumber: CGColor
        let addedBackground: CGColor
        let removedBackground: CGColor
        let addedGutter: CGColor
        let removedGutter: CGColor
        let addedMarker: CGColor
        let removedMarker: CGColor
        let addedInline: CGColor
        let removedInline: CGColor
        let hunkBackground: CGColor
        let hunkText: CGColor
        let gutterBackground: CGColor
        let gapBackground: CGColor
        let emptyCell: CGColor
        let divider: CGColor
        let findMatch: CGColor
        let findCurrent: CGColor
        let findCurrentOutline: CGColor
        let selection: CGColor
        let cursor: CGColor
        /// 语法高亮（`DiffSyntaxPalette`，按 token 种类下标）。
        let syntax: [CGColor]

        init(appearance: NSAppearance, accent: AccentNSPalette) {
            var colors: [CGColor] = []
            var syntax: [CGColor] = []
            appearance.performAsCurrentDrawingAppearance {
                colors = [
                    DiffPalette.text, DiffPalette.textSecondary, DiffPalette.lineNumber,
                    DiffPalette.addedBackground, DiffPalette.removedBackground,
                    DiffPalette.addedGutter, DiffPalette.removedGutter,
                    DiffPalette.addedMarker, DiffPalette.removedMarker,
                    DiffPalette.addedInline, DiffPalette.removedInline,
                    DiffPalette.hunkBackground, DiffPalette.hunkText,
                    DiffPalette.gutterBackground, DiffPalette.gapBackground, DiffPalette.emptyCell,
                    DiffPalette.divider, DiffPalette.findMatch, DiffPalette.findCurrent, DiffPalette.findCurrentOutline,
                    accent.diffSelection, accent.ink,
                ].map(\.cgColor)
                syntax = DiffSyntaxPalette.colors.map(\.cgColor)
            }
            var iterator = colors.makeIterator()
            func next() -> CGColor { iterator.next()! }
            text = next()
            textSecondary = next()
            lineNumber = next()
            addedBackground = next()
            removedBackground = next()
            addedGutter = next()
            removedGutter = next()
            addedMarker = next()
            removedMarker = next()
            addedInline = next()
            removedInline = next()
            hunkBackground = next()
            hunkText = next()
            gutterBackground = next()
            gapBackground = next()
            emptyCell = next()
            divider = next()
            findMatch = next()
            findCurrent = next()
            findCurrentOutline = next()
            selection = next()
            cursor = next()
            self.syntax = syntax
        }
    }
}


/// diff 内容比可视区短时，内容块的底边也要圆角（和凹槽的圆角一致），不然最后一行的底色方方正正地截在半空。
enum DiffContentClip {
    static let radius: CGFloat = UD.Layout.wellRadius

    /// 翻转坐标（y 向下）里的矩形，只圆下面两个角里选中的那几个。
    static func bottomRounded(_ rect: CGRect, radius: CGFloat = radius, left: Bool, right: Bool) -> CGPath {
        let r = min(radius, rect.width / 2, rect.height / 2)
        let path = CGMutablePath()
        path.move(to: CGPoint(x: rect.minX, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
        if right {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
            path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY), tangent2End: CGPoint(x: rect.maxX - r, y: rect.maxY), radius: r)
        } else {
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
        if left {
            path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
            path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY), tangent2End: CGPoint(x: rect.minX, y: rect.maxY - r), radius: r)
        } else {
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        }
        path.closeSubpath()
        return path
    }
}
