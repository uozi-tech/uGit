import AppKit
import Foundation
import GitKit
import Testing
@testable import uGit

/// 行内逐词高亮（P2）：配对规则（同 Desktop：一段连续增删里删除数 = 新增数才配）、词级区间（前后缀 + 受限
/// LCS，CJK / emoji / 代理对 / 制表符）、缓存的惰性（只为问到的行算）。
@Suite("diff 行内逐词高亮")
struct DiffInlineChangesTests {
    private func lines(_ spec: [(GitDiffLine.Kind, String)]) -> [GitDiffLine] {
        spec.map { GitDiffLine(kind: $0.0, text: $0.1, oldLineNumber: nil, newLineNumber: nil) }
    }

    /// 区间对应的子串（UTF-16）。
    private func pieces(_ text: String, _ ranges: [NSRange]) -> [String] {
        let string = text as NSString
        return ranges.map { string.substring(with: $0) }
    }

    private func changes(_ old: String, _ new: String) -> (old: [String], new: [String]) {
        let result = DiffInlineChanges.ranges(old: old, new: new)
        return (pieces(old, result.old), pieces(new, result.new))
    }

    // MARK: 配对

    @Test("配对：删除数 = 新增数时按序配；数目不等不配；上下文切段；先增后删也算一段")
    func pairing() {
        #expect(DiffInlineChanges.partners(in: lines([(.removed, "a"), (.removed, "b"), (.added, "c"), (.added, "d")])) == [2, 3, 0, 1])
        #expect(DiffInlineChanges.partners(in: lines([(.removed, "a"), (.added, "b"), (.added, "c")])) == [-1, -1, -1])
        #expect(DiffInlineChanges.partners(in: lines([(.context, "x"), (.added, "a"), (.removed, "b"), (.context, "y")])) == [-1, 2, 1, -1])
        #expect(DiffInlineChanges.partners(in: lines([(.removed, "a"), (.context, "x"), (.added, "b")])) == [-1, -1, -1])
        #expect(DiffInlineChanges.partners(in: lines([(.removed, "a"), (.added, "b"), (.context, "x"), (.removed, "c"), (.added, "d")]))
                == [1, 0, -1, 4, 3])
    }

    @Test("配对：超大 hunk 不配")
    func pairingCap() {
        let count = DiffInlineChanges.maxHunkLines / 2 + 1
        let big = lines(Array(repeating: (.removed, "a"), count: count) + Array(repeating: (.added, "b"), count: count))
        #expect(DiffInlineChanges.partners(in: big).allSatisfy { $0 == -1 })
    }

    // MARK: 区间

    @Test("词级：只标改了的词；相同 / 完全不同不标")
    func words() {
        #expect(changes("let a = 1", "let a = 2") == (["1"], ["2"]))
        #expect(changes("foo(bar, baz)", "foo(qux, baz)") == (["bar"], ["qux"]))
        #expect(changes("value = compute(x)", "result = compute(x, y)") == (["value"], ["result", ", y"]))
        #expect(changes("same", "same") == ([], []))
        #expect(changes("foo", "bar") == ([], []))
        // 纯插入：旧侧不标。
        #expect(changes("a b", "a x b") == ([], ["x "]))
        // 两个改动之间只隔空白：并成一段。
        #expect(changes("call(alpha beta)", "call(gamma delta)") == (["alpha beta"], ["gamma delta"]))
        // 行尾空白的变化也标出来。
        #expect(changes("x = 1  ", "x = 1") == (["  "], []))
    }

    @Test("CJK、emoji（含肤色 / ZWJ / 国旗）、代理对：不从字形中间断开")
    func unicode() {
        #expect(changes("你好世界", "你好地球") == (["世界"], ["地球"]))
        #expect(changes("ok 👍", "ok 👎") == (["👍"], ["👎"]))
        #expect(changes("ok 👍🏻 done", "ok 👍🏽 done") == (["👍🏻"], ["👍🏽"]))
        #expect(changes("a 👨‍👩‍👧 b", "a 👨‍👩‍👦 b") == (["👨‍👩‍👧"], ["👨‍👩‍👦"]))
        #expect(changes("flag 🇨🇳🇯🇵", "flag 🇨🇳🇺🇸") == (["🇯🇵"], ["🇺🇸"]))
        #expect(changes("x 𠮷 y", "x 𠀀 y") == (["𠮷"], ["𠀀"]))
        // 偏移是 UTF-16：emoji 占两个单元。
        let result = DiffInlineChanges.ranges(old: "😀 a", new: "😀 b")
        #expect(result.old == [NSRange(location: 3, length: 1)])
        #expect(result.new == [NSRange(location: 3, length: 1)])
        // 带重音的拉丁字母连成词。
        #expect(changes("café ok", "cafés ok") == (["café"], ["cafés"]))
    }

    @Test("制表符按设置展开后再算：区间直接是显示文本里的偏移")
    func tabs() {
        let old4 = DiffLayout.displayText("\tlet a = 1", tabWidth: 4)
        let new4 = DiffLayout.displayText("\tlet a = 2", tabWidth: 4)
        #expect(DiffInlineChanges.ranges(old: old4, new: new4).new == [NSRange(location: 12, length: 1)])
        let new8 = DiffLayout.displayText("\tlet a = 2", tabWidth: 8)
        let old8 = DiffLayout.displayText("\tlet a = 1", tabWidth: 8)
        #expect(DiffInlineChanges.ranges(old: old8, new: new8).new == [NSRange(location: 16, length: 1)])
    }

    @Test("中段太大超过 LCS 规模：整段中段算改动")
    func lcsCap() {
        let words = (0..<300).map { "w\($0)" }
        let old = "start " + words.joined(separator: " ") + " end"
        let new = "start " + words.reversed().joined(separator: " ") + " end"
        let result = DiffInlineChanges.ranges(old: old, new: new)
        #expect(result.old.count == 1)
        #expect(result.new.count == 1)
    }

    // MARK: 缓存

    private static func layout(hunks: Int, longLine: Bool = false) throws -> DiffLayout {
        var text = "diff --git a/a.txt b/a.txt\n--- a/a.txt\n+++ b/a.txt\n"
        for hunk in 0..<hunks {
            text += "@@ -\(hunk * 10 + 1),2 +\(hunk * 10 + 1),2 @@\n"
            text += " ctx \(hunk)\n"
            let tail = longLine && hunk == 0 ? String(repeating: "x", count: DiffInlineChanges.maxLineUTF16) : ""
            text += "-let value = \(hunk)\(tail)\n"
            text += "+let value = \(hunk + 1)\(tail)\n"
        }
        return DiffLayout(file: try #require(try GitDiffParser.parse(text).first))
    }

    @Test("惰性：只为问到的行配对、算区间；配对的另一行顺带缓存")
    @MainActor
    func lazyCache() throws {
        let layout = try Self.layout(hunks: 50)
        let inline = DiffInlineHighlights(layoutID: layout.id)
        // 第 3 个 hunk：头、上下文、删除、新增。
        let removed = layout.hunkHeaderRows[3] + 2
        #expect(layout.rows[removed].kind == .removed)
        #expect(inline.ranges(forRow: removed, in: layout) == [NSRange(location: 12, length: 1)])
        #expect(inline.pairedHunks == 1)
        #expect(inline.computedPairs == 1)
        #expect(inline.ranges(forRow: removed + 1, in: layout) == [NSRange(location: 12, length: 1)])
        #expect(inline.computedPairs == 1)
        // 上下文行、hunk 头不算。
        #expect(inline.ranges(forRow: removed - 1, in: layout).isEmpty)
        #expect(inline.ranges(forRow: layout.hunkHeaderRows[3], in: layout).isEmpty)
        #expect(inline.pairedHunks == 1)
    }

    @Test("超长行不算")
    @MainActor
    func longLines() throws {
        let layout = try Self.layout(hunks: 2, longLine: true)
        let inline = DiffInlineHighlights(layoutID: layout.id)
        #expect(inline.ranges(forRow: layout.hunkHeaderRows[0] + 2, in: layout).isEmpty)
        #expect(inline.computedPairs == 0)
        #expect(!inline.ranges(forRow: layout.hunkHeaderRows[1] + 2, in: layout).isEmpty)
    }

    /// 绘制层对 ASCII 前缀直接用「列数 × 字宽」算逐词高亮的横向位置（省掉 CoreText 的排版查询），这里钉住它与
    /// `CTLine` 的实际偏移一致（等宽字体、语法高亮的着色不影响字宽）。
    @Test("ASCII 前缀的偏移 = 列数 × 字宽，与 CoreText 一致")
    @MainActor
    func asciiOffsets() {
        let view = DiffDocumentView(frame: .zero)
        let text = "  resolved \"https://registry.yarnpkg.com/pkg-1.tgz\" // {x: 1}"
        let plain = DiffDocumentView.makeLine(text, font: DiffPalette.font)
        let palette = DiffPalette.Resolved(appearance: NSAppearance(named: .aqua)!, accent: .resolve())
        let colored = DiffDocumentView.makeHighlightedLine(text, language: .javascript, palette: palette)
        for index in [0, 1, 7, 12, 30, text.utf16.count] {
            #expect(abs(CTLineGetOffsetForStringIndex(plain, index, nil) - CGFloat(index) * view.charWidth) < 0.01)
            #expect(abs(CTLineGetOffsetForStringIndex(colored, index, nil) - CGFloat(index) * view.charWidth) < 0.01)
        }
    }
}
