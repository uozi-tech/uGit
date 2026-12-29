import AppKit
import Foundation
import GitKit
import Testing
@testable import uGit

/// diff 的 hunk 跳转、查找、语法高亮（M6 / U35）的纯函数，以及语法色在 diff 各种行底上的对比度守卫。
@Suite("diff 跳转、查找与语法高亮")
struct DiffNavigationTests {
    private static func layout(_ text: String = DiffSplitLayoutTests.diff) throws -> DiffLayout {
        DiffLayout(file: try #require(try GitDiffParser.parse(text).first))
    }

    @Test("下一个 / 上一个 hunk：从任意行出发，到头返回 nil；没有当前行时取第一个 / 最后一个")
    func hunkJumps() throws {
        let layout = try Self.layout()  // 头在 0、11
        #expect(layout.nextHunkHeader(after: nil) == 0)
        #expect(layout.nextHunkHeader(after: 0) == 11)
        #expect(layout.nextHunkHeader(after: 5) == 11)
        #expect(layout.nextHunkHeader(after: 11) == nil)
        #expect(layout.previousHunkHeader(before: nil) == 11)
        #expect(layout.previousHunkHeader(before: 13) == 11)
        #expect(layout.previousHunkHeader(before: 11) == 0)
        #expect(layout.previousHunkHeader(before: 5) == 0)
        #expect(layout.previousHunkHeader(before: 0) == nil)
    }

    @Test("查找：不分大小写、一行多处、区间按显示文本（制表符展开后）算；空词没有结果")
    func search() throws {
        let layout = try Self.layout("""
            diff --git a/t b/t
            --- a/t
            +++ b/t
            @@ -1,2 +1,2 @@
            -\tfoo Foo
            +bar FOO
             FOO

            """)
        let (matches, truncated) = DiffFinder.search("foo", in: layout)
        #expect(!truncated)
        #expect(matches == [
            DiffFindMatch(row: 1, range: NSRange(location: 4, length: 3)),  // 制表符展开成 4 个空格
            DiffFindMatch(row: 1, range: NSRange(location: 8, length: 3)),
            DiffFindMatch(row: 2, range: NSRange(location: 4, length: 3)),
            DiffFindMatch(row: 3, range: NSRange(location: 0, length: 3)),
        ])
        #expect(DiffFinder.search("", in: layout).matches.isEmpty)
        #expect(DiffFinder.search("zzz", in: layout).matches.isEmpty)
        // 当前行之后最近的匹配，回绕。
        #expect(DiffFinder.nearest(in: matches, from: 2, forward: true) == 2)
        #expect(DiffFinder.nearest(in: matches, from: 4, forward: true) == 0)
        #expect(DiffFinder.nearest(in: matches, from: 2, forward: false) == 2)
        #expect(DiffFinder.nearest(in: matches, from: 0, forward: false) == 3)
        #expect(DiffFinder.firstMatch(atOrAfter: 2, in: matches) == 2)
        #expect(DiffFinder.firstMatch(atOrAfter: 9, in: matches) == 4)
    }

    @Test("查找有上限：超过就截断并标记")
    func searchCap() throws {
        var text = "diff --git a/t b/t\n--- a/t\n+++ b/t\n@@ -0,0 +1,3000 @@\n"
        for _ in 0..<3000 { text += "+" + String(repeating: "a", count: 10) + "\n" }
        let layout = try Self.layout(text)
        let (matches, truncated) = DiffFinder.search("a", in: layout)
        #expect(truncated)
        #expect(matches.count == DiffFinder.maxMatches)
    }

    @Test("显示文本：制表符展开、截断加省略号、去掉 CRLF 的 \\r")
    func displayText() {
        #expect(DiffLayout.displayText("a\tb\r") == "a   b")
        let long = String(repeating: "x", count: DiffLayout.maxDrawnUTF16 + 10)
        #expect(DiffLayout.displayText(long).utf16.count == DiffLayout.maxDrawnUTF16 + 1)
        #expect(DiffLayout.displayText(long).hasSuffix("…"))
    }

    // MARK: - 语法高亮

    private func kinds(_ text: String, _ language: DiffSyntaxLanguage) -> [String] {
        let units = Array(text.utf16)
        return DiffSyntaxHighlighter.tokens(text, language: language).map { token in
            let piece = String(utf16CodeUnits: Array(units[token.range.location..<(token.range.location + token.range.length)]),
                               count: token.range.length)
            return "\(token.kind):\(piece)"
        }
    }

    @Test("按扩展名选语言")
    func languageDetection() {
        #expect(DiffSyntaxLanguage.forPath("a/b.swift")?.name == "swift")
        #expect(DiffSyntaxLanguage.forPath("x.TSX")?.name == "javascript")
        #expect(DiffSyntaxLanguage.forPath("main.go")?.name == "go")
        #expect(DiffSyntaxLanguage.forPath("s.py")?.name == "python")
        #expect(DiffSyntaxLanguage.forPath("package.json")?.name == "json")
        #expect(DiffSyntaxLanguage.forPath(".github/ci.yml")?.name == "yaml")
        #expect(DiffSyntaxLanguage.forPath("README.md")?.name == "markdown")
        #expect(DiffSyntaxLanguage.forPath("Makefile")?.name == "shell")
        #expect(DiffSyntaxLanguage.forPath("image.png") == nil)
        #expect(DiffSyntaxLanguage.forPath("LICENSE") == nil)
    }

    @Test("Swift / TS / Go / Python：关键字、字符串（带转义）、数字、注释、类型名")
    func codeTokens() {
        #expect(kinds("let x: Int = 42 // done", .swift) == ["keyword:let", "type:Int", "number:42", "comment:// done"])
        #expect(kinds(#"print("a \"b\" c")"#, .swift) == [#"string:"a \"b\" c""#])
        #expect(kinds("const s = `t` + 'u' /* c */ + 0x1F", .javascript)
                == ["keyword:const", "string:`t`", "string:'u'", "comment:/* c */", "number:0x1F"])
        #expect(kinds("func main() { return nil }", .go) == ["keyword:func", "keyword:return", "keyword:nil"])
        #expect(kinds("def f(self): return None  # x", .python) == ["keyword:def", "keyword:self", "keyword:return", "keyword:None", "comment:# x"])
        // 标识符中间的数字不是数字字面量；未闭合的字符串到行尾。
        #expect(kinds("v2 = \"open", .python) == ["string:\"open"])
    }

    @Test("JSON 键与值、YAML 键 / 注释 / 布尔、Markdown 标题与行内代码")
    func dataTokens() {
        #expect(kinds(#"  "name": "uGit", "n": 3, "ok": true"#, .json)
                == [#"type:"name""#, #"string:"uGit""#, #"type:"n""#, "number:3", #"type:"ok""#, "keyword:true"])
        #expect(kinds("  - name: build # step", .yaml) == ["type:name", "comment:# step"])
        #expect(kinds("enabled: true", .yaml) == ["type:enabled", "keyword:true"])
        #expect(kinds("url: http://a.b/#frag", .yaml) == ["type:url"])
        #expect(kinds("## 标题", .markdown) == ["keyword:## 标题"])
        #expect(kinds("- run `make test` now", .markdown) == ["number:-", "string:`make test`"])
    }

    /// 亮度守卫：语法色在 diff 的普通行 / 新增行 / 删除行底（及其上的行内逐词高亮）上（深浅两种外观，底是 `udWell` 的 `UD.termBg`
    /// 叠上行底色）对比度都不低于 3:1，深色下不发暗、浅色下不发白。
    @Test("语法色对比度：深浅色、各种行底（含逐词高亮）都 ≥ 3:1")
    func syntaxContrast() {
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let base: (CGFloat, CGFloat, CGFloat) = appearance == .darkAqua ? (0, 0, 0) : (1, 1, 1)
            // 行内逐词高亮叠在增删行底色上再一层，也要守住。
            let layers: [[NSColor]] = [[], [DiffPalette.addedBackground], [DiffPalette.removedBackground],
                                       [DiffPalette.addedBackground, DiffPalette.addedInline],
                                       [DiffPalette.removedBackground, DiffPalette.removedInline]]
            for layer in layers {
                let background = layer.reduce(base) { composite(UIProbe.resolve($1, in: appearance), over: $0) }
                for (index, color) in DiffSyntaxPalette.colors.enumerated() {
                    let foreground = UIProbe.resolve(color, in: appearance)
                    let ratio = contrast((foreground.redComponent, foreground.greenComponent, foreground.blueComponent), background)
                    #expect(ratio >= 3, "\(DiffSyntaxKind(rawValue: index)!) 在 \(appearance.rawValue) 下对比度 \(ratio)")
                }
            }
        }
    }

    private func composite(_ color: NSColor, over base: (CGFloat, CGFloat, CGFloat)) -> (CGFloat, CGFloat, CGFloat) {
        let a = color.alphaComponent
        return (color.redComponent * a + base.0 * (1 - a), color.greenComponent * a + base.1 * (1 - a), color.blueComponent * a + base.2 * (1 - a))
    }

    /// WCAG 对比度（sRGB 线性化）。
    private func contrast(_ a: (CGFloat, CGFloat, CGFloat), _ b: (CGFloat, CGFloat, CGFloat)) -> Double {
        func channel(_ value: CGFloat) -> Double {
            let v = Double(value)
            return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
        }
        func luminance(_ c: (CGFloat, CGFloat, CGFloat)) -> Double {
            0.2126 * channel(c.0) + 0.7152 * channel(c.1) + 0.0722 * channel(c.2)
        }
        let (l1, l2) = (luminance(a), luminance(b))
        return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
    }
}
