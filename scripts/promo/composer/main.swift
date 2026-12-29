// uGit 宣传片合成器（30 秒主版，16:9 1920×1080，30fps，H.264）。
//
// 输入：`PromoRender` 渲染出的真实界面 PNG + manifest（scripts/promo/render-frames.sh），
// 输出：MP4（可选再出一张逐镜抽帧拼图）。画面合成全在这里：窗口外框与阴影、镜头推拉、叠化、
// 窗口滑入、光标与点击、逐字字幕、仿终端（第 1 镜）、片尾。只用 AVFoundation + AppKit / CoreGraphics，
// 不引入 Node / Remotion。分镜与取舍见 docs/promo.md。
//
// 用法：promo-composer --frames <build/promo/frames/dark> --icon <图标 .app 或 PNG> --out <mp4> [--contact-sheet <png>]

import AppKit
import AVFoundation
import Foundation

// MARK: - 参数

struct Options {
    var frames = ""
    var icon = ""
    var out = ""
    var contactSheet: String?

    static func parse() -> Options {
        var options = Options()
        var arguments = CommandLine.arguments.dropFirst().makeIterator()
        while let flag = arguments.next() {
            let value = arguments.next() ?? ""
            switch flag {
            case "--frames": options.frames = value
            case "--icon": options.icon = value
            case "--out": options.out = value
            case "--contact-sheet": options.contactSheet = value
            default: fail("未知参数 \(flag)")
            }
        }
        if options.frames.isEmpty || options.out.isEmpty || options.icon.isEmpty {
            fail("用法：promo-composer --frames <目录> --icon <png> --out <mp4> [--contact-sheet <png>]")
        }
        return options
    }
}

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(1)
}

// MARK: - manifest（与 uGitTests/Promo/PromoRenderTests.swift 的 Manifest 对应）

struct Manifest: Decodable {
    struct Frame: Decodable {
        var file: String
        var holdMs: Int
        var note: String
        var cursor: [Double]?
        var click: Bool
    }

    struct Shot: Decodable {
        var frames: [Frame]
        var focus: [String: [Double]]
    }

    var appearance: String
    var window: [Double]
    var scale: Double
    var shots: [String: Shot]
    var metrics: [String: Double]
}

// MARK: - 基础几何

let canvas = CGSize(width: 1920, height: 1080)
let fps = 30
let totalDuration = 30.0
/// 窗口（1280×800pt）在「全景」时占的画布区域。
let stage = CGRect(x: 240, y: 46, width: 1440, height: 900)
let windowSize = CGSize(width: 1280, height: 800)
let fullView = CGRect(origin: .zero, size: windowSize)

func clamp(_ value: Double, _ low: Double = 0, _ high: Double = 1) -> Double { min(max(value, low), high) }
func lerp(_ a: Double, _ b: Double, _ t: Double) -> Double { a + (b - a) * t }
func easeInOut(_ t: Double) -> Double { let t = clamp(t); return t < 0.5 ? 4 * t * t * t : 1 - pow(-2 * t + 2, 3) / 2 }
func easeOut(_ t: Double) -> Double { let t = clamp(t); return 1 - pow(1 - t, 3) }

func lerp(_ a: CGRect, _ b: CGRect, _ t: Double) -> CGRect {
    CGRect(x: lerp(a.minX, b.minX, t), y: lerp(a.minY, b.minY, t), width: lerp(a.width, b.width, t), height: lerp(a.height, b.height, t))
}

func lerp(_ a: CGPoint, _ b: CGPoint, _ t: Double) -> CGPoint {
    CGPoint(x: lerp(a.x, b.x, t), y: lerp(a.y, b.y, t))
}

func rect(_ values: [Double]?) -> CGRect? {
    guard let values, values.count == 4 else { return nil }
    return CGRect(x: values[0], y: values[1], width: values[2], height: values[3])
}

/// 以 `focus` 为中心、宽 `width` 的取景框（画面比例与窗口一致），尽量不出窗口边界。
func view(around focus: CGRect, width: Double) -> CGRect {
    let height = width * windowSize.height / windowSize.width
    var x = focus.midX - width / 2
    var y = focus.midY - height / 2
    x = clamp(x, 0, windowSize.width - width)
    y = clamp(y, 0, windowSize.height - height)
    return CGRect(x: x, y: y, width: width, height: height)
}

// MARK: - 配色

struct Theme {
    var background: (NSColor, NSColor)
    var glow: NSColor
    var text: NSColor
    var secondary: NSColor
    var windowStroke: NSColor
    var shadow: NSColor

    static let accent = NSColor(srgbRed: 0.24, green: 0.52, blue: 1.0, alpha: 1)

    static func make(_ appearance: String) -> Theme {
        if appearance == "light" {
            return Theme(background: (NSColor(white: 0.965, alpha: 1), NSColor(srgbRed: 0.90, green: 0.91, blue: 0.94, alpha: 1)),
                         glow: accent.withAlphaComponent(0.10), text: NSColor(white: 0.09, alpha: 1),
                         secondary: NSColor(white: 0.38, alpha: 1), windowStroke: NSColor(white: 0, alpha: 0.12),
                         shadow: NSColor(white: 0, alpha: 0.28))
        }
        return Theme(background: (NSColor(srgbRed: 0.043, green: 0.047, blue: 0.063, alpha: 1),
                                  NSColor(srgbRed: 0.085, green: 0.092, blue: 0.12, alpha: 1)),
                     glow: accent.withAlphaComponent(0.16), text: NSColor(white: 0.97, alpha: 1),
                     secondary: NSColor(white: 0.62, alpha: 1), windowStroke: NSColor(white: 1, alpha: 0.10),
                     shadow: NSColor(white: 0, alpha: 0.6))
    }
}

// MARK: - 素材

final class FrameStore {
    let root: URL
    private var cache: [String: CGImage] = [:]
    private var order: [String] = []

    init(root: URL) { self.root = root }

    func image(_ file: String) -> CGImage {
        if let image = cache[file] { return image }
        let url = root.appendingPathComponent(file)
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary)
        else { fail("读不到帧 \(url.path)") }
        cache[file] = image
        order.append(file)
        if order.count > 10 { cache[order.removeFirst()] = nil }
        return image
    }
}

// MARK: - 一个真实界面镜头：帧序列铺满时长 + 镜头 + 光标

struct AppShot {
    let name: String
    let frames: [Manifest.Frame]
    let starts: [Double]
    let holds: [Double]
    let duration: Double
    let cameras: [CGRect]

    /// `camera(frameIndex, focus)` 给每一帧一个取景框；换帧时 0.6s 缓动过去。
    init(name: String, shot: Manifest.Shot, duration: Double, camera: (Int, [String: CGRect]) -> CGRect) {
        self.name = name
        frames = shot.frames
        self.duration = duration
        let weights = shot.frames.map { Double(max($0.holdMs, 1)) }
        let total = weights.reduce(0, +)
        holds = weights.map { $0 / total * duration }
        var t = 0.0
        var starts: [Double] = []
        for hold in holds { starts.append(t); t += hold }
        self.starts = starts
        let focus = shot.focus.compactMapValues { rect($0) }
        cameras = shot.frames.indices.map { camera($0, focus) }
    }

    func index(at t: Double) -> Int {
        var result = 0
        for (i, start) in starts.enumerated() where t >= start { result = i }
        return result
    }

    func camera(at t: Double) -> CGRect {
        let i = index(at: t)
        guard i > 0 else { return cameras[0] }
        return lerp(cameras[i - 1], cameras[i], easeInOut((t - starts[i]) / 0.6))
    }

    /// 光标位置（窗口坐标）、可见度、点击后经过的时间。
    func cursor(at t: Double) -> (CGPoint, Double, Double?)? {
        let i = index(at: t)
        guard let current = frames[i].cursor.map({ CGPoint(x: $0[0], y: $0[1]) }) else { return nil }
        let local = t - starts[i]
        let previous = i > 0 ? frames[i - 1].cursor.map { CGPoint(x: $0[0], y: $0[1]) } : nil
        var point = current
        var alpha = 1.0
        if let previous {
            point = lerp(previous, current, easeInOut(local / min(0.35, holds[i] * 0.8)))
        } else {
            alpha = clamp(local / 0.2)
        }
        // 点击：移到位之后才按下。
        let clickAt = previous == nil ? 0.0 : min(0.35, holds[i] * 0.8)
        let click = frames[i].click && local >= clickAt ? local - clickAt : nil
        return (point, alpha, click)
    }
}

// MARK: - 画家

final class Painter {
    let theme: Theme
    let store: FrameStore
    let manifest: Manifest
    let icon: NSImage
    let shots: [String: AppShot]
    let speedCaption: String
    let speedBadge: String

    init(manifest: Manifest, store: FrameStore, icon: NSImage) {
        self.manifest = manifest
        self.store = store
        self.icon = icon
        theme = Theme.make(manifest.appearance)
        let ms = Int(manifest.metrics["firstPageMs"] ?? 0)
        let commits = Int(manifest.metrics["largeCommits"] ?? 0)
        let wan = commits % 10000 == 0 ? "\(commits / 10000)" : String(format: "%.1f", Double(commits) / 10000)
        speedCaption = "\(wan) 万次提交，首屏 \(ms) 毫秒。"
        speedBadge = "首屏 \(ms) ms · \(commits.formatted()) 次提交"

        func shot(_ name: String, _ duration: Double, _ camera: @escaping (Int, [String: CGRect], [Manifest.Frame]) -> CGRect) -> AppShot? {
            guard let data = manifest.shots[name] else { return nil }
            return AppShot(name: name, shot: data, duration: duration) { camera($0, $1, data.frames) }
        }
        var shots: [String: AppShot] = [:]
        shots["review"] = shot("review", 2.6) { _, _, _ in fullView }
        shots["staging"] = shot("staging", 4.0) { i, focus, frames in
            guard i > 0, let selection = focus["selection"] else { return fullView }
            if frames[i].note.hasPrefix("选中") || frames[i].note.hasPrefix("光标"), let button = focus["stageButton"] {
                return view(around: selection.union(button), width: 900)
            }
            return view(around: selection.union(focus["stageButton"] ?? selection), width: 960)
        }
        shots["ai"] = shot("ai", 3.0) { i, focus, _ in
            guard i > 0, let editor = focus["editor"] else { return fullView }
            return view(around: editor, width: 620)
        }
        shots["hosting"] = shot("hosting", 3.0) { i, _, frames in
            frames[i].note == "PR 列表" ? fullView : CGRect(x: 30, y: 30, width: 800, height: 500)
        }
        shots["speed"] = shot("speed", 4.0) { i, _, frames in
            let note = frames[i].note
            if note.hasPrefix("输入") || note == "过滤结果" || note == "⌘K 弹出" { return view(around: CGRect(x: 360, y: 330, width: 560, height: 160), width: 1040) }
            if note.hasPrefix("滚动") { return CGRect(x: 20, y: 20, width: 900, height: 562.5) }
            return fullView
        }
        shots["graph"] = shot("graph", 4.0) { i, _, frames in
            frames[i].note == "工作树" ? CGRect(x: 30, y: 30, width: 880, height: 550) : view(around: CGRect(x: 60, y: 120, width: 600, height: 520), width: 1000)
        }
        shots["assistant"] = shot("assistant", 3.0) { i, _, _ in
            i == 0 ? fullView : CGRect(x: 500, y: 26, width: 780, height: 487.5)
        }
        self.shots = shots
    }

    // MARK: 时间线

    struct Segment {
        var name: String
        var start: Double
        var end: Double
        var caption: String?
    }

    lazy var timeline: [Segment] = [
        Segment(name: "terminal", start: 0, end: 2.6, caption: "agent 改完了。"),
        Segment(name: "review", start: 2.4, end: 5.0, caption: "剩下的交给你。"),
        Segment(name: "staging", start: 5.0, end: 9.0, caption: "只收下想要的那几行。"),
        Segment(name: "ai", start: 9.0, end: 12.0, caption: "提交说明，AI 起草。"),
        Segment(name: "hosting", start: 12.0, end: 15.0, caption: "Gitea、GitHub，PR 与 CI 一眼看全。"),
        Segment(name: "speed", start: 15.0, end: 19.0, caption: speedCaption),
        Segment(name: "graph", start: 19.0, end: 23.0, caption: "Graph、Worktree，老功能一个不少。"),
        Segment(name: "assistant", start: 23.0, end: 26.0, caption: "内置助手，懂你的仓库。"),
        Segment(name: "ending", start: 26.0, end: 30.0, caption: nil),
    ]

    static let crossfade = 0.35

    func draw(at time: Double, in context: CGContext) {
        let graphics = NSGraphicsContext(cgContext: context, flipped: true)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = graphics
        context.saveGState()
        context.translateBy(x: 0, y: canvas.height)
        context.scaleBy(x: 1, y: -1)

        drawBackground(context)
        // 真实界面镜头之间叠化；终端 → 审阅、助手 → 片尾各有自己的转场。
        for segment in timeline where time >= segment.start - Self.crossfade / 2 && time < segment.end + Self.crossfade / 2 {
            let local = time - segment.start
            switch segment.name {
            case "terminal": drawTerminal(local, context)
            case "review": drawReview(local, context)
            case "ending": drawEnding(local, context)
            default:
                guard let shot = shots[segment.name] else { continue }
                let fadeIn = segment.name == "staging" ? 1 : clamp((time - (segment.start - Self.crossfade / 2)) / Self.crossfade)
                let fadeOut = clamp(((segment.end + Self.crossfade / 2) - time) / Self.crossfade)
                let alpha = min(fadeIn, segment.name == "assistant" ? 1 : fadeOut)
                drawAppShot(shot, local: clamp(local, 0, shot.duration - 0.001), alpha: alpha, context)
                if segment.name == "speed" { drawSpeedBadge(shot, local: local, alpha: alpha) }
            }
        }
        drawCaptions(at: time, context)
        context.restoreGState()
        NSGraphicsContext.restoreGraphicsState()
    }

    // MARK: 背景

    func drawBackground(_ context: CGContext) {
        let gradient = NSGradient(starting: theme.background.0, ending: theme.background.1)!
        gradient.draw(in: CGRect(origin: .zero, size: canvas), angle: -90)
        let glow = NSGradient(colors: [theme.glow, theme.glow.withAlphaComponent(0)])!
        glow.draw(fromCenter: CGPoint(x: canvas.width / 2, y: -120), radius: 0,
                  toCenter: CGPoint(x: canvas.width / 2, y: -120), radius: 1100, options: [])
    }

    // MARK: 窗口

    /// 按取景框把窗口图画到舞台上（`offset` 是画布上的额外平移，滑入用）。
    func drawWindow(_ image: CGImage, camera: CGRect, alpha: Double, offset: CGPoint = .zero, shadow: Bool = true, _ context: CGContext) {
        let k = stage.width / camera.width
        let frame = CGRect(x: stage.minX - camera.minX * k + offset.x, y: stage.minY - camera.minY * k + offset.y,
                           width: windowSize.width * k, height: windowSize.height * k)
        let radius = 13 * k
        let path = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.setAlpha(alpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        if shadow {
            context.saveGState()
            context.setShadow(offset: CGSize(width: 0, height: 24), blur: 60, color: theme.shadow.cgColor)
            context.addPath(path)
            context.setFillColor(NSColor.black.cgColor)
            context.fillPath()
            context.restoreGState()
        }
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.interpolationQuality = .high
        // 画布是翻转的（左上原点），图像要再翻一次。
        context.translateBy(x: frame.minX, y: frame.maxY)
        context.scaleBy(x: 1, y: -1)
        context.draw(image, in: CGRect(origin: .zero, size: frame.size))
        context.restoreGState()
        context.addPath(path)
        context.setStrokeColor(theme.windowStroke.cgColor)
        context.setLineWidth(1)
        context.strokePath()
        context.endTransparencyLayer()
        context.restoreGState()
    }

    func canvasPoint(_ point: CGPoint, camera: CGRect, offset: CGPoint = .zero) -> CGPoint {
        let k = stage.width / camera.width
        return CGPoint(x: stage.minX + (point.x - camera.minX) * k + offset.x, y: stage.minY + (point.y - camera.minY) * k + offset.y)
    }

    func drawAppShot(_ shot: AppShot, local: Double, alpha: Double, offset: CGPoint = .zero, _ context: CGContext) {
        let i = shot.index(at: local)
        let camera = shot.camera(at: local)
        // 帧之间的短叠化：状态切换不生硬，逐字打字（停留很短）基本是硬切。
        // 滚动帧之间叠化会糊成重影，直接切。
        let fade = shot.frames[i].note.hasPrefix("滚动") ? 0 : min(0.14, shot.holds[i] * 0.35)
        let progress = i > 0 && fade > 0 ? clamp((local - shot.starts[i]) / fade) : 1
        if progress < 1 {
            drawWindow(store.image(shot.frames[i - 1].file), camera: camera, alpha: alpha, offset: offset, context)
            drawWindow(store.image(shot.frames[i].file), camera: camera, alpha: alpha * progress, offset: offset, shadow: false, context)
        } else {
            drawWindow(store.image(shot.frames[i].file), camera: camera, alpha: alpha, offset: offset, context)
        }
        if let (point, cursorAlpha, click) = shot.cursor(at: local) {
            let k = stage.width / camera.width
            drawCursor(at: canvasPoint(point, camera: camera, offset: offset), scale: 1.25 * sqrt(k / 1.125),
                       alpha: alpha * cursorAlpha, click: click, context)
        }
    }

    // MARK: 光标

    func drawCursor(at point: CGPoint, scale: Double, alpha: Double, click: Double?, _ context: CGContext) {
        context.saveGState()
        context.setAlpha(alpha)
        if let click, click < 0.45 {
            let p = click / 0.45
            let radius = lerp(6, 30, easeOut(p)) * scale
            context.setFillColor(Theme.accent.withAlphaComponent(0.35 * (1 - p)).cgColor)
            context.fillEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
            context.setStrokeColor(Theme.accent.withAlphaComponent(0.8 * (1 - p)).cgColor)
            context.setLineWidth(2)
            context.strokeEllipse(in: CGRect(x: point.x - radius, y: point.y - radius, width: radius * 2, height: radius * 2))
        }
        let arrow: [CGPoint] = [(0, 0), (0, 17), (4.2, 13.2), (7.2, 19.8), (9.6, 18.8), (6.7, 12.3), (12.2, 12.3)].map { CGPoint(x: $0.0, y: $0.1) }
        let path = CGMutablePath()
        path.addLines(between: arrow.map { CGPoint(x: point.x + $0.x * scale, y: point.y + $0.y * scale) })
        path.closeSubpath()
        context.setShadow(offset: CGSize(width: 0, height: 2), blur: 6, color: NSColor(white: 0, alpha: 0.45).cgColor)
        context.addPath(path)
        context.setFillColor(NSColor.black.cgColor)
        context.fillPath()
        context.setShadow(offset: .zero, blur: 0, color: nil)
        context.addPath(path)
        context.setStrokeColor(NSColor.white.cgColor)
        context.setLineWidth(1.4 * scale)
        context.setLineJoin(.round)
        context.strokePath()
        context.restoreGState()
    }

    // MARK: 文字

    func font(_ size: Double, _ weight: NSFont.Weight = .regular) -> NSFont {
        let name: String = switch weight {
        case .semibold, .bold: "PingFangSC-Semibold"
        case .medium: "PingFangSC-Medium"
        default: "PingFangSC-Regular"
        }
        return NSFont(name: name, size: size) ?? NSFont.systemFont(ofSize: size, weight: weight)
    }

    func drawText(_ text: String, font: NSFont, color: NSColor, center: CGPoint, alpha: Double = 1, kern: Double = 0) {
        let attributed = NSAttributedString(string: text, attributes: [
            .font: font, .foregroundColor: color.withAlphaComponent(color.alphaComponent * alpha), .kern: kern,
        ])
        let size = attributed.size()
        attributed.draw(at: CGPoint(x: center.x - size.width / 2, y: center.y - size.height / 2))
    }

    /// 字幕：逐字打出，镜头末尾淡出。推近时底部压一条渐变，保证字可读。
    func drawCaptions(at time: Double, _ context: CGContext) {
        for segment in timeline {
            guard let caption = segment.caption, time >= segment.start + 0.12, time < segment.end - 0.02 else { continue }
            let local = time - segment.start - 0.12
            let characters = Array(caption)
            let shown = min(characters.count, Int(local / 0.045) + 1)
            let fadeOut = clamp((segment.end - 0.02 - time) / 0.22)
            let band = NSGradient(colors: [theme.background.1.withAlphaComponent(0), theme.background.1.withAlphaComponent(0.92)])!
            context.saveGState()
            context.setAlpha(fadeOut)
            band.draw(in: CGRect(x: 0, y: canvas.height - 190, width: canvas.width, height: 190), angle: 90)
            context.restoreGState()
            // 整句先按全长居中，逐字出现时位置不跳。
            let full = NSAttributedString(string: caption, attributes: [.font: font(46, .semibold), .kern: 1.0])
            let width = full.size().width
            let typed = NSAttributedString(string: String(characters.prefix(shown)), attributes: [
                .font: font(46, .semibold), .kern: 1.0, .foregroundColor: theme.text.withAlphaComponent(fadeOut),
            ])
            typed.draw(at: CGPoint(x: (canvas.width - width) / 2, y: 990 - full.size().height / 2))
        }
    }

    // MARK: 第 1 镜：仿终端（中性外观，按 uTerm 的深色配色；不仿任何 agent 自己的界面）

    static let terminalFrame = CGRect(x: 330, y: 150, width: 1260, height: 700)

    struct TerminalLine {
        var text: String
        var color: NSColor
        var appearAt: Double
        /// 逐字打出的速度（字 / 秒），0 = 整行直接出现。
        var typing: Double = 0
        var suffix: (String, NSColor)?
    }

    lazy var terminalLines: [TerminalLine] = {
        let dim = NSColor(white: 0.55, alpha: 1)
        let body = NSColor(white: 0.88, alpha: 1)
        let green = NSColor(srgbRed: 0.42, green: 0.80, blue: 0.47, alpha: 1)
        let blue = NSColor(srgbRed: 0.45, green: 0.66, blue: 1.0, alpha: 1)
        return [
            TerminalLine(text: "lumen % claude", color: dim, appearAt: 0),
            TerminalLine(text: "Claude Code · ~/Developer/lumen", color: dim, appearAt: 0),
            TerminalLine(text: "", color: body, appearAt: 0),
            TerminalLine(text: "> 笔记要能置顶，列表按更新时间排序", color: body, appearAt: 0),
            TerminalLine(text: "", color: body, appearAt: 0),
            TerminalLine(text: "  读取 Sources/Lumen/NoteStore.swift", color: dim, appearAt: 0),
            TerminalLine(text: "  修改 Sources/Lumen/Note.swift       ", color: body, appearAt: 0, suffix: ("+1", green)),
            TerminalLine(text: "  修改 Sources/Lumen/NoteStore.swift  ", color: body, appearAt: 0.1, suffix: ("+11", green)),
            TerminalLine(text: "  修改 README.md                      ", color: body, appearAt: 0.2, suffix: ("+1", green)),
            TerminalLine(text: "", color: body, appearAt: 0),
            TerminalLine(text: "  改完了，交给 uGit 审阅：", color: body, appearAt: 0.45),
            TerminalLine(text: "  $ ugitctl review -s \"feat: 笔记置顶，列表按更新时间排序\" -p …", color: blue, appearAt: 0.75, typing: 48),
            TerminalLine(text: "  ⋯ 等待 uGit 里的确认", color: dim, appearAt: 2.0),
        ]
    }()

    func drawTerminalWindow(frame: CGRect, local: Double, alpha: Double, _ context: CGContext) {
        let radius = 14.0
        let path = CGPath(roundedRect: frame, cornerWidth: radius, cornerHeight: radius, transform: nil)
        context.saveGState()
        context.setAlpha(alpha)
        context.beginTransparencyLayer(auxiliaryInfo: nil)
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: 24), blur: 60, color: theme.shadow.cgColor)
        context.addPath(path)
        context.setFillColor(NSColor(srgbRed: 0.075, green: 0.08, blue: 0.10, alpha: 1).cgColor)
        context.fillPath()
        context.restoreGState()
        context.addPath(path)
        context.setStrokeColor(NSColor(white: 1, alpha: 0.10).cgColor)
        context.strokePath()
        // 标题栏：红绿灯 + 居中标题。
        for (index, color) in [NSColor(srgbRed: 1, green: 0.37, blue: 0.34, alpha: 1), NSColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1),
                               NSColor(srgbRed: 0.16, green: 0.79, blue: 0.25, alpha: 1)].enumerated() {
            context.setFillColor(color.cgColor)
            context.fillEllipse(in: CGRect(x: frame.minX + 22 + Double(index) * 22, y: frame.minY + 18, width: 13, height: 13))
        }
        drawText("lumen — zsh", font: font(15, .medium), color: NSColor(white: 0.6, alpha: 1), center: CGPoint(x: frame.midX, y: frame.minY + 25))
        context.setFillColor(NSColor(white: 1, alpha: 0.06).cgColor)
        context.fill(CGRect(x: frame.minX, y: frame.minY + 48, width: frame.width, height: 1))

        let mono = NSFont(name: "SFMono-Regular", size: 23) ?? NSFont.monospacedSystemFont(ofSize: 23, weight: .regular)
        let lineHeight = 38.0
        var y = frame.minY + 76
        for line in terminalLines {
            defer { y += lineHeight }
            guard local >= line.appearAt else { continue }
            var text = line.text
            if line.typing > 0 {
                let count = min(text.count, Int((local - line.appearAt) * line.typing))
                text = String(text.prefix(count))
            }
            let attributed = NSMutableAttributedString(string: text, attributes: [.font: mono, .foregroundColor: line.color])
            if let (suffix, color) = line.suffix {
                attributed.append(NSAttributedString(string: suffix, attributes: [.font: mono, .foregroundColor: color]))
            }
            attributed.draw(at: CGPoint(x: frame.minX + 34, y: y))
            // 正在打字的那一行末尾画光标块。
            if line.typing > 0, text.count < line.text.count || Int(local * 2) % 2 == 0 {
                let width = attributed.size().width
                context.setFillColor(NSColor(white: 0.85, alpha: 0.85).cgColor)
                context.fill(CGRect(x: frame.minX + 34 + width + 2, y: y + 4, width: 12, height: 26))
            }
        }
        context.endTransparencyLayer()
        context.restoreGState()
    }

    func drawTerminal(_ local: Double, _ context: CGContext) {
        // 黑场淡入；第 2 镜开始时往左退、变暗，让位给滑进来的 uGit 窗口。
        let fadeIn = clamp(local / 0.35)
        let exit = easeInOut((local - 2.4) / 0.8)
        var frame = Self.terminalFrame
        frame = frame.offsetBy(dx: -260 * exit, dy: 20 * exit)
        let alpha = fadeIn * (1 - 0.75 * exit) * clamp((3.4 - local) / 0.25)
        drawTerminalWindow(frame: frame, local: local, alpha: alpha, context)
    }

    // MARK: 第 2 镜：uGit 窗口从右侧滑到前景，审阅面板

    func drawReview(_ local: Double, _ context: CGContext) {
        guard let shot = shots["review"] else { return }
        let slide = easeOut(local / 0.85)
        let offset = CGPoint(x: (1 - slide) * 1250, y: 0)
        let fadeOut = clamp((2.6 + Self.crossfade / 2 - local) / Self.crossfade)
        drawAppShot(shot, local: clamp(local, 0, shot.duration - 0.001), alpha: fadeOut, offset: offset, context)
    }

    // MARK: 第 6 镜：实测数字小卡片

    func drawSpeedBadge(_ shot: AppShot, local: Double, alpha: Double) {
        let i = shot.index(at: local)
        guard let first = shot.frames.firstIndex(where: { $0.note == "首屏" }), i >= first else { return }
        let appear = clamp((local - shot.starts[first]) / 0.3)
        let font = NSFont.monospacedSystemFont(ofSize: 24, weight: .semibold)
        let text = NSAttributedString(string: speedBadge, attributes: [.font: font, .foregroundColor: NSColor.white])
        let size = text.size()
        let box = CGRect(x: canvas.width - size.width - 96, y: 74 + (1 - appear) * 10, width: size.width + 40, height: size.height + 22)
        let context = NSGraphicsContext.current!.cgContext
        context.saveGState()
        context.setAlpha(alpha * appear)
        context.setShadow(offset: CGSize(width: 0, height: 8), blur: 24, color: NSColor(white: 0, alpha: 0.35).cgColor)
        context.addPath(CGPath(roundedRect: box, cornerWidth: box.height / 2, cornerHeight: box.height / 2, transform: nil))
        context.setFillColor(Theme.accent.cgColor)
        context.fillPath()
        context.restoreGState()
        context.saveGState()
        context.setAlpha(alpha * appear)
        text.draw(at: CGPoint(x: box.minX + 20, y: box.minY + 11))
        context.restoreGState()
    }

    // MARK: 第 9 镜：片尾

    func drawEnding(_ local: Double, _ context: CGContext) {
        let appear = easeOut((local - 0.15) / 0.7)
        let side = 300.0 * lerp(0.86, 1, appear)
        let iconRect = CGRect(x: canvas.width / 2 - side / 2, y: 400 - side / 2, width: side, height: side)
        let fadeOut = clamp((4.0 - local) / 0.5)
        context.saveGState()
        context.setAlpha(appear * fadeOut)
        icon.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1, respectFlipped: true, hints: [.interpolation: NSImageInterpolation.high])
        context.restoreGState()

        let title = "uGit · 原生 macOS Git 客户端"
        let characters = Array(title)
        let shown = min(characters.count, max(0, Int((local - 0.55) / 0.05) + 1))
        if local >= 0.55 {
            let titleFont = font(56, .semibold)
            let full = NSAttributedString(string: title, attributes: [.font: titleFont, .kern: 1.5])
            let typed = NSAttributedString(string: String(characters.prefix(shown)), attributes: [
                .font: titleFont, .kern: 1.5, .foregroundColor: theme.text.withAlphaComponent(fadeOut),
            ])
            typed.draw(at: CGPoint(x: (canvas.width - full.size().width) / 2, y: 640 - full.size().height / 2))
        }
        let tagline = clamp((local - 1.9) / 0.5) * fadeOut
        drawText("代码交给 agent，最后一步交给人。", font: font(30), color: theme.secondary, center: CGPoint(x: canvas.width / 2, y: 728), alpha: tagline, kern: 1)
    }
}

// MARK: - 输出

func makeContext(_ data: UnsafeMutableRawPointer?, width: Int, height: Int, bytesPerRow: Int) -> CGContext {
    CGContext(data: data, width: width, height: height, bitsPerComponent: 8, bytesPerRow: bytesPerRow,
              space: CGColorSpace(name: CGColorSpace.sRGB)!,
              bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)!
}

func encode(_ painter: Painter, to url: URL) throws {
    try? FileManager.default.removeItem(at: url)
    let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
    let settings: [String: Any] = [
        AVVideoCodecKey: AVVideoCodecType.h264,
        AVVideoWidthKey: Int(canvas.width),
        AVVideoHeightKey: Int(canvas.height),
        AVVideoCompressionPropertiesKey: [
            AVVideoAverageBitRateKey: 14_000_000,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps * 2,
        ],
        AVVideoColorPropertiesKey: [
            AVVideoColorPrimariesKey: AVVideoColorPrimaries_ITU_R_709_2,
            AVVideoTransferFunctionKey: AVVideoTransferFunction_ITU_R_709_2,
            AVVideoYCbCrMatrixKey: AVVideoYCbCrMatrix_ITU_R_709_2,
        ],
    ]
    let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
    input.expectsMediaDataInRealTime = false
    let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        kCVPixelBufferWidthKey as String: Int(canvas.width),
        kCVPixelBufferHeightKey as String: Int(canvas.height),
    ])
    writer.add(input)
    guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
    writer.startSession(atSourceTime: .zero)

    let count = Int(totalDuration * Double(fps))
    for index in 0..<count {
        while !input.isReadyForMoreMediaData { Thread.sleep(forTimeInterval: 0.002) }
        guard let pool = adaptor.pixelBufferPool else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        var buffer: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
        guard let buffer else { fail("拿不到像素缓冲") }
        CVPixelBufferLockBaseAddress(buffer, [])
        let context = makeContext(CVPixelBufferGetBaseAddress(buffer), width: Int(canvas.width), height: Int(canvas.height),
                                  bytesPerRow: CVPixelBufferGetBytesPerRow(buffer))
        autoreleasepool { painter.draw(at: Double(index) / Double(fps), in: context) }
        CVPixelBufferUnlockBaseAddress(buffer, [])
        adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: CMTimeScale(fps)))
        if index % 150 == 0 { print("  \(index)/\(count)") }
    }
    input.markAsFinished()
    let done = DispatchSemaphore(value: 0)
    writer.finishWriting { done.signal() }
    done.wait()
    if writer.status != .completed { throw writer.error ?? CocoaError(.fileWriteUnknown) }
}

/// 每个镜头取一帧（镜头 70% 处，字幕已经打完）拼成 3×3 的抽帧图，审片用。
func contactSheet(_ painter: Painter, to url: URL) throws {
    let tile = CGSize(width: 640, height: 360)
    let context = makeContext(nil, width: Int(tile.width) * 3, height: Int(tile.height) * 3, bytesPerRow: 0)
    let full = makeContext(nil, width: Int(canvas.width), height: Int(canvas.height), bytesPerRow: 0)
    for (index, segment) in painter.timeline.enumerated() {
        let time = segment.start + (segment.end - segment.start) * 0.7
        full.clear(CGRect(origin: .zero, size: canvas))
        autoreleasepool { painter.draw(at: time, in: full) }
        guard let image = full.makeImage() else { continue }
        let column = index % 3, row = index / 3
        context.draw(image, in: CGRect(x: Double(column) * tile.width, y: Double(2 - row) * tile.height, width: tile.width, height: tile.height))
    }
    guard let image = context.makeImage(),
          let destination = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else { return }
    CGImageDestinationAddImage(destination, image, nil)
    CGImageDestinationFinalize(destination)
}

// MARK: - main

let options = Options.parse()
let framesRoot = URL(fileURLWithPath: options.frames, isDirectory: true)
guard let data = try? Data(contentsOf: framesRoot.appendingPathComponent("manifest.json")),
      let manifest = try? JSONDecoder().decode(Manifest.self, from: data) else { fail("读不到 manifest：\(framesRoot.path)") }
// 图标：给 .app 时按系统的方式渲染（Liquid Glass 的 .icon 编进 Assets.car 后只有这样才画得出来），否则当图片读。
let icon: NSImage
if options.icon.hasSuffix(".app") {
    icon = NSWorkspace.shared.icon(forFile: options.icon)
    icon.size = NSSize(width: 1024, height: 1024)
} else if let image = NSImage(contentsOfFile: options.icon) {
    icon = image
} else {
    fail("读不到图标：\(options.icon)")
}
for name in ["review", "staging", "ai", "hosting", "speed", "graph", "assistant"] where manifest.shots[name]?.frames.isEmpty ?? true {
    fail("manifest 缺镜头 \(name)")
}
let painter = Painter(manifest: manifest, store: FrameStore(root: framesRoot), icon: icon)
print("合成 \(manifest.appearance) → \(options.out)")
do {
    try encode(painter, to: URL(fileURLWithPath: options.out))
    if let sheet = options.contactSheet { try contactSheet(painter, to: URL(fileURLWithPath: sheet)) }
} catch {
    fail("合成失败：\(error)")
}
