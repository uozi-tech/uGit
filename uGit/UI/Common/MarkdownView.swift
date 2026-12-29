import AppKit
import SwiftUI
import UDesignKit

/// 把 Markdown 排成界面文字的 SwiftUI 外壳，排版在 `MarkdownBodyView`：高度贴内容，宽度占满给它的。
///
/// 任务项（`- [ ]` / `- [x]`）：给了 `onToggleTask` 时勾选框可点，回调带「第几个任务项」（`MarkdownDocument.tasks` 的下标），
/// 由调用方改原文并写回；没给时只读。
struct MarkdownView: View {
    let markdown: String
    var onOpenLink: ((URL) -> Void)?
    var onToggleTask: ((Int) -> Void)?

    var body: some View {
        MarkdownRepresentable(blocks: MarkdownDocumentCache.blocks(for: markdown), onOpenLink: onOpenLink, onToggleTask: onToggleTask)
    }
}

/// 同 `MarkdownView`，但各块平铺成多个子视图（body 是 `ForEach`）：放进 `LazyVStack` 时每块是一个懒加载子项，
/// 长正文（Renovate 的 PR 动辄几十 KB、几百段）只建看得见的那几块，点开不用等全文排完。
/// 块间距由这里给，首块上方留 `firstBlockSpacing`（`.padding` 套在多子项视图上会给每块都加）。
struct MarkdownBlocks: View {
    let markdown: String
    var firstBlockSpacing: CGFloat = 0
    var onOpenLink: ((URL) -> Void)?
    var onToggleTask: ((Int) -> Void)?

    var body: some View {
        // 解析结果按正文缓存，父视图重算时不重新切块；内容没变的块 `MarkdownBodyView` 自己认得出，不重排。
        let blocks = MarkdownDocumentCache.blocks(for: markdown)
        ForEach(Array(blocks.enumerated()), id: \.offset) { index, block in
            MarkdownRepresentable(blocks: [block], onOpenLink: onOpenLink, onToggleTask: onToggleTask)
                .padding(.top, index == 0 ? firstBlockSpacing : MarkdownMetrics.spacing(after: blocks[index - 1], before: block))
        }
    }
}

private struct MarkdownRepresentable: NSViewRepresentable {
    let blocks: [MarkdownDocument.Block]
    let onOpenLink: ((URL) -> Void)?
    let onToggleTask: ((Int) -> Void)?

    func makeNSView(context: Context) -> MarkdownBodyView { MarkdownBodyView() }
    func updateNSView(_ view: MarkdownBodyView, context: Context) { view.show(blocks, onOpen: onOpenLink, onToggleTask: onToggleTask) }
    static func dismantleNSView(_ view: MarkdownBodyView, coordinator: ()) { view.recycle() }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: MarkdownBodyView, context: Context) -> CGSize? {
        // SwiftUI 会拿 0、无穷这些宽度来探：只按真要摆的宽度排版。
        let width = proposal.width.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? UDTextStyle.readingMaxWidth
        return CGSize(width: width, height: nsView.height(width: width))
    }
}

/// 最近解析过的几份正文（同一篇在父视图重算时反复求值；按全文比较，命中就不重新切块）。
@MainActor
enum MarkdownDocumentCache {
    private static var entries: [(markdown: String, blocks: [MarkdownDocument.Block])] = []
    private static let capacity = 8

    static func blocks(for markdown: String) -> [MarkdownDocument.Block] {
        if let index = entries.firstIndex(where: { $0.markdown == markdown }) {
            let entry = entries.remove(at: index)
            entries.append(entry)
            return entry.blocks
        }
        let blocks = MarkdownDocument(markdown).blocks
        entries.append((markdown, blocks))
        if entries.count > capacity { entries.removeFirst() }
        return blocks
    }
}

enum MarkdownMetrics {
    /// 段落、列表、代码块之间。
    static let blockSpacing = UD.Space.md
    static let bodySize = UDTextStyle.reading.size
    static let listIndent: CGFloat = 18
    static let markerWidth: CGFloat = 14

    /// 相邻两块的间距。标题离上文远、离下文近，不靠放大字号也看得出它管哪一段。
    static func spacing(after previous: MarkdownDocument.Block, before next: MarkdownDocument.Block) -> CGFloat {
        if previous.isHeading { return UD.Space.xs }
        return next.isHeading ? 20 : blockSpacing
    }

    /// 正文里的标题不压过页面自己的标题（PR 标题 16）：一级 15，其余与正文同字号、只加粗。
    static func headingStyle(_ level: Int) -> UDTextStyle {
        level == 1 ? .section : UDTextStyle(size: UDTextStyle.reading.size, line: 20, weight: .semibold)
    }
}

extension MarkdownDocument.Block {
    var isHeading: Bool { if case .heading = self { true } else { false } }

    /// 按长文限宽的块。
    var isReadingText: Bool {
        switch self {
        case .heading, .paragraph, .list, .quote: true
        default: false
        }
    }
}

/// 行内 Markdown → `AttributedString`：加粗 / 斜体 / 删除线由系统解析的 `inlinePresentationIntent` 表达，
/// 行内代码换等宽字体加浅底，图片变成指向图片地址的链接，排版用的 HTML 标签按 `MarkdownInlineHTML` 处理。
enum MarkdownInline {
    static func attributed(_ source: String, codeSize: CGFloat) -> AttributedString {
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return AttributedString(source)
        }
        var result = AttributedString()
        for run in parsed.runs {
            var piece = AttributedString(parsed[run.range])
            let intent = run.inlinePresentationIntent ?? []
            if intent.contains(.inlineHTML) || intent.contains(.blockHTML) {
                guard let replacement = MarkdownInlineHTML.replacement(for: String(piece.characters)) else {
                    piece.inlinePresentationIntent = nil
                    result.append(piece)
                    continue
                }
                result.append(AttributedString(replacement))
                continue
            }
            if intent.contains(.code) {
                piece.swiftUI.font = UD.mono(codeSize)
                piece.swiftUI.backgroundColor = UD.uw06
            }
            if piece.link == nil, let image = run.imageURL {
                piece.link = image
            }
            result.append(piece)
        }
        return result
    }

    /// AppKit 版（`MarkdownTextView` 用）：同样的行内规则，字号字色取 `style`，颜色是随外观解析的动态 `NSColor`。
    /// 链接字符带 `.link`（图片地址也算），显示色由 `NSTextView.linkTextAttributes` 统一给。
    static func nsAttributed(_ source: String, style: MarkdownTextStyle) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.lineSpacing
        let baseFont = style.font
        let base: [NSAttributedString.Key: Any] = [
            .font: baseFont,
            .foregroundColor: MarkdownNSPalette.color(style.tone),
            .paragraphStyle: paragraph,
        ]
        if style.isVerbatim { return NSAttributedString(string: source, attributes: base) }
        let result = NSMutableAttributedString()
        let options = AttributedString.MarkdownParsingOptions(
            interpretedSyntax: .inlineOnlyPreservingWhitespace,
            failurePolicy: .returnPartiallyParsedIfPossible
        )
        guard let parsed = try? AttributedString(markdown: source, options: options) else {
            return NSAttributedString(string: source, attributes: base)
        }
        for run in parsed.runs {
            var text = String(parsed[run.range].characters)
            let intent = run.inlinePresentationIntent ?? []
            var attributes = base
            if intent.contains(.inlineHTML) || intent.contains(.blockHTML) {
                if let replacement = MarkdownInlineHTML.replacement(for: text) { text = replacement }
                result.append(NSAttributedString(string: text, attributes: attributes))
                continue
            }
            if intent.contains(.code) {
                attributes[.font] = DrawFont.mono(style.codeSize)
                // 浅底由 `MarkdownNSTextView` 按每行字形自己画（见 `codeBackgroundRects`），不用 `.backgroundColor`。
                attributes[MarkdownNSTextView.inlineCode] = true
            } else {
                attributes[.font] = Self.font(baseFont, bold: intent.contains(.stronglyEmphasized), italic: intent.contains(.emphasized))
            }
            if intent.contains(.strikethrough) {
                attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue
            }
            if let link = run.link ?? run.imageURL {
                attributes[.link] = link
            }
            result.append(NSAttributedString(string: text, attributes: attributes))
        }
        MarkdownNSTextView.reserveInlineCodePadding(in: result)
        return result
    }

    private static func font(_ base: NSFont, bold: Bool, italic: Bool) -> NSFont {
        guard bold || italic else { return base }
        var font = bold ? DrawFont.system(base.pointSize, .bold) : base
        if italic { font = NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) }
        return font
    }

    /// 去掉标记后的纯文字（无障碍标签、测试用）。
    static func plainText(_ source: String) -> String {
        String(attributed(source, codeSize: MarkdownMetrics.bodySize).characters)
    }
}
