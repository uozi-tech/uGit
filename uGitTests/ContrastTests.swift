import AppKit
import GitGraphKit
import HostingKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

/// 暗夜（以及能顾及的日间）可读性守卫：自绘文字 / 线条叠在真实底色上的 WCAG 对比度。
/// 半透明底一律先合成到它所在的面上（卡面 `UD.panel` #1C1C1E / 白，diff 区 `UD.termBg` #000 / 白）再算。
@Suite("自绘配色对比度")
@MainActor
struct ContrastTests {
    private struct RGB {
        var r: CGFloat, g: CGFloat, b: CGFloat

        var spec: UD.ColorSpec { UD.ColorSpec(r: r, g: g, b: b, a: 1) }
    }

    private static let card = RGB(r: 0x14 / 255.0, g: 0x14 / 255.0, b: 0x14 / 255.0)
    private static let black = RGB(r: 0, g: 0, b: 0)
    private static let white = RGB(r: 1, g: 1, b: 1)

    private func resolved(_ color: NSColor, _ appearance: NSAppearance.Name) -> NSColor {
        UIProbe.resolve(color, in: appearance)
    }

    /// `color`（可半透明）叠在不透明的 `base` 上。
    private func composite(_ color: NSColor, over base: RGB) -> RGB {
        let a = color.alphaComponent
        return RGB(r: color.redComponent * a + base.r * (1 - a),
                   g: color.greenComponent * a + base.g * (1 - a),
                   b: color.blueComponent * a + base.b * (1 - a))
    }

    private func contrast(_ text: NSColor, on fill: NSColor, over base: RGB, _ appearance: NSAppearance.Name) -> CGFloat {
        let background = composite(resolved(fill, appearance), over: base)
        let foreground = composite(resolved(text, appearance), over: background)
        return WCAG.contrast(foreground.spec, background.spec)
    }

    @Test("WCAG 公式：黑白 21:1、同色 1:1")
    func formula() {
        #expect(abs(WCAG.contrast(.hex(0x000000), .hex(0xFFFFFF)) - 21) < 0.01)
        #expect(abs(WCAG.contrast(.hex(0x1668DC), .hex(0x1668DC)) - 1) < 0.001)
    }

    /// 分支 / HEAD 芯片的小号文字（10.5pt）：暗夜五种强调色都 ≥ 4.5:1。
    @Test("暗夜分支 / HEAD 芯片文字 ≥ 4.5:1（五种强调色）")
    func branchChipsDark() {
        for color in AccentColor.allCases {
            let palette = AccentNSPalette.palette(for: color)
            let branch = contrast(palette.chipInk, on: palette.chipFill, over: Self.card, .darkAqua)
            let head = contrast(palette.chipInk, on: palette.headFill, over: Self.card, .darkAqua)
            #expect(branch >= 4.5, "\(color) 分支芯片 \(branch)")
            #expect(head >= 4.5, "\(color) HEAD 芯片 \(head)")
        }
    }

    @Test("日间分支 / HEAD 芯片文字 ≥ 4.5:1（五种强调色）")
    func branchChipsLight() {
        for color in AccentColor.allCases {
            let palette = AccentNSPalette.palette(for: color)
            let branch = contrast(palette.chipInk, on: palette.chipFill, over: Self.white, .aqua)
            let head = contrast(palette.chipInk, on: palette.headFill, over: Self.white, .aqua)
            #expect(branch >= 4.5, "\(color) 分支芯片（日间）\(branch)")
            #expect(head >= 4.5, "\(color) HEAD 芯片（日间）\(head)")
        }
    }

    @Test("remote / stash 芯片文字 ≥ 4.5:1")
    func neutralChips() {
        let dark = contrast(CommitRowContent.neutralChipText, on: CommitRowContent.neutralFill, over: Self.card, .darkAqua)
        let light = contrast(CommitRowContent.neutralChipText, on: CommitRowContent.neutralFill, over: Self.white, .aqua)
        #expect(dark >= 4.5, "暗夜 \(dark)")
        #expect(light >= 4.5, "日间 \(light)")
    }

    @Test("实心强调色上的文字 ≥ 3:1（五种强调色，深浅两种外观）")
    func onAccent() {
        let clear = NSColor.clear
        for color in AccentColor.allCases {
            let palette = AccentNSPalette.palette(for: color)
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                let base = composite(resolved(palette.accent, appearance), over: Self.white)
                let ratio = contrast(palette.onAccent, on: clear, over: base, appearance)
                #expect(ratio >= 3, "\(color) \(appearance.rawValue) \(ratio)")
            }
        }
    }

    /// 短 sha / 行号取 text3 档（白 45%）。行号叠在 3.5% 的槽底上、只做定位用，门槛放到 4.2。
    @Test("暗夜短 sha ≥ 4.5:1、diff 行号 ≥ 4.2:1")
    func tertiaryText() {
        let sha = contrast(CommitRowContent.tertiaryColor, on: .clear, over: Self.card, .darkAqua)
        let graphSha = contrast(GraphStyle.tertiaryColor, on: .clear, over: Self.card, .darkAqua)
        let lineNumber = contrast(DiffPalette.lineNumber, on: DiffPalette.gutterBackground, over: Self.black, .darkAqua)
        #expect(sha >= 4.5, "提交列表短 sha \(sha)")
        #expect(graphSha >= 4.5, "图谱短 sha \(graphSha)")
        #expect(lineNumber >= 4.2, "diff 行号 \(lineNumber)")
    }

    @Test("查找的当前匹配上正文仍 ≥ 4.5:1；当前匹配比其余匹配更显眼")
    func findHighlights() {
        for (appearance, base) in [(NSAppearance.Name.darkAqua, Self.black), (.aqua, Self.white)] {
            let current = contrast(DiffPalette.text, on: DiffPalette.findCurrent, over: base, appearance)
            let other = contrast(DiffPalette.text, on: DiffPalette.findMatch, over: base, appearance)
            #expect(current >= 4.5, "\(appearance.rawValue) 当前匹配 \(current)")
            #expect(other >= 4.5, "\(appearance.rawValue) 其余匹配 \(other)")
            #expect(resolved(DiffPalette.findCurrent, appearance).alphaComponent
                    > resolved(DiffPalette.findMatch, appearance).alphaComponent)
        }
    }

    @Test("文件状态徽标：暗夜 D / R 字母 ≥ 4.5:1；D 暗夜取 dangerHover、日间取 danger")
    func fileStatusBadge() {
        let deleted = FileStatusBadge.nativeStyle(for: "D").ink
        let deletedDark = contrast(deleted, on: FileStatusBadge.nativeStyle(for: "D").fill, over: Self.card, .darkAqua)
        #expect(deletedDark >= 4.5, "D \(deletedDark)")
        func same(_ a: NSColor, _ b: Color, _ appearance: NSAppearance.Name) -> Bool {
            let x = resolved(a, appearance), y = resolved(NSColor(b), appearance)
            return abs(x.redComponent - y.redComponent) < 0.003 && abs(x.greenComponent - y.greenComponent) < 0.003
                && abs(x.blueComponent - y.blueComponent) < 0.003
        }
        #expect(same(deleted, UD.dangerHover, .darkAqua))
        #expect(same(deleted, UD.danger, .aqua))

        let renamed = contrast(FileStatusBadge.nativeStyle(for: "R").ink, on: FileStatusBadge.nativeStyle(for: "R").fill,
                               over: Self.card, .darkAqua)
        #expect(renamed >= 4.5, "R \(renamed)")
    }

    @Test("图谱泳道色：日间在白底上 ≥ 3:1，暗夜保持原调色板")
    func graphLanes() {
        for (index, hex) in GraphPalette.hexColors.enumerated() {
            let lane = GraphStyle.laneColors[index]
            let light = contrast(lane, on: .clear, over: Self.white, .aqua)
            #expect(light >= 3, "泳道 \(index) 日间 \(light)")
            let dark = resolved(lane, .darkAqua)
            #expect(abs(dark.redComponent - CGFloat((hex >> 16) & 0xFF) / 255) < 0.003)
            #expect(abs(dark.greenComponent - CGFloat((hex >> 8) & 0xFF) / 255) < 0.003)
            #expect(abs(dark.blueComponent - CGFloat(hex & 0xFF) / 255) < 0.003)
        }
    }

    @Test("CI 图标按外观各取一份，颜色是该外观下的定值")
    func checkIconsPerAppearance() {
        let dark = CommitRowDecoration.icon(for: .success, appearance: NSAppearance(named: .darkAqua)!)
        let light = CommitRowDecoration.icon(for: .success, appearance: NSAppearance(named: .aqua)!)
        #expect(dark != nil && light != nil)
        #expect(dark !== light)
        #expect(CommitRowDecoration.icon(for: .success, appearance: NSAppearance(named: .darkAqua)!) === dark)
    }
}
