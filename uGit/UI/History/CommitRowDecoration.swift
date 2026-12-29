import AppKit
import GitKit
import HostingKit
import UDesignKit

/// 提交列表的行装饰提供方（M3）：头像、CI 状态，以及可见行 / CI 图标悬停与点击的回调。
/// `CommitTableView` 只负责画和报告，数据与节流在 `HistoryRowDecorations`。
protocol CommitRowDecorations: AnyObject {
    func avatar(for commit: GitCommit) -> NSImage?
    /// 第一位共同作者（`Co-authored-by`）的头像；没有共同作者或还没取到时为 nil。
    func coAuthorAvatar(for commit: GitCommit) -> NSImage?
    func checkState(for sha: String) -> CommitCheckState?
    /// 可见行变化（滚动去抖后、重载后）。`nearby` 是可见区下方一屏、上方半屏的行（下方在前），
    /// 用来预取 CI，往下翻时已经查好。
    func visibleCommitsChanged(_ commits: [GitCommit], nearby: [GitCommit])
    /// 鼠标移入（sha 非 nil）/ 移出 CI 图标。`anchor` 是图标在列表左上角原点坐标系里的矩形。
    func statusHoverChanged(sha: String?, anchor: CGRect)
    func statusClicked(sha: String, anchor: CGRect)
}

/// 一行的装饰数据。
struct CommitRowDecoration: Equatable {
    var avatar: NSImage?
    var coAuthorAvatar: NSImage? = nil
    var state: CommitCheckState?

    static func == (lhs: CommitRowDecoration, rhs: CommitRowDecoration) -> Bool {
        lhs.avatar === rhs.avatar && lhs.coAuthorAvatar === rhs.coAuthorAvatar && lhs.state == rhs.state
    }

    // 固定配色只建一次（动态 NSColor，随明暗外观解析）。
    static let placeholderFill = UD.dynNS(.white(0.10), .black(0.08))
    static let placeholderText = UD.dynNS(.white(0.55), .hex(0x8C8C8C))
    static let successColor = UD.dynNS(.hex(0x6ABE39), .hex(0x52C41A))
    static let pendingColor = UD.dynNS(.hex(0xD89614), .hex(0xFAAD14))
    static let failureColor = UD.dynNS(.hex(0xF07070), .hex(0xFF4D4F))
    static let initialFont = DrawFont.system(11, .medium)

    /// CI 图标按外观各建一套：符号图的 `paletteColors` 在第一次渲染时就定了色，同一个 `NSImage`
    /// 切换深 / 浅外观后不会重新解析动态颜色，所以颜色先按外观解析成定值、每种外观缓存一份。
    private struct CheckIcons {
        let success: NSImage?
        let pending: NSImage?
        let failure: NSImage?

        init(_ appearance: NSAppearance.Name) {
            func resolved(_ color: NSColor) -> NSColor {
                var result = color
                NSAppearance(named: appearance)?.performAsCurrentDrawingAppearance {
                    result = NSColor(cgColor: color.cgColor) ?? color
                }
                return result
            }
            success = CommitRowDecoration.symbol("checkmark.circle.fill", resolved(CommitRowDecoration.successColor))
            pending = CommitRowDecoration.symbol("clock.fill", resolved(CommitRowDecoration.pendingColor))
            failure = CommitRowDecoration.symbol("xmark.circle.fill", resolved(CommitRowDecoration.failureColor))
        }

        func icon(for state: CommitCheckState) -> NSImage? {
            switch state {
            case .success: success
            case .pending: pending
            case .failure: failure
            }
        }
    }

    private static let darkIcons = CheckIcons(.darkAqua)
    private static let lightIcons = CheckIcons(.aqua)

    /// 当前绘制外观（`NSAppearance.currentDrawing()`）下的 CI 图标；`appearance` 给出时按它取。
    static func icon(for state: CommitCheckState, appearance: NSAppearance = .currentDrawing()) -> NSImage? {
        let isDark = appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
        return (isDark ? darkIcons : lightIcons).icon(for: state)
    }

    private static func symbol(_ name: String, _ color: NSColor) -> NSImage? {
        let configuration = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(configuration)
    }

    static let smallInitialFont = DrawFont.system(8, .medium)

    /// 圆形头像；没有图时画首字母占位。`cutout` 给出时从头像里挖掉这块圆（叠放的共同作者头像压在上面，
    /// 中间留一圈透明缝，不依赖行底色——选中、悬停时都对）。
    static func drawAvatar(_ image: NSImage?, fallback: String, in rect: NSRect, cutout: NSRect? = nil, font: NSFont = initialFont) {
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        let circle = NSBezierPath(ovalIn: rect)
        circle.addClip()
        if let cutout {
            let mask = NSBezierPath(rect: rect.insetBy(dx: -1, dy: -1))
            mask.append(NSBezierPath(ovalIn: cutout))
            mask.windingRule = .evenOdd
            mask.addClip()
        }
        if let image {
            image.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high.rawValue])
            return
        }
        placeholderFill.setFill()
        circle.fill()
        let text = NSAttributedString(string: fallback.isEmpty ? "?" : fallback, attributes: [.font: font, .foregroundColor: placeholderText])
        let size = text.size()
        text.draw(at: NSPoint(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2))
    }

    /// 作者头像；有共同作者时作者头像缩到 78% 靠左上，共同作者头像（41%）叠在右下角（同 GitHub 的配对头像），
    /// 总占位仍是 `rect`，行布局不变。多位共同作者只叠第一位，其余在文字和无障碍标签里列出。
    static func drawAvatars(author: NSImage?, authorFallback: String, coAuthor: NSImage?, coAuthorFallback: String?, in rect: NSRect) {
        guard let coAuthorFallback else {
            drawAvatar(author, fallback: authorFallback, in: rect)
            return
        }
        let main = NSRect(x: rect.minX, y: rect.minY, width: rect.width * 0.78, height: rect.height * 0.78)
        let side = rect.width * 0.46
        let small = NSRect(x: rect.maxX - side, y: rect.maxY - side, width: side, height: side)
        drawAvatar(author, fallback: authorFallback, in: main, cutout: small.insetBy(dx: -1.5, dy: -1.5))
        drawAvatar(coAuthor, fallback: coAuthorFallback, in: small, font: smallInitialFont)
    }
}
