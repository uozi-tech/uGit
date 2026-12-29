import AppKit
import HostingKit
import Testing
import UDesignKit
@testable import uGit

@Suite("Markdown 合排：连着的段落与列表进同一个文本视图")
struct MarkdownFlowTests {
    private func pieces(_ markdown: String) -> [MarkdownFlow.Piece] { MarkdownFlow.pieces(MarkdownDocument(markdown).blocks) }

    @Test("段落、列表连着的合成一块；代码、标题、带勾选框的列表各自成块")
    func grouping() {
        let result = pieces("para one\n\n- a\n- b\n\npara two\n\n```\ncode\n```\n\npara three\n\n- [ ] todo")
        #expect(result.count == 4)
        guard case .flow(let first)? = result.first else { Issue.record("第一块应是合排"); return }
        #expect(first.count == 3)
        if case .block(.code) = result[1] {} else { Issue.record("代码块应单独成块") }
        if case .flow(let blocks) = result[2] { #expect(blocks == [.paragraph("para three")]) } else { Issue.record("代码后面的段落另起一块") }
        if case .block(.list) = result[3] {} else { Issue.record("带勾选框的列表应单独成块") }
    }

    @Test("太长时分成几块：前面的块内容不随后面追加的文字变")
    func splitsLongText() {
        let paragraph = String(repeating: "word ", count: 100)
        let base = pieces(Array(repeating: paragraph, count: 10).joined(separator: "\n\n"))
        let extended = pieces(Array(repeating: paragraph, count: 10).joined(separator: "\n\n") + "\n\ntail")
        #expect(base.count > 2)
        #expect(base.dropLast() == extended.prefix(base.count - 1))
    }

    @Test("列表的标记、缩进与段距；项里的换行不另起一段")
    func listLayout() throws {
        let text = MarkdownFlow.attributed(MarkdownDocument("intro\n\n1. first\n2. second\n   - nested").blocks, style: .paragraph(dimmed: false))
        #expect(text.string == "intro\n\t1.\tfirst\n\t2.\tsecond\n\t•\tnested")
        func style(_ needle: String) throws -> NSParagraphStyle {
            let range = (text.string as NSString).range(of: needle)
            return try #require(text.attribute(.paragraphStyle, at: range.location, effectiveRange: nil) as? NSParagraphStyle)
        }
        #expect(try style("intro").paragraphSpacingBefore == 0)
        let first = try style("first"), second = try style("second"), nested = try style("nested")
        #expect(first.paragraphSpacingBefore > second.paragraphSpacingBefore)
        #expect(second.paragraphSpacingBefore > 0)
        #expect(first.headIndent == second.headIndent)
        #expect(nested.headIndent >= MarkdownMetrics.listIndent + MarkdownMetrics.markerWidth)

        let multiline = MarkdownFlow.attributed([.list([.init(marker: .bullet, level: 0, text: "a\nb")])], style: .paragraph(dimmed: false))
        #expect(multiline.string == "\t•\ta\u{2028}b")
    }

    @Test("标题离上文远、离下文近；其余块等距")
    func headingSpacing() {
        let blocks = MarkdownDocument("para\n\n## 改动\n\n- a\n\n```\ncode\n```").blocks
        #expect(blocks.count == 4)
        let gaps = (1..<blocks.count).map { MarkdownMetrics.spacing(after: blocks[$0 - 1], before: blocks[$0]) }
        #expect(gaps[0] >= gaps[1] * 3)
        #expect(gaps[2] == MarkdownMetrics.blockSpacing)
    }

    @Test("评论正文：宽栏里文字限宽，窄栏里不越界")
    func commentTextWidth() {
        let comment = HostingComment(id: "1", body: String(repeating: "推送失败后按间隔重试，锁屏期间暂停。", count: 20))
        let view = HostingCommentView()
        view.show(comment) { _ in }
        for width: CGFloat in [820, 420, 220] {
            view.frame = NSRect(x: 0, y: 0, width: width, height: view.height(width: width))
            view.layoutSubtreeIfNeeded()
            guard let text = UIProbe.views(of: MarkdownNSTextView.self, in: view).first else { Issue.record("没有正文"); return }
            let frame = text.convert(text.bounds, to: view)
            #expect(frame.width <= UDTextStyle.readingMaxWidth)
            #expect(frame.maxX <= width + 0.5)
            #expect(frame.maxY <= view.bounds.height + 0.5)
        }
    }

    @Test("文本视图回收再用：内容换成新的，不留上一份的选区与代理")
    func reuse() {
        let view = MarkdownNSTextView.dequeue()
        view.apply(.init(source: "old text", style: .paragraph(dimmed: false), linkColor: .systemBlue))
        view.setSelectedRange(NSRange(location: 0, length: 3))
        view.enqueue()
        #expect(view.selectedRange().length == 0)
        #expect(view.delegate == nil)
        let again = MarkdownNSTextView.dequeue()
        again.apply(.init(source: "new", style: .tableCell(dimmed: false), linkColor: .systemRed))
        #expect(again.string == "new")
    }
}
