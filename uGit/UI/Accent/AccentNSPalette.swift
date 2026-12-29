import AppKit
import Observation
import SwiftUI
import UDesignKit

/// AppKit 自绘视图用的强调色，跟随 UDesignKit 的 App 内强调色 `AccentState`（计划 §9 Q18）。
///
/// 做法同 UDesignKit 的 `AccentPalette`：每种 `AccentColor` 预建一套动态 `NSColor`（`UD.dynNS`，深 / 浅两套，
/// 随外观自动解析），只建一次、按当前强调色查表，绘制时不新建颜色对象。视图用 `AccentChangeObserver`
/// 在强调色变化时失效自己的解析缓存并重绘。
///
/// `uGit/UI` 里不要直接写 `AccentColor.<具体颜色>`（源码守卫测试会拦），一律经这里或 `UD.accent*`。
final class AccentNSPalette {
    let color: AccentColor
    /// 强调色本色，只当实心底（同 `UD.accent`）；文字、图标、指示线用 `ink` / `chipInk`。
    let accent: NSColor
    /// 文字 / 图标 / 指示线档（同 `UD.accentInk`：取 `inkSpec`，暗夜提亮）。
    let ink: NSColor
    /// 分支 / HEAD 芯片上的小号文字：在 `ink` 上再拉开一点，保证叠在芯片底（`chipFill` / `headFill`，
    /// 暗夜合成在 #121212、日间在白底上）时五种强调色都 ≥ 4.5:1——暗夜向白混 12%，日间加深到 72%。
    let chipInk: NSColor
    /// 实心强调色底上的文字：蓝 / 紫 / 红底白字，绿 / 橙等亮色底黑字（见 `textSpec(on:)`）。
    let onAccent: NSColor
    /// `onAccent` 的 SwiftUI 版（`body` 里经 `resolve()` 取，不现建颜色）。
    let onAccentText: Color
    // 下面几档淡底，暗夜的蓝本身就深，要叠得更多才看得出（uAppKit 2.3.8 起）；再多上面的字就不到 4.5:1。

    /// 提交列表选中行底：20% / 12%，暗夜的蓝 34%（同 `UD.rowSelected`）。
    let rowSelected: NSColor
    /// diff 选中行：28% / 20%，暗夜的蓝 36%。
    let diffSelection: NSColor
    /// 分支芯片底：14% / 12%，暗夜的蓝 28%（同 `UD.accentTint`）。
    let chipFill: NSColor
    /// 当前分支（HEAD）芯片底：22% / 22%（暗夜原 32% 太实，压住文字），暗夜的蓝 36%。
    let headFill: NSColor

    init(_ color: AccentColor) {
        self.color = color
        // 哪些强调色在暗夜偏深，uAppKit 只在 `softSpec` 上看得出：偏深的那种淡底叠得比 10% 多。
        let isDeepInDark = color.softSpec(dark: true).a > 0.15
        func tinted(_ dark: CGFloat, _ light: CGFloat, deepDark: CGFloat) -> NSColor {
            UD.dynNS(color.accentSpec(dark: true).withAlpha(isDeepInDark ? deepDark : dark),
                     color.accentSpec(dark: false).withAlpha(light))
        }
        accent = UD.dynNS(color.accentSpec(dark: true), color.accentSpec(dark: false))
        ink = UD.dynNS(color.inkSpec(dark: true), color.inkSpec(dark: false))
        chipInk = UD.dynNS(color.inkSpec(dark: true).mixedWithWhite(0.12), color.inkSpec(dark: false).brightened(0.72))
        onAccent = UD.dynNS(Self.textSpec(on: color.accentSpec(dark: true)),
                            Self.textSpec(on: color.accentSpec(dark: false)))
        onAccentText = Color(nsColor: onAccent)
        rowSelected = tinted(0.20, 0.12, deepDark: 0.34)
        diffSelection = tinted(0.28, 0.20, deepDark: 0.36)
        chipFill = tinted(0.14, 0.12, deepDark: 0.28)
        headFill = tinted(0.22, 0.22, deepDark: 0.36)
    }

    /// 不透明底 `background` 上的文字：默认白字；白字够不到 3:1
    /// （绿、橙这类亮底）时改黑字。
    static func textSpec(on background: UD.ColorSpec) -> UD.ColorSpec {
        let white = UD.ColorSpec.white(1)
        return WCAG.contrast(white, background) >= 3 ? white : .hex(0x000000)
    }

    private static let palettes: [AccentColor: AccentNSPalette] =
        Dictionary(uniqueKeysWithValues: AccentColor.allCases.map { ($0, AccentNSPalette($0)) })

    /// 某个强调色的那一套（预建，同一颜色总是同一个对象）。
    static func palette(for color: AccentColor) -> AccentNSPalette {
        palettes[color] ?? AccentNSPalette(color)
    }

    /// `state` 当前强调色的那一套。默认读 App 的 `AccentState.shared`。
    static func resolve(_ state: AccentState = .shared) -> AccentNSPalette {
        palette(for: state.selected)
    }
}

/// 观察 `AccentState.selected`，变化后（值已经写入）回调一次并继续观察，直到对象释放或 `cancel()`。
///
/// `withObservationTracking` 的 onChange 在值改变**之前**触发、只触发一次：这里转到主线程下一轮再回调，
/// 回调里读到的已是新值，然后重新注册。
final class AccentChangeObserver {
    private let state: AccentState
    private let onChange: () -> Void
    private var isActive = true

    init(state: AccentState = .shared, onChange: @escaping () -> Void) {
        self.state = state
        self.onChange = onChange
        track()
    }

    func cancel() {
        isActive = false
    }

    private func track() {
        guard isActive else { return }
        withObservationTracking {
            _ = state.selected
        } onChange: { [weak self] in
            Task { @MainActor in self?.fire() }
        }
    }

    private func fire() {
        guard isActive else { return }
        onChange()
        track()
    }
}
