import AppKit
import SwiftUI
import UDesignKit

/// 文件状态字母徽标（M / A / D / R / C / T / U / ?）：语义色 14% 方块底 + 语义色字母。
enum FileStatusBadge {
    // 固定配色提成静态常量（见 CLAUDE.md：body 里不现建颜色）。
    private static let addedFill = UD.success.opacity(0.14)
    private static let deletedFill = UD.danger.opacity(0.14)
    private static let modifiedFill = UD.warning.opacity(0.14)
    private static let conflictFill = UD.caution.opacity(0.16)
    /// 删除字母：暗夜 `UD.danger` 落在 14% 红底上只有 ≈3.6:1，换更亮的 `UD.dangerHover`（≈5:1）；日间仍用 `UD.danger`。
    private static let deletedInk = Color(nsColor: AppearanceColor.nsColor(dark: UD.dangerHover, light: UD.danger))

    /// AppKit 自绘的行（`NativeRow`）用的同一套颜色。
    static func nativeStyle(for code: Character) -> (ink: NSColor, fill: NSColor) {
        switch code {
        case "A", "?": (nativeSuccess, nativeAddedFill)
        case "D": (nativeDeletedInk, nativeDeletedFill)
        case "R", "C": (AccentNSPalette.resolve().ink, AccentNSPalette.resolve().chipFill)
        case "U": (nativeCaution, nativeConflictFill)
        default: (nativeWarning, nativeModifiedFill)
        }
    }

    private static let nativeSuccess = NSColor(UD.success)
    private static let nativeWarning = NSColor(UD.warning)
    private static let nativeCaution = NSColor(UD.caution)
    private static let nativeDeletedInk = NSColor(deletedInk)
    private static let nativeAddedFill = NSColor(addedFill)
    private static let nativeDeletedFill = NSColor(deletedFill)
    private static let nativeModifiedFill = NSColor(modifiedFill)
    private static let nativeConflictFill = NSColor(conflictFill)

    static func label(for code: Character) -> String {
        switch code {
        case "A": String(localized: "新增")
        case "?": String(localized: "未跟踪")
        case "D": String(localized: "删除")
        case "R": String(localized: "重命名")
        case "C": String(localized: "复制")
        case "T": String(localized: "类型变化")
        case "U": String(localized: "冲突")
        default: String(localized: "修改")
        }
    }
}

/// `FileStatusBadge` 的 AppKit 版。
final class FileStatusBadgeView: NSView {
    var code: Character = "M" { didSet { if code != oldValue { apply() } } }
    private static let font = DrawFont.mono(10, .semibold)

    init() {
        super.init(frame: .zero)
        NSLayoutConstraint.activate([widthAnchor.constraint(equalToConstant: 16), heightAnchor.constraint(equalToConstant: 16)])
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        apply()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func apply() {
        toolTip = FileStatusBadge.label(for: code)
        setAccessibilityLabel(FileStatusBadge.label(for: code))
        needsDisplay = true
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let style = FileStatusBadge.nativeStyle(for: code)
        style.fill.setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 4, yRadius: 4).fill()
        let text = NSAttributedString(string: String(code == "?" ? "+" : code), attributes: [.font: Self.font, .foregroundColor: style.ink]), size = text.size()
        text.draw(at: NSPoint(x: bounds.midX - size.width / 2, y: bounds.midY - size.height / 2))
    }
}
