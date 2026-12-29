import AppKit
import GitKit

/// diff 正文对 VoiceOver：整块是一个只读文本区，一行统一行一行字（增删行带 `+` / `-`，折叠行读「⋯ 隐藏 N 行」）。
/// 自绘视图默认什么都不报；这里给出全文、按行换算、选中的行与当前行，VoiceOver 能逐行读、读选中的行；
/// 当前行停在折叠行上时多一个「展开」动作（同 ↩）。并排模式也按统一行读（选区本来就是统一行）。
extension DiffDocumentView {
    var accessibilityText: DiffAccessibilityText? {
        guard let layout else { return nil }
        if let cached = accessibilityTextCache { return cached }
        let text = DiffAccessibilityText(layout: layout) { [weak self] gap in
            self?.gapItems(gap).first?.label ?? ""
        }
        accessibilityTextCache = text
        return text
    }

    override func isAccessibilityElement() -> Bool { layout != nil }

    override func accessibilityRole() -> NSAccessibility.Role? { .textArea }

    override func accessibilityLabel() -> String? {
        layout.map { String(localized: "\($0.file.path) 的改动") }
    }

    override func accessibilityValue() -> Any? { accessibilityText?.string ?? "" }

    override func isAccessibilityEnabled() -> Bool { true }

    override func accessibilityNumberOfCharacters() -> Int { accessibilityText?.length ?? 0 }

    override func accessibilitySelectedText() -> String? {
        guard let layout, !selection.isEmpty else { return "" }
        return layout.copyText(rows: selection)
    }

    /// 选中的行（首行到末行）；没选时是当前行行首的插入点。
    override func accessibilitySelectedTextRange() -> NSRange {
        guard let text = accessibilityText else { return NSRange(location: 0, length: 0) }
        if let first = selection.first, let last = selection.last, let range = text.range(forLines: first, through: last) {
            return range
        }
        let line = cursor.flatMap(unifiedRow(forDisplay:)) ?? 0
        return NSRange(location: text.range(forLine: line)?.location ?? 0, length: 0)
    }

    override func accessibilityInsertionPointLineNumber() -> Int {
        cursor.flatMap(unifiedRow(forDisplay:)) ?? selection.first ?? 0
    }

    override func accessibilityVisibleCharacterRange() -> NSRange {
        guard let text = accessibilityText else { return NSRange(location: 0, length: 0) }
        let visible = enclosingScrollView?.contentView.documentVisibleRect ?? visibleRect
        let rows = geometry.rows(intersecting: visible.minY, visible.maxY, rowCount: displayRowCount)
        guard let firstDisplay = rows.first, let lastDisplay = rows.last,
              let first = unifiedRow(forDisplay: firstDisplay), let last = unifiedRow(forDisplay: lastDisplay) else {
            return NSRange(location: 0, length: 0)
        }
        return text.range(forLines: min(first, last), through: max(first, last)) ?? NSRange(location: 0, length: 0)
    }

    override func accessibilityLine(for index: Int) -> Int {
        accessibilityText?.line(forIndex: index) ?? 0
    }

    override func accessibilityRange(forLine line: Int) -> NSRange {
        accessibilityText?.range(forLine: line) ?? NSRange(location: NSNotFound, length: 0)
    }

    override func accessibilityString(for range: NSRange) -> String? {
        accessibilityText?.substring(in: range)
    }

    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        guard let layout, let cursor, let row = unifiedRow(forDisplay: cursor), layout.rows[row].kind == .gap else { return nil }
        return [NSAccessibilityCustomAction(name: String(localized: "展开折叠的行")) { [weak self] in
            self?.expandAtCursor()
            return true
        }]
    }
}
