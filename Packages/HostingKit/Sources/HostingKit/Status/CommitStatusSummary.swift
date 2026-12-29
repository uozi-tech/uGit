import Foundation

/// 一项检查（或合并后整体）的三态结论。
public enum CommitCheckState: String, Sendable, Hashable, Codable, Comparable {
    case success
    case pending
    case failure

    /// 合并时的优先级：failure > pending > success。
    var severity: Int {
        switch self {
        case .success: 0
        case .pending: 1
        case .failure: 2
        }
    }

    public static func < (lhs: CommitCheckState, rhs: CommitCheckState) -> Bool {
        lhs.severity < rhs.severity
    }
}

/// 某个 ref 上的单项检查：旧式 commit status 或 GitHub check run。
public struct CommitCheck: Sendable, Hashable, Codable {
    public enum Source: String, Sendable, Hashable, Codable {
        /// commit status（GitHub 的 `statuses`、Gitea 的 commit status）。
        case status
        /// GitHub check run。
        case checkRun
    }

    public var source: Source
    /// status 的 context，或 check run 的名字。
    public var name: String
    public var state: CommitCheckState
    /// 平台原始状态 / 结论（`warning`、`neutral`、`timed_out`……），供 UI 展示细节。
    public var rawState: String
    public var description: String
    public var targetURL: URL?
    /// check run 所属 App（例如 "GitHub Actions"）；status 为 nil。
    public var appName: String?
    public var startedAt: Date?
    public var completedAt: Date?

    public init(
        source: Source,
        name: String,
        state: CommitCheckState,
        rawState: String,
        description: String = "",
        targetURL: URL? = nil,
        appName: String? = nil,
        startedAt: Date? = nil,
        completedAt: Date? = nil
    ) {
        self.source = source
        self.name = name
        self.state = state
        self.rawState = rawState
        self.description = description
        self.targetURL = targetURL
        self.appName = appName
        self.startedAt = startedAt
        self.completedAt = completedAt
    }
}

/// 某个 ref 的 CI 汇总：整体结论 + 每项检查明细。
public struct CommitStatusSummary: Sendable, Hashable, Codable {
    public var state: CommitCheckState
    public var checks: [CommitCheck]
    /// `checks` 是不是完整明细。列表批量查询只要总结论时为 false（`checks` 为空），明细要另查。
    public var checksIncluded: Bool

    public init(state: CommitCheckState, checks: [CommitCheck], checksIncluded: Bool = true) {
        self.state = state
        self.checks = checks
        self.checksIncluded = checksIncluded
    }

    /// 只有总结论、没有明细（GitHub 列表批量查询）。
    public static func stateOnly(_ state: CommitCheckState) -> CommitStatusSummary {
        CommitStatusSummary(state: state, checks: [], checksIncluded: false)
    }

    private enum CodingKeys: String, CodingKey { case state, checks, checksIncluded }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        state = try container.decode(CommitCheckState.self, forKey: .state)
        checks = try container.decode([CommitCheck].self, forKey: .checks)
        checksIncluded = try container.decodeIfPresent(Bool.self, forKey: .checksIncluded) ?? true
    }

    /// 合并多项检查：failure > pending > success。没有任何检查时返回 nil（UI 不显示图标），
    /// 与 Electron 版 `createCombinedCheckFromChecks` 返回 null 一致。
    public static func combining(_ checks: [CommitCheck]) -> CommitStatusSummary? {
        guard let worst = checks.map(\.state).max() else { return nil }
        return CommitStatusSummary(state: worst, checks: checks)
    }

    /// 各状态的数量，用于 hover 明细里的「2 失败 · 1 进行中」。
    public var counts: [CommitCheckState: Int] {
        checks.reduce(into: [:]) { $0[$1.state, default: 0] += 1 }
    }
}

// MARK: - 状态映射规则

/// 平台原始状态到三态的映射，GitHub / Gitea 共用。
public enum CommitStatusMapping {
    /// commit status 的 state：`success` → success，`pending` → pending，
    /// `failure` / `error` / Gitea 的 `warning` / 未知值 → failure（Electron 版把 `warning` 当 failure）。
    /// GitHub GraphQL `statusCheckRollup.state`（`SUCCESS` / `PENDING` / `EXPECTED` / `FAILURE` / `ERROR`）。
    public static func rollupState(_ raw: String) -> CommitCheckState {
        statusState(raw.lowercased())
    }

    public static func statusState(_ raw: String) -> CommitCheckState {
        switch raw.lowercased() {
        case "success": .success
        // GraphQL 的 `EXPECTED`：分支保护要求、但还没上报的 status。
        case "pending", "expected": .pending
        default: .failure
        }
    }

    /// check run：未完成（`queued` / `in_progress` / `waiting` …）→ pending；
    /// 完成后 `success` / `neutral` / `skipped` → success，
    /// `failure` / `action_required` / `timed_out` / `cancelled` / `stale` → failure，
    /// 结论缺失或未知 → pending（与 GitHub Desktop 的 in-progress 兜底一致）。
    public static func checkRunState(status: String, conclusion: String?) -> CommitCheckState {
        guard status.lowercased() == "completed", let conclusion else { return .pending }
        switch conclusion.lowercased() {
        case "success", "neutral", "skipped": return .success
        case "failure", "action_required", "timed_out", "cancelled", "canceled", "stale", "startup_failure":
            return .failure
        default: return .pending
        }
    }
}

// MARK: - 批量查询

/// 一个 sha 的查询结果：没有任何检查时成功值为 nil。
public typealias CommitStatusResult = Result<CommitStatusSummary?, any Error>

public enum CommitStatusBatch {
    /// 平台没有批量接口时逐个查：最多 `limit` 个并发，全部回来后一起返回。
    public static func fanOut(
        _ refs: [String],
        limit: Int = 6,
        fetch: @escaping @Sendable (String) async throws -> CommitStatusSummary?
    ) async -> [String: CommitStatusResult] {
        var seen: Set<String> = []
        let unique = refs.filter { seen.insert($0).inserted }
        return await withTaskGroup(of: (String, CommitStatusResult).self) { group in
            var results: [String: CommitStatusResult] = [:]
            var pending = unique[...]
            func addNext() {
                guard let ref = pending.popFirst() else { return }
                // 子任务里不要在含 `try await` 的 `do` / `catch` 块内 `return`：Swift 6.4.2（Xcode 27.2）-O 下这种写法
                // 会让 `group.next()` 提前返回 nil，组在子任务还没完成时就被销毁，子任务回报时在
                // `TaskGroup::offer` 里崩溃（1.0.0 build 270 的崩溃报告）。先赋值、出块后只 return 一次。
                group.addTask {
                    let result: CommitStatusResult
                    do { result = .success(try await fetch(ref)) } catch { result = .failure(error) }
                    return (ref, result)
                }
            }
            for _ in 0..<max(limit, 1) { addNext() }
            while let (ref, result) = await group.next() {
                results[ref] = result
                addNext()
            }
            return results
        }
    }
}
