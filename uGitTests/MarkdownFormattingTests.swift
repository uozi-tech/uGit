import Foundation
import Testing
@testable import uGit

/// 评论框工具条：加粗 / 代码 / 链接 / 列表等按钮对原文和选区的改动。纯函数。
@Suite("Markdown 工具条格式化")
struct MarkdownFormattingTests {
    private func apply(_ action: MarkdownFormatting.Action, _ text: String, _ selection: Range<Int>) -> MarkdownFormatting.Edit {
        MarkdownFormatting.apply(action, to: text, selection: selection)
    }

    @Test("加粗包住选区，选区跟着里面的文字；再点一次去掉")
    func boldToggles() {
        let once = apply(.bold, "say hi now", 4..<6)
        #expect(once == .init(text: "say **hi** now", selection: 6..<8))
        let twice = apply(.bold, once.text, once.selection)
        #expect(twice == .init(text: "say hi now", selection: 4..<6))
    }

    @Test("没选东西时插入一对标记，光标放中间")
    func emptySelectionInsertsPair() {
        #expect(apply(.italic, "ab", 1..<1) == .init(text: "a__b", selection: 2..<2))
        #expect(apply(.code, "", 0..<0) == .init(text: "``", selection: 1..<1))
    }

    @Test("代码：单行是行内代码，跨行是围栏代码块（不在行首先换行）")
    func codeFence() {
        #expect(apply(.code, "run make", 4..<8) == .init(text: "run `make`", selection: 5..<9))
        let fenced = apply(.code, "x a\nb", 2..<5)
        #expect(fenced.text == "x \n```\na\nb\n```")
        #expect(fenced.selection == 7..<10)
    }

    @Test("链接：选中文字进方括号、选中 url；没选东西光标进方括号")
    func link() {
        #expect(apply(.link, "see docs", 4..<8) == .init(text: "see [docs](url)", selection: 11..<14))
        #expect(apply(.link, "x", 1..<1) == .init(text: "x[](url)", selection: 2..<2))
    }

    @Test("行首样式作用于选区涉及的每一行，全有前缀时去掉")
    func linePrefixes() {
        let text = "one\ntwo\nthree"
        let bullets = apply(.bulletList, text, 1..<5)
        #expect(bullets.text == "- one\n- two\nthree")
        #expect(bullets.selection == 3..<9)
        let undone = apply(.bulletList, bullets.text, bullets.selection)
        #expect(undone.text == text)

        #expect(apply(.orderedList, "a\nb", 0..<3).text == "1. a\n2. b")
        #expect(apply(.taskList, "todo", 4..<4) == .init(text: "- [ ] todo", selection: 10..<10))
        #expect(apply(.heading, "x\ntitle", 3..<3) == .init(text: "x\n### title", selection: 7..<7))
        #expect(apply(.quote, "", 0..<0) == .init(text: "> ", selection: 2..<2))
    }

    @Test("选区停在下一行行首时那一行不算；越界选区先夹进文本")
    func edges() {
        #expect(apply(.quote, "a\nb", 0..<2).text == "> a\nb")
        #expect(apply(.bold, "hi", 1..<99) == .init(text: "h**i**", selection: 3..<4))
    }

    @Test("非 ASCII 文字按 UTF-16 偏移")
    func utf16Offsets() {
        let text = "看 😀 好"
        // 「😀」占两个 UTF-16 单元：2..<4
        #expect(apply(.bold, text, 2..<4) == .init(text: "看 **😀** 好", selection: 4..<6))
    }
}
