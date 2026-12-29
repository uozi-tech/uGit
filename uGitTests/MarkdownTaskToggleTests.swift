import Foundation
import Testing
@testable import uGit

/// PR 正文里的任务勾选框：按「第 n 个任务项」在原文里翻转 `[ ]` ↔ `[x]`。纯函数。
@Suite("Markdown 任务勾选")
@MainActor
struct MarkdownTaskToggleTests {
    @Test("解析器给任务项按原文先后编号并记下行号；引用里的算，围栏代码里的不算")
    func taskPositions() {
        let markdown = """
        - [ ] first
        ```
        - [ ] in code
        ```
        > - [x] quoted
        - plain
          - [X] nested
        """
        let document = MarkdownDocument(markdown)
        #expect(document.tasks == [
            .init(line: 0, done: false, text: "first"),
            .init(line: 4, done: true, text: "quoted"),
            .init(line: 6, done: true, text: "nested"),
        ])
        guard case .quote(let inner) = document.blocks[2], case .list(let quoted) = inner.first else {
            Issue.record("引用块没解析出来")
            return
        }
        #expect(quoted.first?.taskIndex == 1)
    }

    @Test("翻转：未勾变勾、勾（大小写 X）变未勾，其余字节原样")
    func toggles() {
        let markdown = "Intro\n\n- [ ] a\n* [x] b\n+ [X] c\n"
        #expect(MarkdownTaskToggle.toggling(markdown, taskIndex: 0) == "Intro\n\n- [x] a\n* [x] b\n+ [X] c\n")
        #expect(MarkdownTaskToggle.toggling(markdown, taskIndex: 1) == "Intro\n\n- [ ] a\n* [ ] b\n+ [X] c\n")
        #expect(MarkdownTaskToggle.toggling(markdown, taskIndex: 2) == "Intro\n\n- [ ] a\n* [x] b\n+ [ ] c\n")
        #expect(MarkdownTaskToggle.toggling(markdown, taskIndex: 3) == nil, "越界")
        #expect(MarkdownTaskToggle.toggling("no tasks", taskIndex: 0) == nil)
    }

    @Test("跳过围栏代码里的；引用、缩进、CRLF / CR 换行都对得上原文的行")
    func positionsInSource() {
        let fenced = "```\n- [ ] not a task\n```\n- [ ] real\n"
        #expect(MarkdownTaskToggle.toggling(fenced, taskIndex: 0) == "```\n- [ ] not a task\n```\n- [x] real\n")

        let quoted = "> note\n>  - [ ] inside quote\n\n  - [ ] after"
        #expect(MarkdownTaskToggle.toggling(quoted, taskIndex: 0) == "> note\n>  - [x] inside quote\n\n  - [ ] after")
        #expect(MarkdownTaskToggle.toggling(quoted, taskIndex: 1) == "> note\n>  - [ ] inside quote\n\n  - [x] after")

        let crlf = "Title\r\n\r\n- [ ] one\r\n- [ ] two\r\n"
        #expect(MarkdownTaskToggle.toggling(crlf, taskIndex: 1) == "Title\r\n\r\n- [ ] one\r\n- [x] two\r\n")
        let cr = "a\r- [x] one\r- [ ] two"
        #expect(MarkdownTaskToggle.toggling(cr, taskIndex: 0) == "a\r- [ ] one\r- [ ] two")

        let tab = "-\t[ ] tabbed"
        #expect(MarkdownTaskToggle.toggling(tab, taskIndex: 0) == "-\t[x] tabbed")

        let commented = "<!-- - [ ] template hint -->\n- [ ] real"
        #expect(MarkdownTaskToggle.toggling(commented, taskIndex: 0) == "<!-- - [ ] template hint -->\n- [x] real",
                "HTML 注释里的提示不是任务项")
    }

    @Test("在最新正文里翻转同一项：上面多了内容照样对上；任务数或该项文字 / 状态变了就放弃")
    func latestBody() {
        let seen = "- [ ] lint\n- [ ] test"
        let movedDown = "New intro paragraph.\n\n- [ ] lint\n- [ ] test"
        #expect(MarkdownTaskToggle.toggling(latest: movedDown, seen: seen, taskIndex: 1)
            == "New intro paragraph.\n\n- [ ] lint\n- [x] test")
        #expect(MarkdownTaskToggle.toggling(latest: seen, seen: seen, taskIndex: 0) == "- [x] lint\n- [ ] test")

        #expect(MarkdownTaskToggle.toggling(latest: "- [ ] lint\n- [ ] test\n- [ ] docs", seen: seen, taskIndex: 1) == nil, "多了一项")
        #expect(MarkdownTaskToggle.toggling(latest: "- [ ] lint\n- [ ] e2e", seen: seen, taskIndex: 1) == nil, "这一项的文字变了")
        #expect(MarkdownTaskToggle.toggling(latest: "- [ ] lint\n- [x] test", seen: seen, taskIndex: 1) == nil, "别人已经勾上了")
        #expect(MarkdownTaskToggle.toggling(latest: seen, seen: seen, taskIndex: 5) == nil)
    }
}
