import Foundation
import Testing
@testable import GitKit

@Suite("统一 diff 解析")
struct GitDiffParserTests {
    @Test("行首标记后面紧跟组合符：照样认得出增删与上下文")
    func combiningMarkAfterMarker() throws {
        let diff = "diff --git a/t.txt b/t.txt\n--- a/t.txt\n+++ b/t.txt\n@@ -1,2 +1,2 @@\n \u{301}ctx\n-\u{301}old\n+\u{301}new\n"
        let lines = try #require(try GitDiffParser.parse(diff).first?.hunks.first).lines
        #expect(lines.map(\.kind) == [.context, .removed, .added])
        #expect(lines.map(\.text) == ["\u{301}ctx", "\u{301}old", "\u{301}new"])
    }

    @Test("按行切：末尾换行不多出空行，没有换行的末行、空行、CRLF 都保留", arguments: [
        ("", []), ("a", ["a"]), ("a\n", ["a"]), ("a\n\nb", ["a", "", "b"]), ("\n", [""]), ("a\r\nb\n", ["a\r", "b"]),
    ] as [(String, [String])])
    func forEachLine(text: String, expected: [String]) {
        var lines: [String] = []
        Data(text.utf8).forEachLine { lines.append(String(decoding: $0, as: UTF8.self)) }
        #expect(lines == expected)
        // 下标不从 0 开始的切片。
        lines = []
        Data(("xx" + text).utf8).dropFirst(2).forEachLine { lines.append(String(decoding: $0, as: UTF8.self)) }
        #expect(lines == expected)
    }

    @Test("普通修改：hunk 头、行号、上下文")
    func modifiedFile() throws {
        let diff = """
        diff --git a/src/app.swift b/src/app.swift
        index 1111111..2222222 100644
        --- a/src/app.swift
        +++ b/src/app.swift
        @@ -1,4 +1,5 @@ struct App {
         line one
        -line two
        +line 2
        +line 2.5
         line three
         line four

        """
        let files = try GitDiffParser.parse(diff)
        let file = try #require(files.first)
        #expect(files.count == 1)
        #expect(file.change == .modified)
        #expect(file.oldPath == "src/app.swift")
        #expect(file.newPath == "src/app.swift")
        #expect(file.oldMode == "100644")
        #expect(file.newMode == "100644")
        #expect(!file.isBinary)

        let hunk = try #require(file.hunks.first)
        #expect(hunk.oldStart == 1)
        #expect(hunk.oldCount == 4)
        #expect(hunk.newStart == 1)
        #expect(hunk.newCount == 5)
        #expect(hunk.section == "struct App {")
        #expect(hunk.header == "@@ -1,4 +1,5 @@ struct App {")
        #expect(hunk.lines.map(\.kind) == [.context, .removed, .added, .added, .context, .context])
        #expect(hunk.lines.map(\.text) == ["line one", "line two", "line 2", "line 2.5", "line three", "line four"])
        #expect(hunk.lines.map(\.oldLineNumber) == [1, 2, nil, nil, 3, 4])
        #expect(hunk.lines.map(\.newLineNumber) == [1, nil, 2, 3, 4, 5])
    }

    @Test("新增文件：/dev/null、省略计数的 hunk 头")
    func addedFile() throws {
        let diff = """
        diff --git a/new.txt b/new.txt
        new file mode 100644
        index 0000000..3333333
        --- /dev/null
        +++ b/new.txt
        @@ -0,0 +1 @@
        +hello

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.change == .added)
        #expect(file.oldPath == nil)
        #expect(file.newPath == "new.txt")
        #expect(file.oldMode == nil)
        #expect(file.newMode == "100644")
        #expect(file.hunks[0].newCount == 1)
        #expect(file.hunks[0].lines == [GitDiffLine(kind: .added, text: "hello", oldLineNumber: nil, newLineNumber: 1)])
    }

    @Test("删除文件")
    func deletedFile() throws {
        let diff = """
        diff --git a/old.txt b/old.txt
        deleted file mode 100755
        index 3333333..0000000
        --- a/old.txt
        +++ /dev/null
        @@ -1,2 +0,0 @@
        -a
        -b

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.change == .deleted)
        #expect(file.oldPath == "old.txt")
        #expect(file.newPath == nil)
        #expect(file.oldMode == "100755")
        #expect(file.newMode == nil)
        #expect(file.path == "old.txt")
    }

    @Test("新增空文件：没有 ---/+++，路径从 diff --git 头取")
    func addedEmptyFile() throws {
        let diff = """
        diff --git a/empty file.txt b/empty file.txt
        new file mode 100644
        index 0000000..e69de29

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.change == .added)
        #expect(file.newPath == "empty file.txt")
        #expect(file.hunks.isEmpty)
    }

    @Test("纯重命名（相似度 100%，没有 hunk）")
    func pureRename() throws {
        let diff = """
        diff --git a/old name.txt b/new name.txt
        similarity index 100%
        rename from old name.txt
        rename to new name.txt

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.change == .renamed(similarity: 100))
        #expect(file.oldPath == "old name.txt")
        #expect(file.newPath == "new name.txt")
        #expect(file.hunks.isEmpty)
    }

    @Test("重命名并修改")
    func renameWithEdits() throws {
        let diff = """
        diff --git a/a.txt b/b.txt
        similarity index 80%
        rename from a.txt
        rename to b.txt
        index 1111111..2222222 100644
        --- a/a.txt
        +++ b/b.txt
        @@ -1,3 +1,3 @@
         one
        -two
        +TWO
         three

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.change == .renamed(similarity: 80))
        #expect(file.oldPath == "a.txt")
        #expect(file.newPath == "b.txt")
        #expect(file.hunks.count == 1)
    }

    @Test("复制")
    func copied() throws {
        let diff = """
        diff --git a/src.txt b/dst.txt
        similarity index 90%
        copy from src.txt
        copy to dst.txt

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.change == .copied(similarity: 90))
        #expect(file.oldPath == "src.txt")
        #expect(file.newPath == "dst.txt")
    }

    @Test("只改文件模式")
    func modeChange() throws {
        let diff = """
        diff --git a/run.sh b/run.sh
        old mode 100644
        new mode 100755

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.change == .modeChanged)
        #expect(file.oldMode == "100644")
        #expect(file.newMode == "100755")
        #expect(file.path == "run.sh")
    }

    @Test("模式和内容都改")
    func modeAndContent() throws {
        let diff = """
        diff --git a/run.sh b/run.sh
        old mode 100644
        new mode 100755
        index 1111111..2222222
        --- a/run.sh
        +++ b/run.sh
        @@ -1 +1 @@
        -echo a
        +echo b

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.change == .modified)
        #expect(file.oldMode == "100644")
        #expect(file.newMode == "100755")
    }

    @Test("二进制文件")
    func binary() throws {
        let diff = """
        diff --git a/logo.png b/logo.png
        index 1111111..2222222 100644
        Binary files a/logo.png and b/logo.png differ
        diff --git a/new.bin b/new.bin
        new file mode 100644
        index 0000000..3333333
        Binary files /dev/null and b/new.bin differ

        """
        let files = try GitDiffParser.parse(diff)
        #expect(files.count == 2)
        #expect(files[0].isBinary)
        #expect(files[0].change == .modified)
        #expect(files[0].path == "logo.png")
        #expect(files[1].isBinary)
        #expect(files[1].change == .added)
        #expect(files[1].path == "new.bin")
    }

    @Test("文件末尾没有换行")
    func noNewlineAtEOF() throws {
        let diff = """
        diff --git a/a.txt b/a.txt
        index 1111111..2222222 100644
        --- a/a.txt
        +++ b/a.txt
        @@ -1,2 +1,2 @@
         keep
        -old
        \\ No newline at end of file
        +new
        \\ No newline at end of file

        """
        let hunk = try #require(try GitDiffParser.parse(diff).first?.hunks.first)
        #expect(hunk.lines.count == 3)
        #expect(hunk.lines.map(\.missingNewlineAtEnd) == [false, true, true])
    }

    @Test("删除的行内容本身以 -- 开头，不会被当成文件头")
    func removedLineLooksLikeHeader() throws {
        let diff = """
        diff --git a/a.sql b/a.sql
        index 1111111..2222222 100644
        --- a/a.sql
        +++ b/a.sql
        @@ -1,2 +1,2 @@
        --- a comment
        +++ plus plus
         select 1;

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.path == "a.sql")
        #expect(file.hunks[0].lines.map(\.kind) == [.removed, .added, .context])
        #expect(file.hunks[0].lines[0].text == "-- a comment")
        #expect(file.hunks[0].lines[1].text == "++ plus plus")
    }

    @Test("多个 hunk、多个文件")
    func multipleHunksAndFiles() throws {
        let diff = """
        diff --git a/one.txt b/one.txt
        index 1111111..2222222 100644
        --- a/one.txt
        +++ b/one.txt
        @@ -1,1 +1,1 @@
        -a
        +b
        @@ -10,2 +10,3 @@ func x()
         c
        +d
         e
        diff --git a/two.txt b/two.txt
        index 3333333..4444444 100644
        --- a/two.txt
        +++ b/two.txt
        @@ -5 +5 @@
        -x
        +y

        """
        let files = try GitDiffParser.parse(diff)
        #expect(files.map(\.path) == ["one.txt", "two.txt"])
        #expect(files[0].hunks.count == 2)
        #expect(files[0].hunks[1].lines.map(\.newLineNumber) == [10, 11, 12])
        #expect(files[0].hunks[1].section == "func x()")
        #expect(files[1].hunks[0].lines.map(\.oldLineNumber) == [5, nil])
    }

    @Test("文件名含空格：---/+++ 末尾的 TAB 被去掉")
    func pathWithSpacesAndTab() throws {
        let diff = "diff --git a/my file.txt b/my file.txt\n"
            + "index 1111111..2222222 100644\n"
            + "--- a/my file.txt\t\n"
            + "+++ b/my file.txt\t\n"
            + "@@ -1 +1 @@\n-a\n+b\n"
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.oldPath == "my file.txt")
        #expect(file.newPath == "my file.txt")
    }

    @Test("中文路径（core.quotePath=false 原样输出）")
    func unicodePath() throws {
        let diff = """
        diff --git a/文档/说明 书.md b/文档/说明 书.md
        index 1111111..2222222 100644
        --- a/文档/说明 书.md
        +++ b/文档/说明 书.md
        @@ -1 +1 @@
        -旧
        +新

        """
        let file = try #require(try GitDiffParser.parse(diff).first)
        #expect(file.path == "文档/说明 书.md")
        #expect(file.hunks[0].lines.map(\.text) == ["旧", "新"])
    }

    @Test("C 风格引号路径：转义字符与八进制字节")
    func quotedPaths() throws {
        let diff = #"""
        diff --git "a/tab\there" "b/tab\there"
        new file mode 100644
        index 0000000..e69de29
        diff --git "a/\346\226\207.txt" "b/\346\226\207.txt"
        index 1111111..2222222 100644
        --- "a/\346\226\207.txt"
        +++ "b/\346\226\207.txt"
        @@ -1 +1 @@
        -a
        +b
        diff --git a/plain "b/quo\"te"
        similarity index 100%
        rename from plain
        rename to "quo\"te"

        """#
        let files = try GitDiffParser.parse(diff)
        #expect(files.map(\.path) == ["tab\there", "文.txt", "quo\"te"])
        #expect(files[2].oldPath == "plain")
    }

    @Test("C 风格反转义")
    func unquote() {
        #expect(GitDiffParser.unquoteForTesting(#""a\\b\"c""#) == #"a\b"c"#)
        #expect(GitDiffParser.unquoteForTesting(#""\303\251""#) == "é")
        #expect(GitDiffParser.unquoteForTesting("plain") == "plain")
    }

    @Test("空上下文行没有前导空格（diff.suppressBlankEmpty）")
    func suppressedBlankContext() throws {
        let diff = "diff --git a/a b/a\nindex 1..2 100644\n--- a/a\n+++ b/a\n@@ -1,3 +1,3 @@\n x\n\n-y\n+z\n"
        let hunk = try #require(try GitDiffParser.parse(diff).first?.hunks.first)
        #expect(hunk.lines.map(\.kind) == [.context, .context, .removed, .added])
        #expect(hunk.lines[1].text == "")
    }

    @Test("CRLF 文件保留行尾 \\r")
    func crlf() throws {
        let diff = "diff --git a/w.txt b/w.txt\nindex 1..2 100644\n--- a/w.txt\n+++ b/w.txt\n@@ -1 +1 @@\n-a\r\n+b\r\n"
        let hunk = try #require(try GitDiffParser.parse(diff).first?.hunks.first)
        #expect(hunk.lines.map(\.text) == ["a\r", "b\r"])
    }

    @Test("hunk 行数与头部不符时抛出解析错误")
    func truncatedHunk() {
        let diff = "diff --git a/a b/a\nindex 1..2 100644\n--- a/a\n+++ b/a\n@@ -1,3 +1,3 @@\n x\n"
        #expect(throws: GitParseError.self) { try GitDiffParser.parse(diff) }
    }

    @Test("非法 hunk 头")
    func malformedHunkHeader() {
        let diff = "diff --git a/a b/a\n--- a/a\n+++ b/a\n@@ nonsense @@\n"
        #expect(throws: GitParseError.self) { try GitDiffParser.parse(diff) }
    }

    @Test("空输出")
    func emptyDiff() throws {
        #expect(try GitDiffParser.parse("").isEmpty)
    }
}

extension GitDiffParser {
    static func unquoteForTesting(_ text: String) -> String {
        // 通过一个只有 rename 行的最小 diff 走真实路径，避免把内部状态机暴露出去。
        let diff = "diff --git a/x b/y\nrename from x\nrename to \(text)\n"
        return (try? parse(diff).first?.newPath) ?? ""
    }
}
