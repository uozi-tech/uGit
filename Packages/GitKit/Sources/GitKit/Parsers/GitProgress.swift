import Foundation

/// `--progress` 在 stderr 上输出的一行进度，如
/// `Receiving objects:  45% (450/1000), 1.20 MiB | 2.00 MiB/s`、
/// `remote: Compressing objects: 100% (5/5), done.`。
public struct GitProgressLine: Sendable, Equatable {
    /// 阶段名（英文原文，`LC_ALL=C` 保证不翻译），如 `Receiving objects`。
    public var phase: String
    /// 来自远端（`remote:` 前缀）。
    public var isRemote: Bool
    public var percent: Int?
    public var completed: Int?
    public var total: Int?
    /// 百分比之后的附加信息（`1.20 MiB | 2.00 MiB/s`），没有时为空。
    public var detail: String

    public init(phase: String, isRemote: Bool, percent: Int?, completed: Int?, total: Int?, detail: String = "") {
        self.phase = phase
        self.isRemote = isRemote
        self.percent = percent
        self.completed = completed
        self.total = total
        self.detail = detail
    }
}

/// 一次网络操作的整体进度。
public struct GitProgress: Sendable, Equatable {
    /// 当前阶段（最近一行可解析的进度）。
    public var line: GitProgressLine
    /// 估算的总体完成度 0…1（按阶段加权，单调不减）。
    public var fraction: Double

    public init(line: GitProgressLine, fraction: Double) {
        self.line = line
        self.fraction = fraction
    }
}

/// 进度行解析。依赖 `LC_ALL=C`（`GitRunner` 固定设置）：阶段名是英文原文。
public enum GitProgressParser {
    /// 解析一行；不是进度行（`Cloning into …`、`To <url>`、hook 输出等）返回 `nil`。
    ///
    /// 只有计数没有百分比的行（`Enumerating objects: 5, done.`）也算进度行，`percent` 为 `nil`。
    public static func parse(_ raw: String) -> GitProgressLine? {
        var text = Substring(raw.trimmingCharacters(in: .whitespaces))
        var isRemote = false
        if text.hasPrefix("remote:") {
            isRemote = true
            text = text.dropFirst("remote:".count).drop { $0 == " " }
        }
        guard let colon = text.firstIndex(of: ":") else { return nil }
        let phase = String(text[..<colon])
        guard !phase.isEmpty, phase.count <= 40,
              phase.first?.isUppercase == true,
              phase.allSatisfy({ $0.isLetter || $0 == " " })
        else { return nil }
        let rest = text[text.index(after: colon)...].drop { $0 == " " }

        // `45% (450/1000)[, detail]`
        if let percentSign = rest.firstIndex(of: "%"), let percent = Int(rest[..<percentSign]) {
            var completed: Int?
            var total: Int?
            var after = rest[rest.index(after: percentSign)...].drop { $0 == " " }
            if after.hasPrefix("("), let close = after.firstIndex(of: ")") {
                let counts = after[after.index(after: after.startIndex)..<close].split(separator: "/")
                if counts.count == 2 {
                    completed = Int(counts[0])
                    total = Int(counts[1])
                }
                after = after[after.index(after: close)...]
            }
            return GitProgressLine(phase: phase, isRemote: isRemote, percent: min(max(percent, 0), 100),
                                   completed: completed, total: total, detail: detail(after))
        }
        // `5, done.` / `1234`（只有计数）
        let countText = rest.prefix { $0.isNumber }
        guard let count = Int(countText) else { return nil }
        return GitProgressLine(phase: phase, isRemote: isRemote, percent: nil, completed: count, total: nil,
                               detail: detail(rest.dropFirst(countText.count)))
    }

    private static func detail(_ text: Substring) -> String {
        var value = text.trimmingCharacters(in: .whitespaces)
        if value.hasPrefix(",") { value.removeFirst() }
        value = value.trimmingCharacters(in: .whitespaces)
        if value.hasSuffix(", done.") { value.removeLast(", done.".count) }
        if value == "done." { value = "" }
        return value.trimmingCharacters(in: .whitespaces)
    }
}

/// 把一行行进度汇总成总体完成度（GitHub Desktop 的做法：各阶段按权重拼成 0…1）。
public struct GitProgressAggregator: Sendable {
    public enum Kind: Sendable {
        /// fetch / pull：远端打包 → 接收 → 解析增量（pull 的合并不报进度）。
        case fetch
        /// clone：同 fetch，最后多一个检出（`Updating files`）。
        case clone
        /// push：本地打包 → 写对象。
        case push
    }

    private let weights: [(phase: String, remote: Bool?, weight: Double)]
    private var phaseFractions: [String: Double] = [:]
    private var lastFraction = 0.0

    public init(kind: Kind) {
        switch kind {
        case .fetch:
            weights = [
                ("Counting objects", true, 0.05),
                ("Compressing objects", true, 0.1),
                ("Receiving objects", false, 0.65),
                ("Resolving deltas", false, 0.2),
            ]
        case .clone:
            weights = [
                ("Counting objects", true, 0.05),
                ("Compressing objects", true, 0.05),
                ("Receiving objects", false, 0.6),
                ("Resolving deltas", false, 0.15),
                ("Updating files", false, 0.15),
            ]
        case .push:
            weights = [
                ("Counting objects", false, 0.05),
                ("Compressing objects", false, 0.15),
                ("Writing objects", false, 0.8),
            ]
        }
    }

    /// 喂一行 stderr；是进度行时返回更新后的进度。
    public mutating func ingest(_ raw: String) -> GitProgress? {
        guard let line = GitProgressParser.parse(raw) else { return nil }
        if let percent = line.percent,
           let entry = weights.first(where: { $0.phase == line.phase && ($0.remote == nil || $0.remote == line.isRemote) }) {
            phaseFractions[entry.phase] = Double(percent) / 100
            var total = 0.0
            var reached = false
            // 后面的阶段开始了，前面的阶段视为完成（有的阶段在小仓库里不出现）。
            for weight in weights.reversed() {
                if let value = phaseFractions[weight.phase] {
                    total += weight.weight * (reached ? 1 : value)
                    reached = true
                } else if reached {
                    total += weight.weight
                }
            }
            lastFraction = max(lastFraction, min(total, 1))
        }
        return GitProgress(line: line, fraction: lastFraction)
    }
}
