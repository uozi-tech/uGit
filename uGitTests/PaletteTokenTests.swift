import AppKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

/// AppKit 自绘部分（diff、提交表格）的配色是照 UD 语义 token 手抄的 `static let`（绘制时要
/// `NSColor` / `CGColor`，而 UD 只给 SwiftUI `Color`）。这里在浅 / 深两种外观下逐个解析，钉住
/// 「抄的值和 token 一致」，UD 调色时这里先红。
///
/// 现有的有意偏差（不在这里断言相等）：
/// - `DiffPalette.addedMarker` / `removedMarker` 浅色用更深一档（#389E0D / #CF1322），小号「+ / -」才看得清；
/// - `DiffPalette.gutterBackground` 浅色是黑 2.5%（`UD.uw02` 是 4.5%），行号栏底只要一点点区分；
/// - `DiffPalette.lineNumber` 与 `CommitRowContent.tertiaryColor` 暗夜取 text3、日间介于 text3 / text4 之间（两边一致）；
/// - `CommitRowContent.tagColor` 浅色是 #D48806（`UD.warning` 是 #FAAD14），白底上的文字要更深。
@Suite("自绘配色与 UD token")
struct PaletteTokenTests {
    private static let appearances: [NSAppearance.Name] = [.aqua, .darkAqua]

    private func components(_ color: NSColor, _ appearance: NSAppearance.Name) -> [CGFloat] {
        let resolved = UIProbe.resolve(color, in: appearance)
        return [resolved.redComponent, resolved.greenComponent, resolved.blueComponent, resolved.alphaComponent]
    }

    /// RGBA 全等（容差半个色阶）。
    private func expectSame(_ lhs: NSColor, _ rhs: NSColor, _ what: String,
                            in appearances: [NSAppearance.Name] = PaletteTokenTests.appearances,
                            sourceLocation: SourceLocation = #_sourceLocation) {
        for appearance in appearances {
            let a = components(lhs, appearance), b = components(rhs, appearance)
            let same = zip(a, b).allSatisfy { abs($0 - $1) < 0.5 / 255 }
            #expect(same, "\(what) 在 \(appearance.rawValue) 下不一致：\(a) vs \(b)", sourceLocation: sourceLocation)
        }
    }

    /// 只比 RGB（叠加色的透明度各自不同，色相必须来自同一个 token）。
    private func expectSameHue(_ lhs: NSColor, _ rhs: NSColor, _ what: String, sourceLocation: SourceLocation = #_sourceLocation) {
        for appearance in Self.appearances {
            let a = components(lhs, appearance).prefix(3), b = components(rhs, appearance).prefix(3)
            let same = zip(a, b).allSatisfy { abs($0 - $1) < 0.5 / 255 }
            #expect(same, "\(what) 在 \(appearance.rawValue) 下色相不一致：\(Array(a)) vs \(Array(b))", sourceLocation: sourceLocation)
        }
    }

    private func ns(_ color: Color) -> NSColor { NSColor(color) }

    @Test("文字层级：与 UD.text / UD.text3 一致，diff 与提交表格两边一致")
    func textTiers() {
        expectSame(DiffPalette.text, ns(UD.text), "DiffPalette.text")
        expectSame(CommitRowContent.textColor, ns(UD.text), "CommitRowContent.textColor")
        expectSame(DiffPalette.textSecondary, ns(UD.text3), "DiffPalette.textSecondary")
        expectSame(CommitRowContent.secondaryColor, ns(UD.text3), "CommitRowContent.secondaryColor")
        expectSame(DiffPalette.lineNumber, CommitRowContent.tertiaryColor, "行号 / 短 sha")
    }

    @Test("diff 语义色：新增取 success、删除取 danger、hunk 取 info")
    func diffSemantics() {
        expectSameHue(DiffPalette.addedBackground, ns(UD.success), "addedBackground")
        expectSameHue(DiffPalette.addedGutter, ns(UD.success), "addedGutter")
        expectSameHue(DiffPalette.removedBackground, ns(UD.danger), "removedBackground")
        expectSameHue(DiffPalette.removedGutter, ns(UD.danger), "removedGutter")
        expectSameHue(DiffPalette.addedInline, ns(UD.success), "addedInline")
        expectSameHue(DiffPalette.removedInline, ns(UD.danger), "removedInline")
        expectSameHue(DiffPalette.hunkBackground, ns(UD.info), "hunkBackground")
        // 标记符深色与 token 同值；浅色有意更深（见类型注释）。
        expectSame(DiffPalette.addedMarker, ns(UD.success), "addedMarker", in: [.darkAqua])
        expectSame(DiffPalette.removedMarker, ns(UD.danger), "removedMarker", in: [.darkAqua])
        #expect(UIProbe.relativeLuminance(UIProbe.resolve(DiffPalette.addedMarker, in: .aqua))
                < UIProbe.relativeLuminance(UIProbe.resolve(ns(UD.success), in: .aqua)))
    }

    @Test("提交表格的行态：悬停 = UD.rowHover；tag 取 warning")
    func commitRows() {
        expectSame(CommitRowView.hoverFill, ns(UD.rowHover), "CommitRowView.hoverFill")
        expectSameHue(CommitRowContent.tagFill, ns(UD.warning), "tagFill")
    }

    /// 选中 / 芯片的强调色来自 `AccentNSPalette`（跟随 `AccentState`，Q18）。逐个颜色钉住「同一色相」：
    /// diff 选中行、提交列表选中底、分支 / HEAD 芯片底都与 `softSpec` 同色相（暗夜的蓝是白），不能有哪一个又写死成别的颜色。
    /// 只读预建的调色板，**不写 `AccentState.shared`**。
    @Test("强调色派生色：每种强调色下选中 / 芯片底与 softSpec 同色相")
    @MainActor
    func accentDerivedFills() {
        for color in AccentColor.allCases {
            let palette = AccentNSPalette.palette(for: color)
            // 和 SwiftUI 的淡底走同一条规则：都是强调色本色。
            let soft = UD.dynNS(color.softSpec(dark: true), color.softSpec(dark: false))
            expectSameHue(palette.diffSelection, soft, "\(color) diff 选中行")
            expectSameHue(palette.rowSelected, soft, "\(color) 提交列表选中底")
            expectSameHue(palette.chipFill, soft, "\(color) 分支芯片底")
            expectSameHue(palette.headFill, soft, "\(color) HEAD 芯片底")
        }
    }

    /// 提交列表选中底与 SwiftUI 列表的选中底同值（默认的蓝：暗夜 34% / 日间 12%）。uAppKit 1.21.0 起 `UD.rowSelected` 跟随
    /// `AccentState.shared`（会读到开发机真实的强调色），所以拿默认强调色的那一套和 nonisolated 的
    /// `UD.rowSelectedDefault`（= 默认强调色下的 `rowSelected`）比——默认值取自一个全新的私有
    /// `AccentState`，不读用户设置。各强调色下的跟随由上面 `accentDerivedFills` 钉同色相。
    @Test("默认强调色下提交列表选中底 = UD.rowSelectedDefault")
    @MainActor
    func rowSelectedMatchesToken() {
        let suite = "uGitTests.palette.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        let palette = AccentNSPalette.resolve(AccentState(defaults: defaults))
        expectSame(palette.rowSelected, ns(UD.rowSelectedDefault), "AccentNSPalette.rowSelected（默认强调色）")
    }
}
