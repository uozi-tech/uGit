import Foundation
import GitKit

/// 各仓库没提交的提交说明草稿（标题、正文、共同作者），按仓库路径存进 `UserDefaults`。
///
/// 切仓库、关窗、⌘Q 都不丢写了一半的说明（ux-lessons U1 / L2，照 uTerm `5ae446d4`）：
/// - 编辑时攒 `saveDelay`（300ms）再写，不每个字符写一次；
/// - 关窗、关仓库、App 退出时 `flush()` 同步写出（`applicationWillTerminate` 里调）；
/// - 提交成功后草稿被清空，空草稿即删除这条记录。
///
/// 只存用户自己写的内容：勾选 amend 时从 HEAD 读来的、合并停下时从 `MERGE_MSG` 读来的说明不存
/// （下次会重新读到）；amend 勾选状态也不存（悄悄恢复成「修改上一次提交」太危险）。
final class CommitDraftStore {
    /// 一份草稿的持久化形态。
    struct Snapshot: Codable, Equatable {
        struct CoAuthor: Codable, Equatable {
            var name: String
            var email: String
        }

        var summary: String
        var body: String
        var coAuthors: [CoAuthor]

        init(summary: String, body: String, coAuthors: [GitCoAuthor]) {
            self.summary = summary
            self.body = body
            self.coAuthors = coAuthors.map { CoAuthor(name: $0.name, email: $0.email) }
        }

        var gitCoAuthors: [GitCoAuthor] { coAuthors.map { GitCoAuthor(name: $0.name, email: $0.email) } }
    }

    private let defaults: UserDefaults
    private let saveDelay: Duration
    private var drafts: [String: Snapshot]
    private var saveTask: Task<Void, Never>?
    /// 有改动还没写出。
    private(set) var hasPendingWrites = false

    init(defaults: UserDefaults, saveDelay: Duration = .milliseconds(300)) {
        self.defaults = defaults
        self.saveDelay = saveDelay
        if let data = defaults.data(forKey: DefaultsKey.commitDrafts),
           let decoded = try? JSONDecoder().decode([String: Snapshot].self, from: data) {
            drafts = decoded
        } else {
            drafts = [:]
        }
    }

    /// 键：标准化后的仓库路径（同一仓库从不同入口打开也落到同一条）。
    static func key(for root: URL) -> String { root.standardizedFileURL.path }

    func snapshot(for root: URL) -> Snapshot? {
        drafts[Self.key(for: root)]
    }

    /// 记下草稿（`nil` = 清掉）；`saveDelay` 后写出。
    func update(_ snapshot: Snapshot?, for root: URL) {
        let key = Self.key(for: root)
        guard drafts[key] != snapshot else { return }
        drafts[key] = snapshot
        hasPendingWrites = true
        saveTask?.cancel()
        saveTask = Task { [weak self, saveDelay] in
            try? await Task.sleep(for: saveDelay)
            guard !Task.isCancelled else { return }
            self?.flush()
        }
    }

    /// 立即同步写出（关窗、退出时）。没有未写的改动时什么都不做。
    func flush() {
        saveTask?.cancel()
        saveTask = nil
        guard hasPendingWrites else { return }
        hasPendingWrites = false
        if drafts.isEmpty {
            defaults.removeObject(forKey: DefaultsKey.commitDrafts)
        } else if let data = try? JSONEncoder().encode(drafts) {
            defaults.set(data, forKey: DefaultsKey.commitDrafts)
        }
    }

    // MARK: - 与 `CommitDraft` 接线

    /// 把草稿恢复进 `draft`，之后它的每次编辑都记进本存储。
    func attach(_ draft: CommitDraft, root: URL) {
        if let saved = snapshot(for: root) {
            draft.restore(saved)
        }
        draft.onEdit = { [weak self] draft in
            self?.update(draft.persistableSnapshot, for: root)
        }
    }
}
