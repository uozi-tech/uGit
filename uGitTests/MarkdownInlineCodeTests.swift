import AppKit
import Testing
@testable import uGit

/// 行内代码的浅底：自己按每行字形画，折行时不拉到行尾、不压到前后的字。
@Suite("Markdown：行内代码浅底")
@MainActor
struct MarkdownInlineCodeTests {
    private func layout(_ source: String, width: CGFloat) -> MarkdownNSTextView {
        let view = MarkdownNSTextView()
        view.apply(.init(source: source, style: .paragraph(dimmed: false), linkColor: .linkColor))
        view.frame = NSRect(x: 0, y: 0, width: width, height: 400)
        view.textContainer?.size = NSSize(width: width, height: .greatestFiniteMagnitude)
        if let container = view.textContainer { view.layoutManager?.ensureLayout(for: container) }
        return view
    }

    /// 某段字符的字形矩形（视图坐标）：左是首字形的起点，右是末字形的起点 + 它自己的步进宽度
    /// （不含留给行内代码的 `.kern`——`boundingRect` 会把 kern 算进去）。只用于同一行内的一段字。
    private func glyphRect(_ view: MarkdownNSTextView, _ text: String) throws -> NSRect {
        let range = (view.string as NSString).range(of: text)
        #expect(range.location != NSNotFound)
        let layoutManager = try #require(view.layoutManager)
        let container = try #require(view.textContainer)
        let storage = try #require(view.textStorage)
        let glyphs = layoutManager.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
        let first = glyphs.location, last = NSMaxRange(glyphs) - 1
        let fragment = layoutManager.lineFragmentRect(forGlyphAt: first, effectiveRange: nil)
        let font = try #require(storage.attribute(.font, at: NSMaxRange(range) - 1, effectiveRange: nil) as? NSFont)
        let advance = font.advancement(forCGGlyph: layoutManager.cgGlyph(at: last)).width
        let bounds = layoutManager.boundingRect(forGlyphRange: glyphs, in: container)
        let minX = fragment.minX + layoutManager.location(forGlyphAt: first).x
        let maxX = fragment.minX + layoutManager.location(forGlyphAt: last).x + advance
        return NSRect(x: minX, y: bounds.minY, width: maxX - minX, height: bounds.height)
            .offsetBy(dx: view.textContainerOrigin.x, dy: view.textContainerOrigin.y)
    }

    @Test("一行内：一块底，盖住代码字形；前后的字留在底外面")
    func singleLine() throws {
        let view = layout("saved as a `conf.d/x.conf` file", width: 600)
        let rects = view.codeBackgroundRects()
        #expect(rects.count == 1)
        let code = try glyphRect(view, "conf.d/x.conf")
        #expect(rects[0].insetBy(dx: -0.5, dy: -0.5).contains(code.insetBy(dx: 0, dy: 2)))
        #expect(rects[0].minX <= code.minX - MarkdownNSTextView.codeHorizontalPadding + 0.5, "左边有内边距")
        #expect(rects[0].maxX >= code.maxX + MarkdownNSTextView.codeHorizontalPadding - 0.5, "右边有内边距")
        #expect(rects[0].minX >= (try glyphRect(view, "a ")).minX + 6, "不压到前面的 a")
        #expect(rects[0].maxX <= (try glyphRect(view, "file")).minX, "不压到后面的 file")
    }

    @Test("代码紧挨着中文（没有空格）：内边距是真实的排版空间，底和前后的字之间还留出间隔")
    func adjacentCJK() throws {
        let view = layout("当前`Upstream分组`菜单下", width: 600)
        let rects = view.codeBackgroundRects()
        #expect(rects.count == 1)
        let before = try glyphRect(view, "当前")
        let after = try glyphRect(view, "菜单")
        #expect(rects[0].minX >= before.maxX + MarkdownNSTextView.codeOuterGap - 0.5, "\(rects[0]) vs 前 \(before)")
        #expect(rects[0].maxX <= after.minX - MarkdownNSTextView.codeOuterGap + 0.5, "\(rects[0]) vs 后 \(after)")
        let code = try glyphRect(view, "Upstream分组")
        #expect(rects[0].minX < code.minX && rects[0].maxX > code.maxX, "代码字形在底里")
    }

    @Test("折行：每行一块，第一行不拉到行尾，第二行不盖住后面的字")
    func wrapped() throws {
        let source = "later changes are saved as a `conf.d/ upstream-<name>.conf` file, and that file only replicates"
        let width: CGFloat = 260
        let view = layout(source, width: width)
        let rects = view.codeBackgroundRects()
        #expect(rects.count == 2, "\(rects)")
        guard rects.count == 2 else { return }
        let firstLineCode = try glyphRect(view, "conf.d/")
        #expect(rects[0].maxX <= firstLineCode.maxX + MarkdownNSTextView.codeHorizontalPadding + 1,
                "第一行的底只到代码末尾：\(rects[0]) vs \(firstLineCode)")
        let after = try glyphRect(view, "file,")
        #expect(rects[1].maxX <= after.minX + 0.5, "第二行的底不盖住后面的 file：\(rects[1]) vs \(after)")
        #expect(rects[1].minX >= 0, "续行的底不伸出行首")
        #expect(rects[1].minY > rects[0].maxY - 1, "两行上下分开")
    }
}
