import Foundation
import Testing
@testable import uGit

/// 提交审阅面板的 diff 预览：大 diff 只显示前面一段（整段塞进一个 `Text` 会卡住主线程），提交照样用完整 diff。
@Suite("提交审阅：diff 预览截断")
@MainActor
struct ReviewDiffPreviewTests {
    private typealias Request = ReviewCenter.Request

    @Test("没超上限：原样显示，不报省略")
    func underLimits() {
        let diff = "a\nb\nc\n"
        #expect(Request.preview(of: diff, maxLines: 3) == (diff, 0))
        #expect(Request.preview(of: "a\nb", maxLines: 2) == ("a\nb", 0))
        #expect(Request.preview(of: "", maxLines: 2) == ("", 0))
    }

    @Test("超过行数：按整行截，剩下的行数含最后没有换行符的那行")
    func lineLimit() {
        #expect(Request.preview(of: "a\nb\nc\nd\n", maxLines: 2) == ("a\nb\n", 2))
        #expect(Request.preview(of: "a\nb\nc", maxLines: 2) == ("a\nb\n", 1))
    }

    @Test("超过字节数：不截半行（多字节字符也不切开）")
    func byteLimit() {
        let diff = "第一行\n第二行\n第三行\n"   // 每行 10 字节
        #expect(Request.preview(of: diff, maxLines: 100, maxBytes: 25) == ("第一行\n第二行\n", 1))
        #expect(Request.preview(of: "abc\ndefgh", maxLines: 100, maxBytes: 6) == ("abc\n", 1))
    }

    @Test("请求建好时就算好预览，完整 diff 原样保留给提交")
    func requestKeepsFullDiff() {
        let diff = (0..<3000).map { "+line \($0)" }.joined(separator: "\n") + "\n"
        let request = Request(id: UUID(), repositoryPath: "/r", repositoryTitle: "r", summary: "s", description: "", paths: [],
                              diff: diff, createdAt: Date())
        #expect(request.diff == diff)
        #expect(request.omittedDiffLines == 1000)
        #expect(request.diffPreview.hasSuffix("+line 1999\n"))
    }
}
