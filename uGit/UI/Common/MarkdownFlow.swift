import AppKit
import SwiftUI
import UDesignKit

/// 连着的段落和列表排进同一个文本视图（`MarkdownTextView.flow`）。
///
/// 原来每个段落、每个列表项各是一个 `NSTextView`，一条评论五六个，滚进来一条就要建五六个、滚出去再拆；合成一个以后
/// 还能跨段选中。标题、代码、引用、表格，以及有可点勾选框的列表仍各自成块。
enum MarkdownFlow {
    enum Piece: Equatable {
        case flow([MarkdownDocument.Block])
        case block(MarkdownDocument.Block)

        /// 开头、末尾的那一块（算和邻块的间距用）。合排的一段至少有一块。
        var first: MarkdownDocument.Block {
            switch self {
            case .flow(let blocks): blocks[0]
            case .block(let block): block
            }
        }

        var last: MarkdownDocument.Block {
            switch self {
            case .flow(let blocks): blocks[blocks.count - 1]
            case .block(let block): block
            }
        }
    }

    /// 一个文本视图最多排这么多字（超过就另起一个）：助手的回复边来边排，只重排最后一个视图，不随全文变长。
    private static let characterLimit = 1_200

    /// 把文档切成「能合排的连续几块」和「单独的块」。
    static func pieces(_ blocks: [MarkdownDocument.Block]) -> [Piece] {
        var pieces: [Piece] = []
        var characters = 0
        for block in blocks {
            guard flows(block) else {
                pieces.append(.block(block))
                continue
            }
            if case .flow(let previous)? = pieces.last, characters < characterLimit {
                pieces[pieces.count - 1] = .flow(previous + [block])
            } else {
                pieces.append(.flow([block]))
                characters = 0
            }
            characters += length(block)
        }
        return pieces
    }

    private static func length(_ block: MarkdownDocument.Block) -> Int {
        switch block {
        case .paragraph(let text): text.utf8.count
        case .list(let items): items.reduce(0) { $0 + $1.text.utf8.count }
        default: 0
        }
    }

    static func flows(_ block: MarkdownDocument.Block) -> Bool {
        switch block {
        case .paragraph: true
        // 任务项的勾选框是控件（可点）或符号，不进文字。
        case .list(let items): !items.contains { if case .task = $0.marker { true } else { false } }
        default: false
        }
    }

    private static let itemSpacing = UD.Space.xxs + 1
    private static let markerGap = UD.Space.xs

    static func attributed(_ blocks: [MarkdownDocument.Block], style: MarkdownTextStyle) -> NSAttributedString {
        let result = NSMutableAttributedString()
        for block in blocks {
            switch block {
            case .paragraph(let text):
                append(MarkdownInline.nsAttributed(text, style: style), to: result, spacingBefore: MarkdownMetrics.blockSpacing) { _ in }
            case .list(let items):
                for (index, item) in items.enumerated() {
                    appendItem(item, to: result, style: style, spacingBefore: index == 0 ? MarkdownMetrics.blockSpacing : itemSpacing)
                }
            default: break
            }
        }
        return result
    }

    /// 标记占 `markerWidth`（圆点居中、序号右对齐，序号更宽时撑开），后面隔 `markerGap` 是文字，折行对齐文字。
    private static func appendItem(_ item: MarkdownDocument.ListItem, to result: NSMutableAttributedString, style: MarkdownTextStyle, spacingBefore: CGFloat) {
        let start = CGFloat(item.level) * MarkdownMetrics.listIndent
        let font = DrawFont.digits(MarkdownMetrics.bodySize)
        let marker: String
        let stop: NSTextTab
        var width = MarkdownMetrics.markerWidth
        if case .ordered(let number) = item.marker {
            marker = "\(number)."
            width = max(width, NativeRowPainter.measure(marker, font))
            stop = NSTextTab(textAlignment: .right, location: start + width)
        } else {
            marker = "•"
            stop = NSTextTab(textAlignment: .center, location: start + width / 2)
        }
        let indent = start + width + markerGap
        let line = NSMutableAttributedString(string: "\t\(marker)\t", attributes: [.font: font, .foregroundColor: NSColor(UD.text3)])
        let text = NSMutableAttributedString(attributedString: MarkdownInline.nsAttributed(item.text, style: style))
        // 项里的换行不另起一段（段首的标记、段间距都只有一份）。
        text.mutableString.replaceOccurrences(of: "\n", with: "\u{2028}", range: NSRange(location: 0, length: text.length))
        line.append(text)
        append(line, to: result, spacingBefore: spacingBefore) { paragraph in
            paragraph.lineSpacing = style.lineSpacing
            paragraph.headIndent = indent
            paragraph.tabStops = [stop, NSTextTab(textAlignment: .left, location: indent)]
        }
    }

    /// 接在后面，另起一段；`spacingBefore` 只加在它的第一段上（段落里的单个换行也会分段）。
    private static func append(_ text: NSAttributedString, to result: NSMutableAttributedString, spacingBefore: CGFloat,
                               configure: (NSMutableParagraphStyle) -> Void) {
        let isFirst = result.length == 0
        if !isFirst { result.append(NSAttributedString(string: "\n", attributes: result.attributes(at: result.length - 1, effectiveRange: nil))) }
        let start = result.length
        result.append(text)
        guard result.length > start else { return }
        let paragraph = (result.attribute(.paragraphStyle, at: result.length - 1, effectiveRange: nil) as? NSParagraphStyle)?
            .mutableCopy() as? NSMutableParagraphStyle ?? NSMutableParagraphStyle()
        configure(paragraph)
        result.addAttribute(.paragraphStyle, value: paragraph.copy(), range: NSRange(location: start, length: result.length - start))
        guard !isFirst, let first = paragraph.mutableCopy() as? NSMutableParagraphStyle else { return }
        first.paragraphSpacingBefore = spacingBefore
        let range = (result.string as NSString).paragraphRange(for: NSRange(location: start, length: 0))
        result.addAttribute(.paragraphStyle, value: first, range: range)
    }
}
