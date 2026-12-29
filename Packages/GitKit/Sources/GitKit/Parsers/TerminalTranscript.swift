import Foundation

/// 把 git / hook 写到管道里的原始输出整理成「可读的终端文字」：只读显示用，不是终端模拟器。
///
/// git 自己的颜色已经用参数关掉（各解析器显式覆盖 `color.ui`），但 hook 是用户的脚本：手写的
/// `printf "\033[31m…"`、强制着色的 linter、`\r` 原地刷新的进度和 spinner 都会原样进 stderr；
/// 推送失败时 stderr 里也夹着 git 自己用 `\r` 刷新的 `remote: Counting objects` 进度行。
/// 直接塞进 `Text` 会露出 `^[[31m` 乱码、进度的每个中间状态挤成一片。
///
/// 这里按 ECMA-48 的结构识别转义序列（不是正则硬匹配，半截序列也不会漏成乱码）：
/// - SGR（`ESC [ … m`）转成样式：前景色（16 / 256 / 真彩色）、粗体、暗淡、斜体、下划线、反显；背景色读掉不用。
/// - 只保留「回到行首重写」这一类会影响最终文字的控制：`\r`、`\b`、清行（`ESC [ K`）、清到屏尾（`ESC [ J` 的 0 / 1）、
///   光标上下左右与列定位（`A` `B` `C` `D` `E` `F` `G`）。listr2 / log-update 这类多行 spinner 靠「上移 + 清行」重画，
///   这样处理后只留最终状态。
/// - 其他 CSI、私有模式（`ESC [ ? 25 l` 等）、OSC（窗口标题、OSC 8 超链接只留链接文字）、DCS / SOS / PM / APC、
///   两字节 `ESC x` 序列、其余 C0 / C1 控制字符一律丢掉。
/// - 有意不做：清屏（`ESC [ 2 J`，记录里保留之前的输出）、绝对定位（`ESC [ H`，没有屏幕可言）、宽字符占两列
///   （按一个 `Character` 一列算，只影响少见的「光标右移后覆写」）。
///
/// 可以增量喂入（`feed` 多次）：序列跨两次 `feed` 也能接上。提交进度弹窗计划用它实时显示 hook 输出
/// （`docs/desktop-parity.md` §3 P2）。
public struct TerminalTranscript: Sendable {
    private struct Cell: Sendable {
        var character: Character
        var style: TerminalStyle
    }

    private enum State: Sendable {
        case ground
        /// 读到 `ESC`，等下一个字节决定是哪类序列。
        case escape
        /// `ESC` + 中间字节（0x20–0x2F），等结束字节。
        case escapeIntermediate
        /// CSI：参数字节（0x30–0x3F）攒进 `parameters`；出现中间字节或参数过长时 `ignored`，读到结束字节就丢弃。
        case csi(parameters: String, ignored: Bool)
        /// OSC / DCS / SOS / PM / APC 的载荷，直到 ST（`ESC \` 或 0x9C）或 BEL；`sawEscape` 表示刚读到一个 `ESC`。
        case controlString(sawEscape: Bool)
    }

    /// 光标右移、列定位的上限：防止 `ESC [ 99999 C` 之后补出一长串空格。
    static let maxColumn = 1024
    /// CSI 参数串的上限，超过就整条丢弃。
    static let maxParameterLength = 64

    private var rows: [[Cell]] = [[]]
    private var row = 0
    private var column = 0
    private var style = TerminalStyle()
    private var state = State.ground

    public init() {}

    public init(_ raw: String) {
        feed(raw)
    }

    /// 接着上次的状态继续读一段输出。
    public mutating func feed(_ text: String) {
        for character in text {
            consume(character)
        }
    }

    /// 整理后的各行。原文以换行结尾时最后一行为空（与原文的行结构一致）。
    public var lines: [TerminalLine] {
        rows.map { cells in
            var runs: [TerminalRun] = []
            for cell in cells {
                if let last = runs.indices.last, runs[last].style == cell.style {
                    runs[last].text.append(cell.character)
                } else {
                    runs.append(TerminalRun(text: String(cell.character), style: cell.style))
                }
            }
            return TerminalLine(runs: runs)
        }
    }

    /// 去掉样式后的纯文本（复制、发给助手、和归类后的说明比较时用）。
    public var plainText: String {
        rows.map { String($0.map(\.character)) }.joined(separator: "\n")
    }

    /// 一次性整理成纯文本。没有任何控制字符时原样返回（绝大多数 git 输出走这条快路径）。
    public static func plainText(_ raw: String) -> String {
        guard needsProcessing(raw) else { return raw }
        return TerminalTranscript(raw).plainText
    }

    /// 是否含有需要处理的控制字符（换行、制表符以外的 C0、DEL、C1）。
    public static func needsProcessing(_ raw: String) -> Bool {
        raw.unicodeScalars.contains { scalar in
            let value = scalar.value
            return (value < 0x20 && value != 0x0A && value != 0x09) || (0x7F...0x9F).contains(value)
        }
    }

    // MARK: - 状态机

    private mutating func consume(_ character: Character) {
        let scalar = character.unicodeScalars.first!.value
        let isSingleScalar = character.unicodeScalars.count == 1

        switch state {
        case .ground:
            consumeInGround(character, scalar: scalar, isSingleScalar: isSingleScalar)

        case .escape:
            switch scalar {
            case 0x5B: // [
                state = .csi(parameters: "", ignored: false)
            case 0x5D, 0x50, 0x58, 0x5E, 0x5F: // ] P X ^ _
                state = .controlString(sawEscape: false)
            case 0x1B:
                state = .escape
            case 0x20...0x2F:
                state = .escapeIntermediate
            case 0x30...0x7E:
                state = .ground // ESC 7、ESC c、ESC = 等：读掉
            default:
                // 不完整的序列后面跟了别的字符：丢掉 ESC，这个字符照常处理。
                state = .ground
                consumeInGround(character, scalar: scalar, isSingleScalar: isSingleScalar)
            }

        case .escapeIntermediate:
            switch scalar {
            case 0x20...0x2F:
                break
            case 0x30...0x7E:
                state = .ground
            default:
                state = .ground
                consumeInGround(character, scalar: scalar, isSingleScalar: isSingleScalar)
            }

        case .csi(let parameters, let ignored):
            switch scalar {
            case 0x30...0x3F:
                let tooLong = parameters.utf8.count >= Self.maxParameterLength
                state = .csi(parameters: tooLong ? parameters : parameters + String(character), ignored: ignored || tooLong)
            case 0x20...0x2F:
                state = .csi(parameters: parameters, ignored: true)
            case 0x40...0x7E:
                state = .ground
                if !ignored { dispatchCSI(final: scalar, parameters: parameters) }
            case 0x1B:
                state = .escape
            case 0x18, 0x1A: // CAN / SUB 取消序列
                state = .ground
            case 0x00..<0x20:
                // 序列中间夹的控制字符照常执行（终端的行为），序列继续。
                executeControl(scalar, character: character)
            default:
                state = .ground
                consumeInGround(character, scalar: scalar, isSingleScalar: isSingleScalar)
            }

        case .controlString(let sawEscape):
            if sawEscape {
                if scalar == 0x5C { // ESC \ = ST
                    state = .ground
                } else {
                    // 载荷里出现别的 ESC 序列：终端会中止这段字符串，从这个 ESC 重新开始。
                    state = .escape
                    consume(character)
                }
            } else if scalar == 0x1B {
                state = .controlString(sawEscape: true)
            } else if scalar == 0x07 || scalar == 0x9C || scalar == 0x18 || scalar == 0x1A {
                state = .ground
            } else if character == "\n" || character == "\r\n" {
                // 终端不会在换行处结束 OSC，但标题 / 超链接的载荷从来不含换行；在这里收住，
                // 免得一个没收尾的 `ESC ]` 把后面的输出全吞掉。
                state = .ground
                newline()
            }
        }
    }

    private mutating func consumeInGround(_ character: Character, scalar: UInt32, isSingleScalar: Bool) {
        if character == "\r\n" {
            newline()
            return
        }
        switch scalar {
        case 0x1B where isSingleScalar:
            state = .escape
        case 0x9B where isSingleScalar:
            state = .csi(parameters: "", ignored: false)
        case 0x90, 0x98, 0x9D, 0x9E, 0x9F:
            if isSingleScalar { state = .controlString(sawEscape: false) } else { put(character) }
        case 0x00..<0x20, 0x7F...0x9F:
            if isSingleScalar { executeControl(scalar, character: character) } else { put(character) }
        default:
            put(character)
        }
    }

    private mutating func executeControl(_ scalar: UInt32, character: Character) {
        if character == "\r\n" {
            newline()
            return
        }
        switch scalar {
        case 0x0A, 0x0B, 0x0C: newline()
        case 0x0D: column = 0
        case 0x08: column = max(0, column - 1)
        case 0x09: put(character)
        default: break // BEL 等：丢掉
        }
    }

    // MARK: - 写入与光标

    private mutating func put(_ character: Character) {
        let count = rows[row].count
        if column < count {
            rows[row][column] = Cell(character: character, style: style)
        } else {
            if column > count {
                rows[row].append(contentsOf: repeatElement(Cell(character: " ", style: TerminalStyle()), count: column - count))
            }
            rows[row].append(Cell(character: character, style: style))
        }
        column += 1
    }

    private mutating func newline() {
        row += 1
        if row == rows.count { rows.append([]) }
        column = 0
    }

    private mutating func dispatchCSI(final: UInt32, parameters: String) {
        // 私有模式（`?25l` 等）都是终端开关，对文字没影响。
        if let first = parameters.unicodeScalars.first, (0x3C...0x3F).contains(first.value) { return }
        let groups = Self.parameterGroups(parameters)
        /// 光标移动的步数：缺省或 0 都按 1（同终端）。
        var count: Int { max(1, groups.first?.first.flatMap { $0 } ?? 1) }
        var mode: Int { groups.first?.first.flatMap { $0 } ?? 0 }

        switch final {
        case 0x6D: // m
            applySGR(groups)
        case 0x4B: // K
            eraseLine(mode: mode)
        case 0x4A: // J
            eraseDisplay(mode: mode)
        case 0x41: // A 上移
            row = max(0, row - count)
        case 0x46: // F 上移到行首
            row = max(0, row - count)
            column = 0
        case 0x42: // B 下移：不越过已有的最后一行（终端不会因此滚出新行）
            row = min(rows.count - 1, row + count)
        case 0x45: // E 下移到行首
            row = min(rows.count - 1, row + count)
            column = 0
        case 0x43: // C 右移
            column = min(Self.maxColumn, column + count)
        case 0x44: // D 左移
            column = max(0, column - count)
        case 0x47, 0x60: // G / ` 列定位（从 1 数）
            column = min(Self.maxColumn, count) - 1
        default:
            break
        }
    }

    private mutating func eraseLine(mode: Int) {
        switch mode {
        case 0:
            if column < rows[row].count { rows[row].removeSubrange(column...) }
        case 1:
            let end = min(column, rows[row].count - 1)
            if end >= 0 {
                for index in 0...end { rows[row][index] = Cell(character: " ", style: TerminalStyle()) }
            }
        case 2:
            rows[row].removeAll()
        default:
            break
        }
    }

    private mutating func eraseDisplay(mode: Int) {
        switch mode {
        case 0:
            eraseLine(mode: 0)
            if row + 1 < rows.count { rows.removeSubrange((row + 1)...) }
        case 1:
            for index in 0..<row { rows[index].removeAll() }
            eraseLine(mode: 1)
        default:
            break // 2 / 3 清屏：记录里保留之前的输出
        }
    }

    // MARK: - SGR

    /// `1;38;5;196` → `[[1], [38], [5], [196]]`；冒号子参数 `38:2::255:0:0` → `[[38, 2, nil, 255, 0, 0]]`；空参数为 `nil`。
    static func parameterGroups(_ parameters: String) -> [[Int?]] {
        guard !parameters.isEmpty else { return [] }
        return parameters.split(separator: ";", omittingEmptySubsequences: false).map { group in
            group.split(separator: ":", omittingEmptySubsequences: false).map { Int($0) }
        }
    }

    private mutating func applySGR(_ groups: [[Int?]]) {
        guard !groups.isEmpty else {
            style = TerminalStyle()
            return
        }
        var index = 0
        while index < groups.count {
            let group = groups[index]
            let code = group.first.flatMap { $0 } ?? 0
            switch code {
            case 0: style = TerminalStyle()
            case 1: style.isBold = true
            case 2: style.isDim = true
            case 3: style.isItalic = true
            case 4: style.isUnderlined = (group.count > 1 ? group[1] ?? 1 : 1) != 0 // 4:0 = 关下划线
            case 7: style.isInverse = true
            case 21: style.isUnderlined = true // 双下划线
            case 22: style.isBold = false; style.isDim = false
            case 23: style.isItalic = false
            case 24: style.isUnderlined = false
            case 27: style.isInverse = false
            case 30...37: style.foreground = .indexed(UInt8(code - 30))
            case 39: style.foreground = nil
            case 90...97: style.foreground = .indexed(UInt8(code - 90 + 8))
            case 38, 48:
                let color: TerminalColor?
                if group.count > 1 {
                    color = Self.extendedColor(Array(group.dropFirst()), colonForm: true)
                } else {
                    let rest = groups[(index + 1)...].map { $0.first.flatMap { $0 } }
                    color = Self.extendedColor(Array(rest), colonForm: false)
                    index += Self.extendedColorLength(rest)
                }
                if code == 38 { style.foreground = color }
            default:
                break // 背景色、闪烁、字体切换等
            }
            index += 1
        }
    }

    /// `5;n` 或 `2;r;g;b`（冒号形式还可能是 `2:色彩空间:r:g:b`）。
    private static func extendedColor(_ values: [Int?], colonForm: Bool) -> TerminalColor? {
        guard let kind = values.first.flatMap({ $0 }) else { return nil }
        switch kind {
        case 5:
            guard values.count >= 2, let value = values[1] else { return nil }
            return .indexed(UInt8(clamping: value))
        case 2:
            let components = colonForm && values.count >= 5 ? Array(values[2...4]) : Array(values.dropFirst().prefix(3))
            guard components.count == 3 else { return nil }
            let channels = components.map { UInt8(clamping: $0 ?? 0) }
            return .rgb(channels[0], channels[1], channels[2])
        default:
            return nil
        }
    }

    /// 分号形式里 38 / 48 后面要连带读掉几个参数。
    private static func extendedColorLength(_ rest: [Int?]) -> Int {
        switch rest.first.flatMap({ $0 }) {
        case 5: min(2, rest.count)
        case 2: min(4, rest.count)
        default: 0
        }
    }
}

/// 一行整理后的文字，按样式分段。
public struct TerminalLine: Sendable, Equatable {
    public var runs: [TerminalRun]

    public init(runs: [TerminalRun]) {
        self.runs = runs
    }

    public var text: String { runs.map(\.text).joined() }
}

/// 同一样式的一段文字。
public struct TerminalRun: Sendable, Equatable {
    public var text: String
    public var style: TerminalStyle

    public init(text: String, style: TerminalStyle) {
        self.text = text
        self.style = style
    }
}

/// SGR 样式。背景色不保留：显示在主题的底色上，背景色多半是为了配合终端自己的黑底。
public struct TerminalStyle: Sendable, Hashable {
    /// `nil` 为默认前景色。
    public var foreground: TerminalColor?
    public var isBold = false
    public var isDim = false
    public var isItalic = false
    public var isUnderlined = false
    public var isInverse = false

    public init(foreground: TerminalColor? = nil, isBold: Bool = false, isDim: Bool = false,
                isItalic: Bool = false, isUnderlined: Bool = false, isInverse: Bool = false) {
        self.foreground = foreground
        self.isBold = isBold
        self.isDim = isDim
        self.isItalic = isItalic
        self.isUnderlined = isUnderlined
        self.isInverse = isInverse
    }
}

/// SGR 前景色，按原样保留；界面只有 16 个主题色，用 `basicIndex` 折算。
public enum TerminalColor: Sendable, Hashable {
    /// 256 色表下标：0–7 标准色、8–15 亮色、16–231 色立方、232–255 灰阶。
    case indexed(UInt8)
    case rgb(UInt8, UInt8, UInt8)

    /// 折算到 16 色（0 黑 1 红 2 绿 3 黄 4 蓝 5 品红 6 青 7 白，+8 为亮色）：按 xterm 默认 16 色的 RGB 取最近的一个。
    public var basicIndex: UInt8 {
        switch self {
        case .indexed(let index) where index < 16:
            return index
        case .indexed(let index) where index < 232:
            let cube = Int(index) - 16
            let levels = [0, 95, 135, 175, 215, 255]
            return Self.nearestBasic(levels[cube / 36], levels[cube / 6 % 6], levels[cube % 6])
        case .indexed(let index):
            let gray = 8 + 10 * (Int(index) - 232)
            return Self.nearestBasic(gray, gray, gray)
        case .rgb(let red, let green, let blue):
            return Self.nearestBasic(Int(red), Int(green), Int(blue))
        }
    }

    private static let basicRGB: [(Int, Int, Int)] = [
        (0, 0, 0), (205, 0, 0), (0, 205, 0), (205, 205, 0), (0, 0, 238), (205, 0, 205), (0, 205, 205), (229, 229, 229),
        (127, 127, 127), (255, 0, 0), (0, 255, 0), (255, 255, 0), (92, 92, 255), (255, 0, 255), (0, 255, 255), (255, 255, 255),
    ]

    private static func nearestBasic(_ red: Int, _ green: Int, _ blue: Int) -> UInt8 {
        var best = 0
        var bestDistance = Int.max
        for (index, color) in basicRGB.enumerated() {
            let distance = (red - color.0) * (red - color.0) + (green - color.1) * (green - color.1) + (blue - color.2) * (blue - color.2)
            if distance < bestDistance {
                best = index
                bestDistance = distance
            }
        }
        return UInt8(best)
    }
}
