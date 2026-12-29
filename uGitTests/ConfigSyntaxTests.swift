import Foundation
import Testing
@testable import uGit

/// 配置页编辑器的纯逻辑：git config 语法高亮、增量重算范围、行号、报错行号、缩进。
@Suite("配置编辑器：语法高亮与编辑")
struct ConfigSyntaxTests {
    /// 一行的着色，写成「片段文本 → 类型」便于读。
    private func spans(_ line: String, start: ConfigSyntaxState = .normal) -> [(String, ConfigSyntaxKind)] {
        let ns = line as NSString
        return ConfigSyntax.highlight(line, start: start).tokens.map { (ns.substring(with: $0.range), $0.kind) }
    }

    private func expectSpans(_ line: String, start: ConfigSyntaxState = .normal, _ expected: [(String, ConfigSyntaxKind)],
                             sourceLocation: SourceLocation = #_sourceLocation) {
        let actual = spans(line, start: start)
        #expect(actual.map(\.0) == expected.map(\.0), sourceLocation: sourceLocation)
        #expect(actual.map(\.1) == expected.map(\.1), sourceLocation: sourceLocation)
    }

    @Test("节头：节名、子节（含转义）、老式点号写法分色；括号是标点")
    func headers() {
        expectSpans("[core]", [("[", .punctuation), ("core", .section), ("]", .punctuation)])
        expectSpans(#"[remote "origin"]"#, [("[", .punctuation), ("remote", .section), (#""origin""#, .subsection), ("]", .punctuation)])
        expectSpans(#"[branch "a\"b"]"#, [("[", .punctuation), ("branch", .section), (#""a"#, .subsection), (#"\""#, .escape),
                                          (#"b""#, .subsection), ("]", .punctuation)])
        expectSpans("[section.sub] # note", [("[", .punctuation), ("section.sub", .section), ("]", .punctuation), ("# note", .comment)])
        // `]` 之后同一行可以接键值（git 允许）。
        expectSpans("[core] bare = true", [("[", .punctuation), ("core", .section), ("]", .punctuation), ("bare", .key),
                                           ("=", .punctuation), ("true", .boolean)])
        // 没闭合：后面不再着色。
        expectSpans("[broken", [("[", .punctuation), ("broken", .section)])
    }

    @Test("键值：布尔 / 数字 / 普通值 / 引号串可区分；布尔简写只有键")
    func values() {
        expectSpans("\tbare = false", [("bare", .key), ("=", .punctuation), ("false", .boolean)])
        expectSpans("\tfilemode=TRUE", [("filemode", .key), ("=", .punctuation), ("TRUE", .boolean)])
        expectSpans("\trepositoryformatversion = 0", [("repositoryformatversion", .key), ("=", .punctuation), ("0", .number)])
        expectSpans("\tbigFileThreshold = 512m", [("bigFileThreshold", .key), ("=", .punctuation), ("512m", .number)])
        expectSpans("\turl = git@example.com:o/r.git   ", [("url", .key), ("=", .punctuation), ("git@example.com:o/r.git", .value)])
        expectSpans(#"\#tname = "Jacky Q""#, [("name", .key), ("=", .punctuation), (#""Jacky Q""#, .quoted)])
        expectSpans("\tbare", [("bare", .key)])
        expectSpans("\tbare # c", [("bare", .key), ("# c", .comment)])
        // 带引号或转义的值不按布尔 / 数字算。
        expectSpans(#"\#tx = "true""#, [("x", .key), ("=", .punctuation), (#""true""#, .quoted)])
    }

    @Test("注释：# 与 ; 起注释；引号里的不算")
    func comments() {
        expectSpans("# whole line", [("# whole line", .comment)])
        expectSpans("  ; semicolon", [("; semicolon", .comment)])
        expectSpans("\tx = 1 # trailing", [("x", .key), ("=", .punctuation), ("1", .number), ("# trailing", .comment)])
        expectSpans(#"\#tx = "a # b" ; c"#, [("x", .key), ("=", .punctuation), (#""a # b""#, .quoted), ("; c", .comment)])
    }

    @Test("转义与续行：\\t / \\\" 单独着色；行尾 \\ 续行，下一行从值里开始")
    func escapesAndContinuation() {
        expectSpans(#"\#tx = a\tb"#, [("x", .key), ("=", .punctuation), ("a", .value), (#"\t"#, .escape), ("b", .value)])
        expectSpans(#"\#tx = "q\"z""#, [("x", .key), ("=", .punctuation), (#""q"#, .quoted), (#"\""#, .escape), (#"z""#, .quoted)])

        let first = ConfigSyntax.highlight(#"\#tkey = a \"#)
        #expect(first.end == .continuedValue)
        #expect(first.tokens.last?.kind == .escape)
        // 续行：没有键，整行是值（`= ` 不再是标点）。
        expectSpans(#" continued "q" # c"#, start: .continuedValue, [("continued", .value), (#""q""#, .quoted), ("# c", .comment)])
        // 引号里续行：下一行开头仍在引号里，`#` 不是注释。
        let quoted = ConfigSyntax.highlight(#"\#tkey = "a \"#)
        #expect(quoted.end == .continuedQuoted)
        expectSpans(#"#b" tail"#, start: .continuedQuoted, [(#"#b""#, .quoted), ("tail", .value)])
        // 注释里的行尾 \ 不续行。
        #expect(ConfigSyntax.highlight(#"# comment \"#).end == .normal)
        // \r\n 换行：\r 不算行内容。
        #expect(ConfigSyntax.highlight("\tx = a \\\r").end == .continuedValue)
    }

    @Test("增量：只重算改动所在行；去掉行尾 \\ 时连带重算原来的续行")
    func incrementalRange() {
        let text = "[core]\n\tbare = false\n\tkey = a \\\n continued\n\tn = 1\n" as NSString
        // 改第 2 行：只扫它和下一行（下一行不以 \ 结尾就停）。
        let second = text.range(of: "false")
        let (range, tokens) = ConfigSyntax.rehighlightRange(in: text, edited: second)
        #expect(text.substring(with: range) == "\tbare = false\n\tkey = a \\\n continued\n")
        #expect(tokens.contains { text.substring(with: $0.range) == "continued" && $0.kind == .value })

        // 改续行那一行（第 4 行）：往前退到 `key = a \` 所在行，从普通状态扫起。
        let continued = text.range(of: "continued")
        let (back, backTokens) = ConfigSyntax.rehighlightRange(in: text, edited: NSRange(location: continued.location, length: 0))
        #expect(text.substring(with: back).hasPrefix("\tkey = a \\\n"))
        #expect(backTokens.first { text.substring(with: $0.range) == "continued" }?.kind == .value)

        // 整份文本：等价于逐行从头扫。
        let all = ConfigSyntax.rehighlightRange(in: text, edited: NSRange(location: 0, length: text.length))
        #expect(all.range == NSRange(location: 0, length: text.length))
        #expect(all.tokens.filter { $0.kind == .section }.count == 1)
        #expect(all.tokens.filter { $0.kind == .key }.map { text.substring(with: $0.range) } == ["bare", "key", "n"])
    }

    @Test("增量：大文件里改一行，重算范围只有一两行")
    func incrementalIsLocal() {
        var lines = ["[core]"]
        for index in 0..<20_000 { lines.append("\tkey\(index) = value \(index)") }
        let text = (lines.joined(separator: "\n") + "\n") as NSString
        let middle = text.range(of: "key10000")
        let (range, _) = ConfigSyntax.rehighlightRange(in: text, edited: middle)
        let covered = text.substring(with: range).components(separatedBy: "\n").filter { !$0.isEmpty }
        #expect(covered.count == 2)
        #expect(covered.first == "\tkey10000 = value 10000")
    }

    @Test("行号：行首表与二分查行")
    func lineIndex() {
        let text = "a\nbb\n\nccc" as NSString
        let starts = ConfigSyntax.lineStarts(in: text)
        #expect(starts == [0, 2, 5, 6])
        #expect(ConfigSyntax.lineIndex(containing: 0, starts: starts) == 0)
        #expect(ConfigSyntax.lineIndex(containing: 1, starts: starts) == 0)
        #expect(ConfigSyntax.lineIndex(containing: 2, starts: starts) == 1)
        #expect(ConfigSyntax.lineIndex(containing: 5, starts: starts) == 2)
        #expect(ConfigSyntax.lineIndex(containing: 9, starts: starts) == 3)
        #expect(ConfigSyntax.lineStarts(in: "x\n") == [0, 2])
        #expect(ConfigSyntax.lineStarts(in: "") == [0])
    }

    @Test("校验报错里的行号")
    func errorLine() {
        #expect(ConfigValidationMessage.line(in: "fatal: bad config line 3 in file config", lineCount: 10) == 3)
        #expect(ConfigValidationMessage.line(in: "fatal: bad config line 12 in file .git/config\n", lineCount: 20) == 12)
        #expect(ConfigValidationMessage.line(in: "fatal: unable to read config file 'config'", lineCount: 10) == nil)
        #expect(ConfigValidationMessage.line(in: "baseline 3", lineCount: 10) == nil)
        // 错在没换行结尾的最后一行：git 报的是下一行，收回到最后一行。
        #expect(ConfigValidationMessage.line(in: "fatal: bad config line 4 in file config", lineCount: 3) == 3)
    }

    @Test("缩进：回车沿用缩进、节头后缩进一格；整块缩进 / 反缩进")
    func indentation() {
        #expect(ConfigIndentation.newlineIndentation(after: "[core]") == "\t")
        #expect(ConfigIndentation.newlineIndentation(after: "  [remote \"o\"]") == "\t")
        #expect(ConfigIndentation.newlineIndentation(after: "\tbare = false") == "\t")
        #expect(ConfigIndentation.newlineIndentation(after: "    x = 1") == "    ")
        #expect(ConfigIndentation.newlineIndentation(after: "") == "")
        #expect(ConfigIndentation.indent("a = 1\n\nb = 2\n") == "\ta = 1\n\n\tb = 2\n")
        #expect(ConfigIndentation.outdent("\ta = 1\n      b = 2\nc\n") == "a = 1\n  b = 2\nc\n")
    }

    @Test("真实 git 认的值：高亮器的布尔 / 数字判定和 git 一致的典型写法")
    func numberForms() {
        #expect(ConfigSyntax.isNumber("10"))
        #expect(ConfigSyntax.isNumber("-1"))
        #expect(ConfigSyntax.isNumber("10k"))
        #expect(ConfigSyntax.isNumber("1G"))
        #expect(!ConfigSyntax.isNumber("k"))
        #expect(!ConfigSyntax.isNumber("1.5"))
        #expect(!ConfigSyntax.isNumber("v1"))
    }
}
