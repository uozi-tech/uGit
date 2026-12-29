import Foundation
import Synchronization

/// 跨扫描复用的提交落地结论（docs/branch-cleanup.md §2.4）：一对 `(base 的 sha, tip 的 sha)` 的结论只取决于这两个
/// 提交和它们的历史（对象不可变），所以重扫时 tip 没动的分支直接复用，不再跑 merge-base / cherry / merge-tree。
///
/// - 只缓存判得出的结论：`.unknown`（超时、命令失败）不进缓存，下次重试；
/// - 不缓存工作树里未提交内容的判定：`status` 的输出看不出文件内容又改了没有，缓存会把改过的工作树判成旧结论；
/// - 线程安全，扫描里的并行子任务共用一份；条目数到上限时整个清空重来（够一个窗口反复重扫用）。
public final class GitCleanupScanCache: Sendable {
    public struct Statistics: Sendable, Equatable {
        public var hits: Int
        public var misses: Int
        public var entries: Int
    }

    private struct Key: Hashable {
        var base: String
        var tip: String
    }

    private struct State {
        var landings: [Key: GitCommitLanding] = [:]
        var hits = 0
        var misses = 0
    }

    /// 最多记多少对。
    public static let entryLimit = 20_000

    private let state = Mutex(State())

    public init() {}

    func landing(base: String, tip: String) -> GitCommitLanding? {
        state.withLock { state in
            let value = state.landings[Key(base: base, tip: tip)]
            if value == nil { state.misses += 1 } else { state.hits += 1 }
            return value
        }
    }

    func store(_ landing: GitCommitLanding, base: String, tip: String) {
        state.withLock { state in
            if state.landings.count >= Self.entryLimit { state.landings.removeAll(keepingCapacity: true) }
            state.landings[Key(base: base, tip: tip)] = landing
        }
    }

    /// 命中 / 未命中次数与条目数（测试与诊断用）。
    public var statistics: Statistics {
        state.withLock { Statistics(hits: $0.hits, misses: $0.misses, entries: $0.landings.count) }
    }

    public func removeAll() {
        state.withLock { $0 = State() }
    }
}
