import Foundation
import GitKit

/// 一个冲突文件还要做什么（照 GitHub Desktop 的冲突标记感知）：每次 status 刷新时扫描未合并文件的工作区内容。
nonisolated enum ConflictProgress: Equatable, Sendable {
    /// 文本冲突：工作区文件里还剩 `n` 处冲突标记。0 = 已解决、待标记（继续 / 提交时自动暂存）。
    case markers(Int)
    /// 没有标记可数（一边删除 / 只一边新增 / 二进制 / 过大 / 读不到）：要选一边，或手动标记为已解决。
    case manual

    init(kind: GitConflictKind, scan: GitConflictMarkerScan?) {
        guard kind.writesConflictMarkers, case .regions(let count) = scan else {
            self = .manual
            return
        }
        self = .markers(count)
    }

    /// 还剩的冲突标记处数（手动处理的算 0）。
    var remainingMarkers: Int {
        if case .markers(let count) = self { return count }
        return 0
    }

    /// 标记都处理掉了：可以直接暂存为已解决。
    var isReady: Bool { self == .markers(0) }

    /// 文件行上的短状态（Desktop 的「N conflicts」/「No conflicts remaining」/「Manual conflict」）。
    var rowLabel: String {
        switch self {
        case .markers(0): String(localized: "已解决，待标记")
        case .markers(let count): String(localized: "\(count) 处冲突")
        case .manual: String(localized: "需手动处理")
        }
    }

    /// 扫描一组 status 条目里的未合并文件（离开主线程；取消时尽快返回，结果不完整也无妨，调用方会丢弃）。
    /// 只读双方都改 / 都新增的文件，其余类型没有标记可数。
    @concurrent
    static func scan(root: URL, entries: [GitStatusEntry]) async -> [String: ConflictProgress] {
        var result: [String: ConflictProgress] = [:]
        for entry in entries {
            guard case .unmerged(let kind) = entry.kind else { continue }
            if Task.isCancelled { break }
            let scan = kind.writesConflictMarkers && entry.submodule == nil
                ? GitConflictMarkers.scan(fileAt: root.appendingPathComponent(entry.path))
                : nil
            result[entry.path] = ConflictProgress(kind: kind, scan: scan)
        }
        return result
    }
}

/// 全部冲突文件的汇总：状态条文案、「继续」能不能按、提交前要自动暂存哪些文件（纯值，可单测）。
struct ConflictSummary: Equatable {
    /// 未合并的文件数。
    var files = 0
    /// 还没处理完的文件数（有标记，或要手动处理）。
    var pendingFiles = 0
    /// 剩余冲突标记的总处数。
    var regions = 0
    /// 标记已清空、还没暂存的文件：继续 / 提交前自动 `git add`（同 Desktop）。
    var readyPaths: [String] = []

    init() {}

    init(items: [ChangeItem], progress: [String: ConflictProgress]) {
        for item in items where item.section == .conflicted {
            files += 1
            let state = progress[item.path] ?? .manual
            if state.isReady {
                readyPaths.append(item.path)
            } else {
                pendingFiles += 1
                regions += state.remainingMarkers
            }
        }
    }

    /// 每个冲突文件都没有标记了（或根本没有冲突）：可以继续 / 提交。
    var allReady: Bool { pendingFiles == 0 }

    /// 状态条上的进度文案。
    var bannerText: String {
        if allReady { return String(localized: "冲突已全部解决，可以继续") }
        if regions == 0 { return String(localized: "还有 \(pendingFiles) 个文件需要处理") }
        return String(localized: "还有 \(pendingFiles) 个文件 · \(regions) 处冲突")
    }

    /// 不能继续 / 提交的原因；能继续时为 `nil`。
    var blockReason: String? {
        if allReady { return nil }
        if regions > 0 { return String(localized: "还有 \(regions) 处冲突标记未处理，处理后再继续") }
        return String(localized: "还有冲突文件需要选择保留哪一侧，或标记为已解决")
    }
}
