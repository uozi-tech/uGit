import Foundation
import Observation
import GitKit

/// diff 区里选中的行（`DiffLayout.rows` 的下标）。AppKit 的 `DiffDocumentView` 写，SwiftUI 的
/// 操作栏读，二者经它同步。换文档时清空。
@Observable
final class DiffSelection {
    private(set) var rows = IndexSet()
    /// 这份选择属于哪个版式（`DiffLayout.id`）；版式换了选择即作废。
    private(set) var layoutID: UUID?

    func set(_ rows: IndexSet, layoutID: UUID?) {
        if self.rows != rows { self.rows = rows }
        if self.layoutID != layoutID { self.layoutID = layoutID }
    }

    func clear() {
        set(IndexSet(), layoutID: nil)
    }

    /// 在给定版式下选中的改动行；选择不属于这个版式时为空。
    func lineIDs(in layout: DiffLayout) -> Set<GitDiffLineID> {
        guard layoutID == layout.id else { return [] }
        return layout.lineIDs(forRows: rows)
    }
}

nonisolated extension DiffLayout {
    /// 行下标 → 选中的改动行。选中 hunk 头 = 选中整块的改动行；上下文行忽略。
    func lineIDs(forRows indexes: IndexSet) -> Set<GitDiffLineID> {
        var ids: Set<GitDiffLineID> = []
        for index in indexes where index >= 0 && index < rows.count {
            let row = rows[index]
            switch row.kind {
            case .hunkHeader:
                ids.formUnion(file.changeLineIDs(inHunk: Int(row.hunk)))
            case .added, .removed:
                ids.insert(GitDiffLineID(hunk: Int(row.hunk), line: Int(row.line)))
            case .context, .gap, .expanded:
                continue
            }
        }
        return ids
    }

    /// 某个 hunk 的全部行（含 hunk 头）的下标，「点 hunk 头选中整块」用。
    func rowRange(ofHunkAt index: Int) -> ClosedRange<Int>? {
        guard index >= 0, index < rows.count, rows[index].isHunkRow else { return nil }
        let hunk = rows[index].hunk
        var start = index
        while start > 0, rows[start - 1].isHunkRow, rows[start - 1].hunk == hunk { start -= 1 }
        var end = index
        while end + 1 < rows.count, rows[end + 1].isHunkRow, rows[end + 1].hunk == hunk { end += 1 }
        return start...end
    }

    /// 包含该行的 hunk 下标（折叠 / 展开的上下文行不属于任何 hunk）。
    func hunkIndex(atRow index: Int) -> Int? {
        guard index >= 0, index < rows.count, rows[index].isHunkRow else { return nil }
        return Int(rows[index].hunk)
    }

    /// 选区换到同一份 diff 的新版式上（展开上下文、重载）：hunk 里的行按 (hunk, 行) 对过去，
    /// 折叠 / 展开的上下文行丢掉。
    func remapSelection(_ selection: IndexSet, to other: DiffLayout) -> IndexSet {
        guard other.file.hunks.count == file.hunks.count else { return IndexSet() }
        var result = IndexSet()
        for index in selection where index >= 0 && index < rows.count {
            let row = rows[index]
            guard row.isHunkRow else { continue }
            if row.kind == .hunkHeader {
                if Int(row.hunk) < other.hunkHeaderRows.count { result.insert(other.hunkHeaderRows[Int(row.hunk)]) }
            } else if let mapped = other.row(forHunk: Int(row.hunk), line: Int(row.line)) {
                result.insert(mapped)
            }
        }
        return result
    }
}
