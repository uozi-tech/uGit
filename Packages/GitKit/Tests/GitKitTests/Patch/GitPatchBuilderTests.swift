import Foundation
import Testing
@testable import GitKit

/// 补丁生成的纯函数测试：手写 diff → 期望的补丁文本。
@Suite("GitPatchBuilder（纯函数）")
struct GitPatchBuilderTests {
    private func parse(_ text: String) throws -> GitFileDiff {
        let files = try GitDiffParser.parse(text)
        return try #require(files.first)
    }

    /// 按 hunk 内的行下标选行（只写一个 hunk 时用）。
    private func ids(_ lines: Int..., hunk: Int = 0) -> Set<GitDiffLineID> {
        Set(lines.map { GitDiffLineID(hunk: hunk, line: $0) })
    }

    private let modified = """
    diff --git a/f.txt b/f.txt
    index 1111111..2222222 100644
    --- a/f.txt
    +++ b/f.txt
    @@ -1,4 +1,5 @@
     a
    -b
    +B
     c
    -d
    +D
    +E

    """

    @Test("正向：未选中的删除行变上下文，未选中的新增行丢掉，行数重算")
    func forwardPartial() throws {
        let file = try parse(modified)
        // 行：0 ' a'，1 '-b'，2 '+B'，3 ' c'，4 '-d'，5 '+D'，6 '+E'
        let patch = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(1, 2), direction: .forward))
        #expect(patch == """
        diff --git a/f.txt b/f.txt
        --- a/f.txt
        +++ b/f.txt
        @@ -1,4 +1,4 @@
         a
        -b
        +B
         c
         d

        """)
    }

    @Test("正向：只选新增行")
    func forwardOnlyAddition() throws {
        let file = try parse(modified)
        let patch = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(6), direction: .forward))
        #expect(patch.hasSuffix("""
        @@ -1,4 +1,5 @@
         a
         b
         c
         d
        +E

        """))
    }

    @Test("反向：未选中的新增行变上下文，未选中的删除行丢掉")
    func reversePartial() throws {
        let file = try parse(modified)
        let patch = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(4, 5), direction: .reverse))
        #expect(patch.hasSuffix("""
        @@ -1,5 +1,5 @@
         a
         B
         c
        -d
        +D
         E

        """))
    }

    @Test("没选中任何改动行（只选了上下文）时返回 nil")
    func emptySelection() throws {
        let file = try parse(modified)
        #expect(try GitPatchBuilder.patch(for: file, selecting: ids(0, 3), direction: .forward) == nil)
        #expect(try GitPatchBuilder.patch(for: file, selecting: [], direction: .reverse) == nil)
    }

    @Test("多个 hunk：省略没选中的块，后续块的推导侧起始行号按累计差调整")
    func multipleHunks() throws {
        let text = """
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1,3 +1,5 @@
         1
        +x
        +y
         2
         3
        @@ -10,3 +12,3 @@
         10
        -11
        +eleven
         12

        """
        let file = try parse(text)
        // 只选第二块：第一块省略，第二块旧侧 10 起，新侧也是 10（前面没有输出改变行数的块）。
        let second = try #require(try GitPatchBuilder.patch(for: file, selecting: file.changeLineIDs(inHunk: 1), direction: .forward))
        #expect(second.contains("@@ -10,3 +10,3 @@"))
        #expect(!second.contains("+x"))

        // 只选第一块里的 +x：第一块 +1 行，第二块（未选）省略。
        let first = try #require(try GitPatchBuilder.patch(for: file, selecting: [GitDiffLineID(hunk: 0, line: 1)], direction: .forward))
        #expect(first.contains("@@ -1,3 +1,4 @@"))
        #expect(!first.contains("@@ -10"))

        // 全选：两块都在，第二块新侧 = 10 + 2。
        let all = try #require(try GitPatchBuilder.patch(for: file, selecting: file.allChangeLineIDs, direction: .forward))
        #expect(all.contains("@@ -1,3 +1,5 @@"))
        #expect(all.contains("@@ -10,3 +12,3 @@"))

        // 反向只选第二块：新侧沿用 12，旧侧 = 12 - 0。
        let reverse = try #require(try GitPatchBuilder.patch(for: file, selecting: file.changeLineIDs(inHunk: 1), direction: .reverse))
        #expect(reverse.contains("@@ -12,3 +12,3 @@"))
        #expect(reverse.contains("\n 1\n") == false)
    }

    @Test("新增文件：正向部分选中仍是新文件；反向全选是删除，部分选中改成普通修改")
    func newFile() throws {
        let text = """
        diff --git a/n.txt b/n.txt
        new file mode 100644
        index 0000000..3333333
        --- /dev/null
        +++ b/n.txt
        @@ -0,0 +1,3 @@
        +x
        +y
        +z

        """
        let file = try parse(text)
        let forward = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(0, 2), direction: .forward))
        #expect(forward == """
        diff --git a/n.txt b/n.txt
        new file mode 100644
        --- /dev/null
        +++ b/n.txt
        @@ -0,0 +1,2 @@
        +x
        +z

        """)

        let reverseAll = try #require(try GitPatchBuilder.patch(for: file, selecting: file.allChangeLineIDs, direction: .reverse))
        #expect(reverseAll.contains("new file mode 100644"))
        #expect(reverseAll.contains("@@ -0,0 +1,3 @@"))

        let reversePartial = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(1), direction: .reverse))
        #expect(reversePartial == """
        diff --git a/n.txt b/n.txt
        --- a/n.txt
        +++ b/n.txt
        @@ -1,2 +1,3 @@
         x
        +y
         z

        """)
    }

    @Test("删除文件：反向部分选中仍是删除（重建只含选中行的文件）；正向部分选中改成普通修改")
    func deletedFile() throws {
        let text = """
        diff --git a/d.txt b/d.txt
        deleted file mode 100755
        index 3333333..0000000
        --- a/d.txt
        +++ /dev/null
        @@ -1,3 +0,0 @@
        -a
        -b
        -c

        """
        let file = try parse(text)
        let forwardPartial = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(1), direction: .forward))
        #expect(forwardPartial == """
        diff --git a/d.txt b/d.txt
        --- a/d.txt
        +++ b/d.txt
        @@ -1,3 +1,2 @@
         a
        -b
         c

        """)

        let forwardAll = try #require(try GitPatchBuilder.patch(for: file, selecting: file.allChangeLineIDs, direction: .forward))
        #expect(forwardAll.contains("deleted file mode 100755"))
        #expect(forwardAll.contains("+++ /dev/null"))
        #expect(forwardAll.contains("@@ -1,3 +0,0 @@"))

        let reversePartial = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(0, 2), direction: .reverse))
        #expect(reversePartial == """
        diff --git a/d.txt b/d.txt
        deleted file mode 100755
        --- a/d.txt
        +++ /dev/null
        @@ -1,2 +0,0 @@
        -a
        -c

        """)
    }

    @Test("末尾无换行：上下文行被选择推到中间时拆成 -/+ 对")
    func missingNewlineSplit() throws {
        // 旧："a\nb"（无尾换行）；新："a\nb\nc"（无尾换行）。
        let text = """
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1,2 +1,3 @@
         a
        -b
        \\ No newline at end of file
        +b
        +c
        \\ No newline at end of file

        """
        let file = try parse(text)
        // 行：0 ' a'，1 '-b'(无换行)，2 '+b'，3 '+c'(无换行)
        let onlyC = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(3), direction: .forward))
        #expect(onlyC.hasSuffix("""
        @@ -1,2 +1,3 @@
         a
        -b
        \\ No newline at end of file
        +b
        +c
        \\ No newline at end of file

        """))

        // 只选 -b/+b（补上尾换行）：+c 丢掉。
        let newline = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(1, 2), direction: .forward))
        #expect(newline.hasSuffix("""
        @@ -1,2 +1,2 @@
         a
        -b
        \\ No newline at end of file
        +b

        """))

        // 反向只丢弃 +c：-b 丢掉，+b 变上下文，+c 保留缺换行。
        let discardC = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(3), direction: .reverse))
        #expect(discardC.hasSuffix("""
        @@ -1,2 +1,3 @@
         a
         b
        +c
        \\ No newline at end of file

        """))
    }

    @Test("末尾无换行：反向选中缺换行的删除行、后面跟着变成上下文的新增行时去掉缺换行标记")
    func missingNewlineReverse() throws {
        let text = """
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1,2 +1,2 @@
         a
        -X
        \\ No newline at end of file
        +Y

        """
        let file = try parse(text)
        let patch = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(1), direction: .reverse))
        #expect(patch.hasSuffix("""
        @@ -1,3 +1,2 @@
         a
        -X
         Y

        """))
    }

    @Test("末尾无换行：反向时上下文行缺换行但后面还有删除行，+X 挪到块末尾")
    func missingNewlineReverseSplit() throws {
        // 旧："a\nq\n"；新："a\nb"（无尾换行）。手写一个 +b（缺换行）排在 -q 之前的块。
        let text = """
        diff --git a/f b/f
        --- a/f
        +++ b/f
        @@ -1,2 +1,2 @@
         a
        +b
        \\ No newline at end of file
        -q

        """
        let file = try parse(text)
        // 行：0 ' a'，1 '+b'(无换行)，2 '-q'。只丢弃 -q：+b 未选变上下文（缺换行），但它后面还有旧侧的 q。
        let patch = try #require(try GitPatchBuilder.patch(for: file, selecting: ids(2), direction: .reverse))
        #expect(patch.hasSuffix("""
        @@ -1,3 +1,2 @@
         a
        -b
        -q
        +b
        \\ No newline at end of file

        """))
    }

    @Test("重命名：正向带 rename 头；反向只改新路径的内容")
    func renamed() throws {
        let text = """
        diff --git a/old.txt b/new.txt
        similarity index 80%
        rename from old.txt
        rename to new.txt
        index 1111111..2222222 100644
        --- a/old.txt
        +++ b/new.txt
        @@ -1,2 +1,2 @@
         a
        -b
        +B

        """
        let file = try parse(text)
        let forward = try #require(try GitPatchBuilder.patch(for: file, selecting: file.allChangeLineIDs, direction: .forward))
        #expect(forward.hasPrefix("""
        diff --git a/old.txt b/new.txt
        rename from old.txt
        rename to new.txt
        --- a/old.txt
        +++ b/new.txt

        """))
        let reverse = try #require(try GitPatchBuilder.patch(for: file, selecting: file.allChangeLineIDs, direction: .reverse))
        #expect(reverse.hasPrefix("""
        diff --git a/new.txt b/new.txt
        --- a/new.txt
        +++ b/new.txt

        """))
    }

    @Test("路径含空格 / 引号 / 中文时加 C 风格引号，非 ASCII 原样")
    func quoting() {
        #expect(GitPatchBuilder.quote("a/plain.txt") == "a/plain.txt")
        #expect(GitPatchBuilder.quote("a/中文.txt") == "a/中文.txt")
        #expect(GitPatchBuilder.quote("a/with space.txt") == "\"a/with space.txt\"")
        #expect(GitPatchBuilder.quote("a/q\"uote") == "\"a/q\\\"uote\"")
        #expect(GitPatchBuilder.quote("a/tab\there") == "\"a/tab\\there\"")
        #expect(GitPatchBuilder.quote("a/空 格") == "\"a/空 格\"")
    }

    @Test("二进制文件与非 UTF-8 内容拒绝生成")
    func unsupported() throws {
        let binary = GitFileDiff(oldPath: "x.png", newPath: "x.png", change: .modified, isBinary: true)
        #expect(throws: GitPatchError.binaryFile) {
            try GitPatchBuilder.patch(for: binary, selecting: [], direction: .forward)
        }
        var bad = try parse(modified)
        bad.hunks[0].lines[2].text = "bad \u{FFFD} byte"
        #expect(throws: GitPatchError.undecodableText(path: "f.txt")) {
            try GitPatchBuilder.patch(for: bad, selecting: ids(2), direction: .forward)
        }
    }
}
