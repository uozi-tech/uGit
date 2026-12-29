import AppKit
import UDesignKit

/// Markdown 表格：整张表一个 AppKit 视图，单元格是 `MarkdownNSTextView`，列宽 / 行高自己算、自己摆。
///
/// 以前每个单元格是一个 SwiftUI representable 放进 `Grid`：Renovate 那种 28 行 × 7 列的表就是 200 来个宿主，
/// SwiftUI 给每个宿主做布局的开销（每个 1ms 量级）远大于建 `NSTextView` 本身，点开 PR 要等半秒多才出详情。
/// 表头一行、分隔线、数据行；单元格不折行，列宽取该列最宽单元格，照旧可选中、链接是小手。
final class MarkdownTableNSView: NSView {
    struct Content: Equatable {
        var header: [String]
        var rows: [[String]]
        var dimmed: Bool
        var linkColor: NSColor
    }

    static let columnSpacing = UD.Space.xxl
    static let rowSpacing = UD.Space.xs
    static let verticalPadding = UD.Space.xxs
    static let separatorColor = UD.dynNS(.white(0.09), .black(0.065))  // 同 UD.border

    private(set) var content: Content?
    /// 行优先：第 0 行是表头。
    private(set) var cells: [[MarkdownNSTextView]] = []
    private(set) var contentSize: CGSize = .zero
    private let separator = SeparatorView()
    private let linkHandler = LinkHandler()

    override var isFlipped: Bool { true }

    convenience init() {
        self.init(frame: .zero)
        addSubview(separator)
    }

    func apply(_ new: Content, onOpenLink: ((URL) -> Void)?) {
        linkHandler.onOpenLink = onOpenLink
        guard new != content else { return }
        let shapeChanged = content.map { $0.header.count != new.header.count || $0.rows.map(\.count) != new.rows.map(\.count) } ?? true
        content = new
        let sources = [new.header] + new.rows
        if shapeChanged {
            cells.joined().forEach { $0.removeFromSuperview() }
            cells = sources.map { row in
                row.map { _ in
                    let cell = MarkdownNSTextView()
                    cell.delegate = linkHandler
                    addSubview(cell)
                    return cell
                }
            }
        }
        for (r, row) in sources.enumerated() {
            let style: MarkdownTextStyle = r == 0 ? .tableHeader() : .tableCell(dimmed: new.dimmed)
            for (c, source) in row.enumerated() {
                cells[r][c].apply(MarkdownNSTextView.Content(source: source, style: style, linkColor: new.linkColor))
            }
        }
        relayout()
    }

    /// 算列宽 / 行高并摆好单元格；结果记在 `contentSize`（SwiftUI 量尺寸时直接给它）。
    private func relayout() {
        let sizes = cells.map { $0.map { $0.fittingSize(width: nil) } }
        let columns = sizes.map(\.count).max() ?? 0
        var widths = [CGFloat](repeating: 0, count: columns)
        for row in sizes { for (c, size) in row.enumerated() { widths[c] = max(widths[c], size.width) } }
        let totalWidth = widths.reduce(0, +) + Self.columnSpacing * CGFloat(max(columns - 1, 0))

        var y = Self.verticalPadding
        for (r, row) in cells.enumerated() {
            let height = sizes[r].map(\.height).max() ?? 0
            var x: CGFloat = 0
            for (c, cell) in row.enumerated() {
                cell.frame = NSRect(x: x, y: y, width: widths[c], height: sizes[r][c].height)
                x += widths[c] + Self.columnSpacing
            }
            y += height + Self.rowSpacing
            if r == 0 {
                separator.frame = NSRect(x: 0, y: y, width: totalWidth, height: 1)
                y += 1 + Self.rowSpacing
            }
        }
        if !cells.isEmpty { y -= Self.rowSpacing }
        contentSize = CGSize(width: ceil(totalWidth), height: ceil(y + Self.verticalPadding))
        invalidateIntrinsicContentSize()
    }

    override var intrinsicContentSize: NSSize { contentSize }

    /// 点链接：注入了 `onOpenLink` 就交给它，否则让 `NSTextView` 按系统默认打开。
    final class LinkHandler: NSObject, NSTextViewDelegate {
        var onOpenLink: ((URL) -> Void)?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let onOpenLink, let url = MarkdownNSTextView.url(from: link) else { return false }
            onOpenLink(url)
            return true
        }
    }

    /// 表头下的分隔线（自绘，随外观取色）。
    private final class SeparatorView: NSView {
        override func draw(_ dirtyRect: NSRect) {
            MarkdownTableNSView.separatorColor.setFill()
            bounds.fill()
        }
    }
}
