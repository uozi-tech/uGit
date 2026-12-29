import Foundation
import GitKit
import Observation
import UControlKit

/// 「agent 改完交给人审」的闭环（计划 §6.2 `review`）：外部 agent 经 `ugitctl review` 把一次提交
/// （说明 + 要一起提交的路径）推进来，uGit 在打开该仓库的窗口里弹审阅面板（diff 预览 + 可编辑的说明），
/// **用户点「提交」才真的提交**；点「拒绝」或 agent 等不及（超时 / 断开）就撤回。命令行那头一直等到结果。
@Observable
final class ReviewCenter {
    struct Request: Identifiable, Equatable {
        let id: UUID
        let repositoryPath: String
        let repositoryTitle: String
        var summary: String
        var description: String
        /// 提交前先 `git add --all` 的路径（相对仓库根）；空 = 只提交已暂存的改动。
        let paths: [String]
        /// 预览：提交会包含的完整 diff（在临时 index 上算的，不动真实暂存区）。
        let diff: String
        let createdAt: Date
        /// 面板里显示的那一段（建请求时算一次）：锁文件、生成代码之类的大 diff 整段塞进一个 `Text` 会卡住主线程。
        let diffPreview: String
        /// `diffPreview` 之后没显示的行数（提交时照样包含）。
        let omittedDiffLines: Int

        init(id: UUID, repositoryPath: String, repositoryTitle: String, summary: String, description: String, paths: [String],
             diff: String, createdAt: Date) {
            self.id = id
            self.repositoryPath = repositoryPath
            self.repositoryTitle = repositoryTitle
            self.summary = summary
            self.description = description
            self.paths = paths
            self.diff = diff
            self.createdAt = createdAt
            (diffPreview, omittedDiffLines) = Self.preview(of: diff)
        }

        /// 取前 `maxLines` 行、且不超过 `maxBytes`（按行截，不截半行）；返回显示的部分与剩下的行数。
        static func preview(of diff: String, maxLines: Int = 2000, maxBytes: Int = 256 * 1024) -> (text: String, omittedLines: Int) {
            let bytes = diff.utf8
            var lines = 0
            var cut = bytes.endIndex
            var index = bytes.startIndex
            var lineStart = bytes.startIndex
            while index != bytes.endIndex {
                if bytes[index] == UInt8(ascii: "\n") {
                    let next = bytes.index(after: index)
                    if lines == maxLines || bytes.distance(from: bytes.startIndex, to: next) > maxBytes {
                        cut = lineStart
                        break
                    }
                    lines += 1
                    lineStart = next
                }
                index = bytes.index(after: index)
            }
            // 最后一行没有换行符：也算一行，同样受两个上限约束。
            if cut == bytes.endIndex, lineStart != bytes.endIndex, lines == maxLines || bytes.count > maxBytes {
                cut = lineStart
            }
            guard cut != bytes.endIndex else { return (diff, 0) }
            let rest = diff.utf8[cut...]
            let omitted = rest.reduce(0) { $1 == UInt8(ascii: "\n") ? $0 + 1 : $0 } + (rest.last == UInt8(ascii: "\n") ? 0 : 1)
            return (String(diff[..<cut]), omitted)
        }
    }

    enum Outcome: Equatable, Sendable {
        case committed(sha: String, summary: String, description: String)
        case rejected
        case withdrawn
    }

    /// 等用户决定的审阅，先来的在前。
    private(set) var pending: [Request] = []
    /// 提交失败（hook 拒绝等）的原因，按审阅 id。面板上显示，用户可以改了再试或拒绝。
    private(set) var failures: [UUID: String] = [:]
    /// 正在提交的审阅。
    private(set) var committing: Set<UUID> = []

    @ObservationIgnored private var waiters: [UUID: CheckedContinuation<Outcome, Never>] = [:]
    @ObservationIgnored let client: () -> GitClient
    /// 有新审阅进来：把它所在仓库在窗口里打开、露出界面（App 接 `WindowRegistry`）。
    @ObservationIgnored var onRequest: ((Request) -> Void)?
    /// 提交落地后：让打开这个仓库的窗口刷新。
    @ObservationIgnored var onCommitted: ((String) -> Void)?
    /// 窗口里打开着的这个仓库的模型（App 接 `WindowRegistry`）。有的话提交走它的 `performExternal`
    /// ——状态栏显示、与界面操作互斥、⌘Q 退出确认计入——并与它的提交说明草稿（`CommitDraft`）对账。
    @ObservationIgnored var repositoryModel: ((String) -> RepositoryModel?)?
    /// 没有窗口打开该仓库时，提交登记成 `QuitGuard` 的后台操作。
    @ObservationIgnored weak var quitGuard: QuitGuard?

    init(client: @escaping () -> GitClient) {
        self.client = client
    }

    func request(id: UUID) -> Request? {
        pending.first { $0.id == id }
    }

    func pending(forRepository path: String) -> Request? {
        let key = RepositoryAccess.normalized(path)
        return pending.first { RepositoryAccess.normalized($0.repositoryPath) == key }
    }

    /// 挂一个审阅并等结果。`timeout` 到了、或调用方的任务被取消（客户端断开）都按「撤回」收场。
    /// 等待期间每隔几秒打一次 `ControlActivity.touch()`，socket 服务端就不会把它判成卡死。
    func submit(_ request: Request, timeout: Duration) async -> Outcome {
        let id = request.id
        let outcome = await withTaskCancellationHandler {
            await withCheckedContinuation { (continuation: CheckedContinuation<Outcome, Never>) in
                if Task.isCancelled {
                    continuation.resume(returning: .withdrawn)
                    return
                }
                waiters[id] = continuation
                pending.append(request)
                onRequest?(request)
                let keepAlive = Task { [weak self] in
                    let clock = ContinuousClock()
                    let deadline = clock.now.advanced(by: timeout)
                    while clock.now < deadline {
                        ControlActivity.touch()
                        try? await Task.sleep(for: .seconds(2))
                        if Task.isCancelled || self?.waiters[id] == nil { return }
                    }
                    self?.finish(id, with: .withdrawn)
                }
                keepAliveTasks[id] = keepAlive
            }
        } onCancel: {
            Task { @MainActor [weak self] in self?.finish(id, with: .withdrawn) }
        }
        return outcome
    }

    @ObservationIgnored private var keepAliveTasks: [UUID: Task<Void, Never>] = [:]

    /// 用户点「提交」：按（可能改过的）说明先 add 指定路径、再提交。失败时审阅留着，原因记进 `failures`。
    func approve(_ id: UUID, summary: String, description: String) async {
        guard let request = request(id: id), !committing.contains(id) else { return }
        let trimmed = summary.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            failures[id] = String(localized: "提交标题不能为空")
            return
        }
        committing.insert(id)
        failures[id] = nil
        let client = client()
        let root = URL(fileURLWithPath: request.repositoryPath, isDirectory: true)
        let message = GitCommitMessage.compose(summary: trimmed, description: description, coAuthors: [])
        let paths = request.paths
        let work: @Sendable () async throws -> String = {
            if !paths.isEmpty {
                try await client.stage(paths: paths, in: root)
            }
            return try await client.commit(message: message, in: root)
        }
        do {
            let sha: String
            let model = repositoryModel?(request.repositoryPath)
            if let model {
                sha = try await model.performExternal(String(localized: "正在提交「\(trimmed)」…")) { try await work() }
                // 用户在审阅里用的就是编辑区那份草稿（「改用编辑区的说明」），提交后照常清掉，和自己点提交一样。
                let draft = model.changes.draft
                if draft.persistableSnapshot != nil, Self.same(draft.summary, trimmed), Self.same(draft.body, description) {
                    draft.reset()
                }
            } else {
                let token = quitGuard?.beginBackground(String(localized: "正在提交「\(trimmed)」…"))
                defer { if let token { quitGuard?.endBackground(token) } }
                sha = try await work()
            }
            committing.remove(id)
            onCommitted?(request.repositoryPath)
            finish(id, with: .committed(sha: sha, summary: trimmed, description: description))
        } catch let busy as ExternalWriteBusy {
            committing.remove(id)
            failures[id] = busy.description
        } catch {
            committing.remove(id)
            failures[id] = GitErrorPresentation.message(for: error)
            onCommitted?(request.repositoryPath)
        }
    }

    private static func same(_ lhs: String, _ rhs: String) -> Bool {
        lhs.trimmingCharacters(in: .whitespacesAndNewlines) == rhs.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func reject(_ id: UUID) {
        finish(id, with: .rejected)
    }

    private func finish(_ id: UUID, with outcome: Outcome) {
        keepAliveTasks.removeValue(forKey: id)?.cancel()
        pending.removeAll { $0.id == id }
        failures[id] = nil
        guard let waiter = waiters.removeValue(forKey: id) else { return }
        waiter.resume(returning: outcome)
    }
}
