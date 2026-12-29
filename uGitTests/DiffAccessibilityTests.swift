import AppKit
import Foundation
import GitKit
import Testing
@testable import uGit

/// diff 正文交给 VoiceOver 的文本区：全文、按行换算、选中的行。
@Suite("diff 正文的无障碍文本")
struct DiffAccessibilityTests {
    private static let sample = """
    diff --git a/a.txt b/a.txt
    index 1111111..2222222 100644
    --- a/a.txt
    +++ b/a.txt
    @@ -1,3 +1,3 @@ section
     keep
    -old
    +新的
     tail

    """

    @Test("每行一行字，增删带前缀；行偏移按 UTF-16 算，换行符算在本行")
    func linesAndRanges() throws {
        let layout = DiffLayout(file: try #require(try GitDiffParser.parse(Self.sample).first))
        let text = DiffAccessibilityText(layout: layout) { _ in "gap" }
        #expect(text.lines == ["@@ -1,3 +1,3 @@ section", " keep", "-old", "+新的", " tail"])
        #expect(text.string == text.lines.joined(separator: "\n"))
        #expect(text.length == text.string.utf16.count)
        #expect(text.range(forLine: 1) == NSRange(location: 24, length: 6))
        #expect(text.range(forLine: 4) == NSRange(location: 39, length: 5), "最后一行没有换行符")
        #expect(text.range(forLine: 5) == nil)
        #expect(text.line(forIndex: 0) == 0)
        #expect(text.line(forIndex: 23) == 0, "行尾换行符属于本行")
        #expect(text.line(forIndex: 24) == 1)
        #expect(text.line(forIndex: 10_000) == 4)
        #expect(text.substring(in: NSRange(location: 35, length: 3)) == "+新的")
        #expect(text.substring(in: NSRange(location: NSNotFound, length: 3)) == "")
        #expect(text.substring(in: NSRange(location: 40, length: 100)) == "tail")
        #expect(text.range(forLines: 2, through: 3) == NSRange(location: 30, length: 9))
    }

    @Test("没有行：长度 0，换算都安全")
    func empty() {
        let text = DiffAccessibilityText(lines: [])
        #expect(text.length == 0)
        #expect(text.line(forIndex: 3) == nil)
        #expect(text.range(forLines: 0, through: 2) == nil)
        #expect(text.substring(in: NSRange(location: 0, length: 5)) == "")
    }

    @Test("自绘视图是只读文本区：读得到文件名、全文与选中的行")
    @MainActor
    func documentView() throws {
        let view = DiffDocumentView(frame: NSRect(x: 0, y: 0, width: 600, height: 400))
        #expect(!view.isAccessibilityElement(), "没有文档时不报")
        let layout = DiffLayout(file: try #require(try GitDiffParser.parse(Self.sample).first))
        view.setLayout(layout)
        #expect(view.isAccessibilityElement())
        #expect(view.accessibilityRole() == .textArea)
        #expect(view.accessibilityLabel()?.contains("a.txt") == true)
        #expect((view.accessibilityValue() as? String)?.contains("+新的") == true)
        #expect(view.accessibilityNumberOfCharacters() == (view.accessibilityValue() as? String)?.utf16.count)
        view.moveCursor(by: 4)  // 从头往下第 4 行（下标 3）：「+新的」
        #expect(view.accessibilitySelectedText() == "+新的\n")
        #expect(view.accessibilityInsertionPointLineNumber() == 3)
        #expect(view.accessibilitySelectedTextRange() == NSRange(location: 35, length: 4))
    }
}
