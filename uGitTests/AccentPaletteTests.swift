import AppKit
import Foundation
import Testing
import UDesignKit
@testable import uGit

/// Q18：AppKit 自绘视图的强调色跟随 `AccentState`。
///
/// 只用 `AccentState(defaults:)` + 私有 `UserDefaults(suiteName:)` 的实例，**不写 `AccentState.shared`**
/// （那是用户的真实设置）。
@Suite("强调色跟随 AccentState")
@MainActor
struct AccentPaletteTests {
    private func makeState() -> (AccentState, UserDefaults, String) {
        let suite = "uGitTests.accent.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        return (AccentState(defaults: defaults), defaults, suite)
    }

    /// 在指定外观下把动态颜色解析成 sRGB 分量。
    private func components(_ color: NSColor, dark: Bool) -> [CGFloat] {
        var result: [CGFloat] = []
        NSAppearance(named: dark ? .darkAqua : .aqua)!.performAsCurrentDrawingAppearance {
            let rgb = color.usingColorSpace(.sRGB)!
            result = [rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent]
        }
        return result
    }

    private func components(_ spec: UD.ColorSpec) -> [CGFloat] {
        [spec.r, spec.g, spec.b, spec.a]
    }

    private func close(_ a: [CGFloat], _ b: [CGFloat]) -> Bool {
        zip(a, b).allSatisfy { abs($0 - $1) < 0.002 }
    }

    @Test("解析结果随强调色变化；深 / 浅外观各取对应色值与透明度")
    func resolvesSelectedAccent() {
        let (state, defaults, suite) = makeState()
        defer { defaults.removePersistentDomain(forName: suite) }
        #expect(state.selected == .blue)
        #expect(AccentNSPalette.resolve(state).color == .blue)

        for color in AccentColor.allCases {
            state.selected = color
            let palette = AccentNSPalette.resolve(state)
            #expect(palette.color == color)
            #expect(close(components(palette.accent, dark: true), components(color.accentSpec(dark: true))))
            #expect(close(components(palette.accent, dark: false), components(color.accentSpec(dark: false))))
            #expect(close(components(palette.diffSelection, dark: true), components(darkTint(color, 0.28, deep: 0.36))))
            #expect(close(components(palette.rowSelected, dark: false), components(color.accentSpec(dark: false).withAlpha(0.12))))
            #expect(close(components(palette.headFill, dark: true), components(darkTint(color, 0.22, deep: 0.36))))
            #expect(close(components(palette.ink, dark: true), components(color.inkSpec(dark: true))))
            #expect(close(components(palette.ink, dark: false), components(color.inkSpec(dark: false))))
        }
        // 不同颜色确实不同（不是又写死了一种）。
        state.selected = .green
        let green = components(AccentNSPalette.resolve(state).accent, dark: false)
        state.selected = .red
        #expect(!close(green, components(AccentNSPalette.resolve(state).accent, dark: false)))
    }

    @Test("按颜色预建并缓存：同一颜色每次拿到同一个对象，绘制时不新建颜色")
    func palettesAreCached() {
        let (state, defaults, suite) = makeState()
        defer { defaults.removePersistentDomain(forName: suite) }
        state.selected = .purple
        let first = AccentNSPalette.resolve(state)
        #expect(first === AccentNSPalette.resolve(state))
        #expect(first === AccentNSPalette.palette(for: .purple))
        #expect(first.accent === AccentNSPalette.palette(for: .purple).accent)
        #expect(AccentNSPalette.palette(for: .orange) !== first)
    }

    @Test("强调色变化时回调（视图据此失效缓存并重绘），回调里读到的是新值；cancel 后不再回调")
    func observerFiresAfterChange() async throws {
        let (state, defaults, suite) = makeState()
        defer { defaults.removePersistentDomain(forName: suite) }
        var seen: [AccentColor] = []
        let observer = AccentChangeObserver(state: state) { seen.append(state.selected) }

        state.selected = .orange
        try await waitUntil { seen.count == 1 }
        #expect(seen == [.orange])

        state.selected = .green
        try await waitUntil { seen.count == 2 }
        #expect(seen == [.orange, .green])

        observer.cancel()
        state.selected = .red
        for _ in 0..<20 { await Task.yield() }
        #expect(seen == [.orange, .green])
    }

    /// 暗夜淡底的期望值：都是强调色本色，蓝偏深、叠得更多（uAppKit 2.3.8 起）。
    private func darkTint(_ color: AccentColor, _ alpha: CGFloat, deep: CGFloat) -> UD.ColorSpec {
        color.accentSpec(dark: true).withAlpha(color == .blue ? deep : alpha)
    }

    @Test("暗夜选蓝色时淡底是主蓝、指示线是亮一档的蓝；日间都是主蓝")
    func blueStaysBlueInDark() {
        let blue = AccentNSPalette.palette(for: .blue)
        for fill in [blue.rowSelected, blue.diffSelection, blue.chipFill, blue.headFill] {
            #expect(close(Array(components(fill, dark: true).prefix(3)),
                          Array(components(AccentColor.blue.accentSpec(dark: true)).prefix(3))))
            #expect(close(Array(components(fill, dark: false).prefix(3)),
                          Array(components(AccentColor.blue.accentSpec(dark: false)).prefix(3))))
        }
        let dark = DiffPalette.Resolved(appearance: NSAppearance(named: .darkAqua)!, accent: blue)
        let cursor = NSColor(cgColor: dark.cursor)!.usingColorSpace(.sRGB)!
        #expect(close([cursor.redComponent, cursor.greenComponent, cursor.blueComponent], Array(components(AccentColor.blue.inkSpec(dark: true)).prefix(3))))
    }

    @Test("diff 配色按传入的强调色解析选中行")
    func diffPaletteUsesAccent() {
        let dark = NSAppearance(named: .darkAqua)!
        let red = DiffPalette.Resolved(appearance: dark, accent: .palette(for: .red))
        let blue = DiffPalette.Resolved(appearance: dark, accent: .palette(for: .blue))
        #expect(red.selection != blue.selection)
        let rgb = NSColor(cgColor: red.selection)!.usingColorSpace(.sRGB)!
        #expect(close([rgb.redComponent, rgb.greenComponent, rgb.blueComponent, rgb.alphaComponent],
                      components(AccentColor.red.accentSpec(dark: true).withAlpha(0.28))))
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition() {
            guard ContinuousClock.now < deadline else {
                Issue.record("timed out")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}

// 源码守卫「uGit/UI 不写死 AccentColor.<颜色>」在 SourceGuardTests.noHardcodedAccentInUI。
