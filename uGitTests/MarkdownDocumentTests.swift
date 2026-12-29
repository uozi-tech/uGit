import Foundation
import Testing
@testable import uGit

/// Markdown 块级切分（PR 正文 / 评论）：纯函数，不挂界面。
@Suite("Markdown 块级解析")
@MainActor
struct MarkdownDocumentTests {
    private typealias Block = MarkdownDocument.Block
    private typealias Item = MarkdownDocument.ListItem

    @Test("标题、段落、无序 / 有序 / 任务列表：标记去掉，结构留下")
    func headingsParagraphsLists() {
        let document = MarkdownDocument("""
        ## Summary

        Fixes the `foo` crash.
        Second line of the same paragraph.

        - first
        - second
          continued
        * [ ] todo
        - [x] done

        1. one
        2) two

        ### Test plan ###
        """)
        #expect(document.blocks == [
            .heading(level: 2, text: "Summary"),
            .paragraph("Fixes the `foo` crash.\nSecond line of the same paragraph."),
            .list([
                Item(marker: .bullet, level: 0, text: "first"),
                Item(marker: .bullet, level: 0, text: "second\ncontinued"),
                Item(marker: .task(done: false), level: 0, text: "todo", taskIndex: 0),
                Item(marker: .task(done: true), level: 0, text: "done", taskIndex: 1),
                Item(marker: .ordered(1), level: 0, text: "one"),
                Item(marker: .ordered(2), level: 0, text: "two"),
            ]),
            .heading(level: 3, text: "Test plan"),
        ])
    }

    @Test("不是标题 / 列表的写法按正文留着：#123、C#、-1、2024. 开头的句子")
    func notMarkers() {
        #expect(MarkdownDocument("#123 fixes it").blocks == [.paragraph("#123 fixes it")])
        #expect(MarkdownDocument("# Learn C#").blocks == [.heading(level: 1, text: "Learn C#")])
        #expect(MarkdownDocument("-1 is the default").blocks == [.paragraph("-1 is the default")])
        #expect(MarkdownDocument("Released in\n2024. Big year.").blocks == [.paragraph("Released in\n2024. Big year.")])
        #expect(MarkdownDocument("Intro\n- a\n- b").blocks == [
            .paragraph("Intro"),
            .list([Item(marker: .bullet, level: 0, text: "a"), Item(marker: .bullet, level: 0, text: "b")]),
        ])
        #expect(MarkdownDocument("").isEmpty)
        #expect(MarkdownDocument("  \n\n ").isEmpty)
    }

    @Test("嵌套列表按缩进分层；项之间的空行不拆列表；回到浅缩进退层")
    func nestedLists() {
        let document = MarkdownDocument("""
        - a
          - a1
            - a1x
          - a2

        - b
        """)
        #expect(document.blocks == [.list([
            Item(marker: .bullet, level: 0, text: "a"),
            Item(marker: .bullet, level: 1, text: "a1"),
            Item(marker: .bullet, level: 2, text: "a1x"),
            Item(marker: .bullet, level: 1, text: "a2"),
            Item(marker: .bullet, level: 0, text: "b"),
        ])])
        #expect(MarkdownDocument("- a\n\nafter").blocks == [
            .list([Item(marker: .bullet, level: 0, text: "a")]),
            .paragraph("after"),
        ])
    }

    @Test("围栏代码原样保留（里面的 # 和 - 不解释），语言取第一个词；没闭合收到文末；波浪线围栏")
    func fencedCode() {
        let document = MarkdownDocument("""
        Run:

        ```swift title
        # not a heading
        - not a list
          indented
        ```
        after
        """)
        #expect(document.blocks == [
            .paragraph("Run:"),
            .code(language: "swift", text: "# not a heading\n- not a list\n  indented"),
            .paragraph("after"),
        ])
        #expect(MarkdownDocument("~~~\nx\n~~~").blocks == [.code(language: nil, text: "x")])
        #expect(MarkdownDocument("```\nopen\nended").blocks == [.code(language: nil, text: "open\nended")])
        // 行内的三个反引号不是围栏。
        #expect(MarkdownDocument("use ```x``` here").blocks == [.paragraph("use ```x``` here")])
        // 列表项里缩进的围栏：正文去掉同样的缩进。
        #expect(MarkdownDocument("- step\n  ```sh\n  make build\n  ```").blocks == [
            .list([Item(marker: .bullet, level: 0, text: "step")]),
            .code(language: "sh", text: "make build"),
        ])
    }

    @Test("引用（可嵌套块）、分隔线、Setext 标题")
    func quotesRulesSetext() {
        #expect(MarkdownDocument("> quoted\n> - item\n\nplain").blocks == [
            .quote([.paragraph("quoted"), .list([Item(marker: .bullet, level: 0, text: "item")])]),
            .paragraph("plain"),
        ])
        #expect(MarkdownDocument("a\n\n---\n\nb\n\n* * *").blocks == [.paragraph("a"), .rule, .paragraph("b"), .rule])
        #expect(MarkdownDocument("Title\n=====\n\nSub\n---").blocks == [
            .heading(level: 1, text: "Title"),
            .heading(level: 2, text: "Sub"),
        ])
    }

    @Test("表格：表头 + 分隔行；行宽补齐到表头列数；转义的 | 留在单元格里")
    func tables() {
        let document = MarkdownDocument("""
        | 平台 | 结果 |
        | :-- | --: |
        | macOS | 通过 |
        | Linux |
        a \\| b | c | 多出来
        end
        """)
        #expect(document.blocks == [
            .table(header: ["平台", "结果"], rows: [["macOS", "通过"], ["Linux", ""], ["a | b", "c"]]),
            .paragraph("end"),
        ])
        // 没有分隔行就只是带竖线的段落。
        #expect(MarkdownDocument("a | b\nc | d").blocks == [.paragraph("a | b\nc | d")])
    }

    @Test("HTML 注释（PR 模板的提示）去掉，可以跨行；代码块里的注释不动；\\r\\n 换行")
    func commentsAndLineEndings() {
        let document = MarkdownDocument("## What\r\n<!-- describe\r\nyour change -->\r\nReal text <!-- inline --> here\r\n```\r\n<!-- kept -->\r\n```")
        #expect(document.blocks == [
            .heading(level: 2, text: "What"),
            .paragraph("Real text  here"),
            .code(language: nil, text: "<!-- kept -->"),
        ])
    }

    @Test("行内 HTML：排版标签去掉或换行，看着像标签的正文（Array<Int>）保留")
    func inlineHTML() {
        #expect(MarkdownInlineHTML.replacement(for: "<br>") == "\n")
        #expect(MarkdownInlineHTML.replacement(for: "<BR />") == "\n")
        #expect(MarkdownInlineHTML.replacement(for: "<details>") == "")
        #expect(MarkdownInlineHTML.replacement(for: "</summary>") == "\n")
        #expect(MarkdownInlineHTML.replacement(for: #"<img src="a.png" width="200">"#) == "")
        #expect(MarkdownInlineHTML.replacement(for: "<!-- note -->") == "")
        #expect(MarkdownInlineHTML.replacement(for: "<Int>") == nil)
        #expect(MarkdownInlineHTML.replacement(for: "<T>") == nil)
    }

    @Test("行内语法交给 AttributedString：标记不出现在文字里，行内代码、链接、裸网址带上属性")
    func inlineAttributes() {
        #expect(MarkdownInline.plainText("Uses `foo` and **bold** _it_ ~~old~~") == "Uses foo and bold it old")
        #expect(MarkdownInline.plainText("a<br>b <details>c</details> Array<Int>") == "a\nb c Array<Int>")
        #expect(MarkdownInline.plainText("line one\nline two") == "line one\nline two")

        let text = MarkdownInline.attributed("see [docs](https://example.com/d), https://example.com/x and `code` ![shot](https://example.com/s.png)", codeSize: 12)
        var links: [String: URL] = [:]
        var codeRuns: [String] = []
        for run in text.runs {
            let piece = String(text[run.range].characters)
            if let link = run.link { links[piece] = link }
            if run.inlinePresentationIntent?.contains(.code) == true { codeRuns.append(piece) }
        }
        #expect(links["docs"]?.absoluteString == "https://example.com/d")
        #expect(links["https://example.com/x"]?.absoluteString == "https://example.com/x")
        #expect(links["shot"]?.absoluteString == "https://example.com/s.png", "图片变成指向图片地址的链接")
        #expect(codeRuns == ["code"])
    }
}
