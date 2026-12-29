import Foundation

/// 领先 / 落后的紧凑写法「↑2 ↓1」（仓库行指示器、标题栏分支触发器共用）；都为 0 时为 nil。
enum AheadBehindLabel {
    static func text(ahead: Int, behind: Int) -> String? {
        let parts = [ahead > 0 ? "↑\(ahead)" : nil, behind > 0 ? "↓\(behind)" : nil].compactMap(\.self)
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }
}
