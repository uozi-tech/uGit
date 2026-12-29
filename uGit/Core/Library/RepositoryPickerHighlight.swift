import Foundation

/// 标题栏仓库下拉的键盘高亮：↑↓ 在仓库行之间移动，↩ 打开高亮的那一行。
///
/// 行用 `RepositoryGrouping.Entry[groupID:]` 的键标识（同一仓库可在「最近」和所属组各出现一次，各算一行）。
/// 没有显式选中时：有查询就默认高亮第一行（回车打开的就是它），没查询不高亮（平时打开下拉不该有一行被点亮）。
/// 悬停只改高亮、不请求滚动；键盘移动才请求滚动（U3，同 ⌘K 的 `SwitcherHighlight`）。
nonisolated struct RepositoryPickerHighlight: Equatable {
    struct ScrollRequest: Equatable {
        var key: String
        /// 每次键盘移动递增（到头再按也是一次新请求）。
        var serial: Int
    }

    /// 键盘或悬停选中的行；不在当前结果里时视同没有。
    private(set) var key: String?
    private(set) var scrollRequest: ScrollRequest?
    private var defaultsToFirst = false

    /// 当前高亮的行（↩ 打开它）。
    func current(in keys: [String]) -> String? {
        if let key, keys.contains(key) { return key }
        return defaultsToFirst ? keys.first : nil
    }

    /// 查询变了：清掉显式选中，回到默认（有查询高亮第一行）。
    mutating func queryDidChange(_ query: String) {
        key = nil
        scrollRequest = nil
        defaultsToFirst = !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    mutating func hover(_ key: String) {
        self.key = key
    }

    /// 从当前高亮挪 `delta` 行，夹在首尾；没有高亮时 ↓ 到第一行、↑ 到最后一行。
    mutating func move(_ delta: Int, in keys: [String]) {
        guard !keys.isEmpty else { return }
        let next: Int
        if let current = current(in: keys), let index = keys.firstIndex(of: current) {
            next = min(max(index + delta, 0), keys.count - 1)
        } else {
            next = delta > 0 ? 0 : keys.count - 1
        }
        key = keys[next]
        scrollRequest = ScrollRequest(key: keys[next], serial: (scrollRequest?.serial ?? 0) + 1)
    }
}
