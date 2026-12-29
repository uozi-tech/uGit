import Foundation
import GitKit
import Testing
@testable import uGit

/// 跨行语法高亮（P2）：块注释、三引号 / 模板 / 原始字符串、Markdown 代码块的行首状态接续；按 hunk 内连续行
/// 推（旧 / 新两侧各推各的）与按整份文件推（行号对应、逐行核对、上限退路）。
@Suite("diff 跨行语法状态")
struct DiffSyntaxStateTests {
    /// 依次扫多行，每行从上一行的行尾状态开始；返回每行的 token（`种类:文本`）。
    private func scan(_ lines: [String], _ language: DiffSyntaxLanguage) -> [[String]] {
        var state = DiffSyntaxState.normal
        return lines.map { line in
            let units = Array(line.utf16)
            return DiffSyntaxHighlighter.tokens(line, language: language, state: &state).map { token in
                let piece = String(utf16CodeUnits: Array(units[token.range.location..<(token.range.location + token.range.length)]),
                                   count: token.range.length)
                return "\(token.kind):\(piece)"
            }
        }
    }

    @Test("块注释跨行：中间行整行是注释，收尾那行注释之后照常扫")
    func blockComment() {
        let tokens = scan(["let a = 1 /* start", "still \"comment\" here", "end */ let b"], .swift)
        #expect(tokens[0] == ["keyword:let", "number:1", "comment:/* start"])
        #expect(tokens[1] == [#"comment:still "comment" here"#])
        #expect(tokens[2] == ["comment:end */", "keyword:let"])
        #expect(DiffSyntaxStates.lineStartStates(["a /* x", "b", "c */", "d"], language: .cFamily)
                == [.normal, .blockComment, .blockComment, .normal])
    }

    @Test("多行字符串：Swift / Python 三引号、JS 模板字符串、Go 原始字符串（没有转义）")
    func multiLineStrings() {
        let swift = scan(["let s = \"\"\"", "hello // not a comment", "\"\"\" + x"], .swift)
        #expect(swift[0] == ["keyword:let", "string:\"\"\""])
        #expect(swift[1] == ["string:hello // not a comment"])
        #expect(swift[2] == ["string:\"\"\""])
        #expect(DiffSyntaxStates.lineStartStates(["x = '''", "# not comment", "'''", "y"], language: .python)
                == [.normal, .string(1), .string(1), .normal])
        #expect(DiffSyntaxStates.lineStartStates(["x = \"\"\"doc\"\"\"", "y"], language: .python) == [.normal, .normal])
        let js = scan(["const t = `a", "${x} b`; let y"], .javascript)
        #expect(js[1] == ["string:${x} b`", "keyword:let"])
        // Go 原始字符串里的反斜杠不是转义：同一行就闭合了。
        #expect(DiffSyntaxStates.lineStartStates(["s := `C:\\`", "x"], language: .go) == [.normal, .normal])
        // 反斜杠转义的定界符不收尾。
        #expect(DiffSyntaxStates.lineStartStates(["s = `a\\`", "b`", "c"], language: .javascript) == [.normal, .string(0), .normal])
    }

    @Test("Markdown 代码块：``` 之间整块当字符串，块里的 # 不是标题")
    func markdownFence() {
        let tokens = scan(["```swift", "# not a heading", "```", "# Title"], .markdown)
        #expect(tokens[0] == ["string:```swift"])
        #expect(tokens[1] == ["string:# not a heading"])
        #expect(tokens[2] == ["string:```"])
        #expect(tokens[3] == ["keyword:# Title"])
    }

    @Test("推状态的快路径：没有触发字符的行不细扫；没有跨行结构的语言不需要状态")
    func fastPath() {
        #expect(DiffSyntaxHighlighter.endState(of: "let x = 1", language: .swift, from: .normal) == .normal)
        #expect(DiffSyntaxHighlighter.endState(of: "let x = 1", language: .swift, from: .blockComment) == .blockComment)
        #expect(!DiffSyntaxLanguage.json.carriesState)
        #expect(!DiffSyntaxLanguage.yaml.carriesState)
        #expect(DiffSyntaxLanguage.swift.carriesState)
    }

    @Test("推状态的快路径与逐字细扫结果一致：只有首字节像标记的行（普通字符串、//、单个反引号）也对")
    func fastPathMatchesFullScan() {
        let lines = ["", #"let s = "a" // b"#, "a / b", #""" + """#, #"x = """"#, "'''", "/* a", "/* a */", "// /* a", "`",
                     "a `b` c", "```", "~~~", "中文 /* 注释", #""/*""#]
        for language in [DiffSyntaxLanguage.swift, .javascript, .go, .python, .cFamily, .markdown] {
            for line in lines {
                for start in [DiffSyntaxState.normal, .blockComment] {
                    var full = start
                    _ = DiffSyntaxHighlighter.tokens(line, language: language, state: &full)
                    #expect(DiffSyntaxHighlighter.endState(of: line, language: language, from: start) == full,
                            "\(language.name): \(line)")
                }
            }
        }
    }

    // MARK: 状态表

    private static func file(_ body: String, path: String = "a.swift") throws -> GitFileDiff {
        try #require(try GitDiffParser.parse("diff --git a/\(path) b/\(path)\n--- a/\(path)\n+++ b/\(path)\n" + body).first)
    }

    @Test("按 hunk 推：旧侧走上下文 + 删除、新侧走上下文 + 新增，各推各的")
    func hunkStates() throws {
        let file = try Self.file("""
        @@ -1,3 +1,3 @@
        -/* open
        +x = 1
         y
        -z */
        +w

        """)
        let states = try #require(DiffSyntaxStates.fromHunks(file, language: .swift))
        // -/* open（旧：普通）、+x（新：普通）、上下文 y（取新侧：普通）、-z */（旧侧仍在注释里）、+w（新：普通）。
        #expect(states.hunkLines == [[.normal, .normal, .normal, .blockComment, .normal]])
        #expect(DiffSyntaxStates.fromHunks(file, language: .json) == nil)
        #expect(DiffSyntaxStates.fromHunks(file, language: nil) == nil)
    }

    @Test("按整份文件推：hunk 从注释中间开始也认得；核对不过的那侧退回 hunk 推法")
    func blobStates() throws {
        let old = DiffSourceLines(lines: ["/*", " * header", " * old", " */", "let a = 1"])
        let new = DiffSourceLines(lines: ["/*", " * header", " * new", " */", "let a = 1"])
        let file = try Self.file("""
        @@ -2,3 +2,3 @@
          * header
        - * old
        + * new
          */

        """)
        // 只看 hunk：从普通状态起，看不出在注释里。
        #expect(try #require(DiffSyntaxStates.fromHunks(file, language: .swift)).hunkLines[0] == [.normal, .normal, .normal, .normal])
        let states = try #require(DiffSyntaxStates.fromBlobs(file, language: .swift, old: old, new: new))
        #expect(states.usesOldBlob && states.usesNewBlob)
        #expect(states.hunkLines[0] == [.blockComment, .blockComment, .blockComment, .blockComment])
        #expect(states.newLines?[4] == .normal)
        // 新侧全文和 diff 对不上（读的间隙被改了）：新侧弃用，删除行仍用旧侧全文。
        let stale = DiffSourceLines(lines: ["/*", " * header", " * newer", " */", "let a = 1"])
        let mixed = try #require(DiffSyntaxStates.fromBlobs(file, language: .swift, old: old, new: stale))
        #expect(mixed.usesOldBlob && !mixed.usesNewBlob)
        #expect(mixed.newLines == nil)
        #expect(mixed.hunkLines[0][1] == .blockComment)  // 删除行：旧侧
        #expect(mixed.hunkLines[0][0] == .blockComment)  // 上下文：新侧弃用时取旧侧
        #expect(mixed.hunkLines[0][2] == .normal)        // 新增行：退回 hunk 推法
    }

    @Test("版式按行取状态：展开出来的上下文按新侧全文的行号取；没有状态表一律普通")
    func layoutLookup() throws {
        let file = try Self.file("""
        @@ -2,3 +2,3 @@
          * header
        - * old
        + * new
          */

        """)
        let new = DiffSourceLines(lines: ["/*", " * header", " * new", " */", "/* tail", "x", "*/"])
        let plain = DiffLayout(file: file)
        #expect(plain.syntaxState(at: 1) == .normal)
        let states = try #require(DiffSyntaxStates.fromBlobs(file, language: .swift, old: nil, new: new))
        let layout = DiffLayout(file: file, options: DiffLayout.Options(expandable: true), source: new,
                                revealed: IndexSet(integer: 6)).withSyntax(states)
        let expandedRow = try #require(layout.rows.firstIndex { $0.kind == .expanded })
        #expect(layout.syntaxState(at: expandedRow) == .blockComment)
        #expect(layout.syntaxState(at: layout.hunkHeaderRows[0]) == .normal)
        // 换状态表不换版式 id；重排版（展开 / 制表符宽度）保留状态表。
        #expect(layout.id == layout.withSyntax(nil).id)
        #expect(layout.expanded(source: new, revealed: IndexSet()).syntax?.id == states.id)
        var options = layout.options
        options.tabWidth = 8
        #expect(layout.relaid(options: options).syntax?.id == states.id)
    }

    @Test("读全文的上限：行号太大不读；读到的超过 1 MB 走 hunk 退路")
    func caps() throws {
        let small = try Self.file("@@ -1,1 +1,1 @@\n-a\n+b\n")
        #expect(DiffSyntaxStates.wantsBlobs(small))
        let far = try Self.file("@@ -\(DiffSyntaxStates.maxBlobLines + 1),1 +\(DiffSyntaxStates.maxBlobLines + 1),1 @@\n-a\n+b\n")
        #expect(!DiffSyntaxStates.wantsBlobs(far))
        #expect(!DiffSyntaxStates.wantsBlobs(try Self.file("@@ -1,1 +1,1 @@\n-a\n+b\n", path: "a.json")))
    }

    @Test("按 hunk 推状态是一遍线性扫描：10 万行（每行带字符串与 /）在后台建得完")
    func hunkStatesBuildCost() throws {
        var text = ""
        for hunk in 0..<100 {
            text += "@@ -\(hunk * 1000 + 1),667 +\(hunk * 1000 + 1),667 @@\n"
            for line in 0..<1000 {
                let marker = line % 3 == 0 ? " " : (line % 3 == 1 ? "+" : "-")
                text += "\(marker)  resolved \"https://registry.yarnpkg.com/pkg-\(hunk)-\(line)/-/pkg-\(line).tgz\" // x\n"
            }
        }
        let file = try Self.file(text, path: "deps.ts")
        let clock = ContinuousClock()
        var states: DiffSyntaxStates?
        let elapsed = clock.measure { states = DiffSyntaxStates.fromHunks(file, language: .javascript) }
        print("DiffSyntaxStates.fromHunks 100k lines: \(elapsed)")
        #expect(states?.hunkLines.reduce(0) { $0 + $1.count } == 100_000)
        #expect(states?.hunkLines.allSatisfy { $0.allSatisfy { $0 == .normal } } == true)
        #expect(elapsed < .seconds(2))
    }
}
