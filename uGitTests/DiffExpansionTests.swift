import Foundation
import GitKit
import Testing
@testable import uGit

/// 展开上下文（M6）的版式纯函数：区段计算、折叠行、展开动作、展开后的行号；忽略空白下的禁用规则；
/// 加载选项与新旧两侧的读取位置。
@Suite("展开上下文与忽略空白")
struct DiffExpansionTests {
    /// 新侧 30 行的文件，改了第 5 行和第 25 行（各带 1 行上下文）：
    /// 区段 0 = 新侧 1..<4，区段 1 = 7..<24，区段 2 = 27..<?（文件末尾）。
    static let diff = """
        diff --git a/f.txt b/f.txt
        index 1111111..2222222 100644
        --- a/f.txt
        +++ b/f.txt
        @@ -4,3 +4,3 @@
         line 4
        -line 5
        +LINE 5
         line 6
        @@ -24,3 +24,3 @@
         line 24
        -line 25
        +LINE 25
         line 26

        """

    static var source: DiffSourceLines {
        DiffSourceLines(lines: (1...30).map { $0 == 5 ? "LINE 5" : ($0 == 25 ? "LINE 25" : "line \($0)") })
    }

    static func layout(expandable: Bool = true, whitespace: GitDiffWhitespace = .none) throws -> DiffLayout {
        DiffLayout(file: try #require(try GitDiffParser.parse(diff).first),
                   options: DiffLayout.Options(expandable: expandable, whitespace: whitespace))
    }

    @Test("区段：hunk 前、之间、之后；末段在没读文件前行数未知")
    func regions() throws {
        let layout = try Self.layout()
        #expect(layout.regions == [
            DiffLayout.Region(lower: 1, upper: 4, oldOffset: 0),
            DiffLayout.Region(lower: 7, upper: 24, oldOffset: 0),
            DiffLayout.Region(lower: 27, upper: nil, oldOffset: 0),
        ])
        #expect(layout.rows.map(\.kind) == [
            .gap, .hunkHeader, .context, .removed, .added, .context,
            .gap, .hunkHeader, .context, .removed, .added, .context,
            .gap,
        ])
        #expect(layout.gaps.map(\.count) == [3, 17, nil])
        #expect(layout.hunkHeaderRows == [1, 7])
        // 不展开（默认选项）时没有折叠行，行下标与 M1 一致。
        let plain = try Self.layout(expandable: false)
        #expect(plain.rows.allSatisfy { $0.kind != .gap })
        #expect(plain.hunkHeaderRows == [0, 5])
    }

    @Test("纯新增 / 纯删除的 hunk（计数为 0）：区段落在 start + 1；旧侧偏移随前面的增删变化")
    func zeroCountHunks() throws {
        // 第 3 行后插入 2 行；旧第 10 行删掉（新侧此时在第 11 行之后）。
        let hunks = [
            GitDiffHunk(oldStart: 3, oldCount: 0, newStart: 4, newCount: 2,
                        lines: [GitDiffLine(kind: .added, text: "x", oldLineNumber: nil, newLineNumber: 4),
                                GitDiffLine(kind: .added, text: "y", oldLineNumber: nil, newLineNumber: 5)]),
            GitDiffHunk(oldStart: 10, oldCount: 1, newStart: 11, newCount: 0,
                        lines: [GitDiffLine(kind: .removed, text: "z", oldLineNumber: 10, newLineNumber: nil)]),
        ]
        let regions = DiffLayout.regions(of: hunks, sourceLineCount: 20)
        #expect(regions == [
            DiffLayout.Region(lower: 1, upper: 4, oldOffset: 0),
            DiffLayout.Region(lower: 6, upper: 12, oldOffset: -2),
            DiffLayout.Region(lower: 12, upper: 21, oldOffset: -1),
        ])
        #expect(DiffLayout.newRange(of: hunks[1]) == 12..<12)
        #expect(DiffLayout.oldRange(of: hunks[0]) == 4..<4)
    }

    @Test("展开动作：≤ 20 行只有「全部」；中间长段有「向下」「向上」「全部」；末段未知时「向下」「到末尾」")
    func actions() throws {
        let layout = try Self.layout()
        #expect(layout.expandActions(forGap: 0) == [.all(gap: 0)])
        #expect(layout.expandActions(forGap: 1) == [.all(gap: 1)])
        #expect(layout.expandActions(forGap: 2) == [.down(gap: 2, count: 20), .all(gap: 2)])
        // 第一段不挨着上一个 hunk：只能向上。
        let long = DiffLayout(file: try #require(try GitDiffParser.parse(Self.diff.replacingOccurrences(of: "@@ -4,3 +4,3 @@", with: "@@ -40,3 +40,3 @@")
            .replacingOccurrences(of: "@@ -24,3 +24,3 @@", with: "@@ -80,3 +80,3 @@")).first),
                              options: DiffLayout.Options(expandable: true))
        #expect(long.expandActions(forGap: 0) == [.up(gap: 0, count: 20), .all(gap: 0)])
        #expect(long.expandActions(forGap: 1) == [.down(gap: 1, count: 20), .up(gap: 1, count: 20), .all(gap: 1)])

        #expect(DiffExpandAction.down(gap: 1, count: 20).revealedLines(in: long, sourceLineCount: 100) == 43..<63)
        #expect(DiffExpandAction.up(gap: 1, count: 20).revealedLines(in: long, sourceLineCount: 100) == 60..<80)
        #expect(DiffExpandAction.all(gap: 1).revealedLines(in: long, sourceLineCount: 100) == 43..<80)
        // 末段：上界由读到的全文补上；文件比 diff 以为的还短时为空。
        #expect(DiffExpandAction.all(gap: 2).revealedLines(in: long, sourceLineCount: 100) == 83..<101)
        #expect(DiffExpandAction.all(gap: 2).revealedLines(in: long, sourceLineCount: 82) == nil)
        #expect(DiffExpandAction.all(gap: 9).revealedLines(in: long, sourceLineCount: 100) == nil)
    }

    @Test("展开后：露出的行带两侧行号、可复制；剩下的仍折成一行；hunk 行与 GitDiffLineID 不受影响")
    func expandedLayout() throws {
        let layout = try Self.layout()
        let revealed = IndexSet(integersIn: 7..<10).union(IndexSet(integersIn: 27...30))
        let expanded = layout.expanded(source: Self.source, revealed: revealed)
        #expect(expanded.rows.map(\.kind) == [
            .gap, .hunkHeader, .context, .removed, .added, .context,
            .expanded, .expanded, .expanded, .gap, .hunkHeader, .context, .removed, .added, .context,
            .expanded, .expanded, .expanded, .expanded,
        ])
        #expect(expanded.text(at: 6) == "line 7")
        #expect(expanded.lineNumbers(at: 6).old == 7)
        #expect(expanded.lineNumbers(at: 6).new == 7)
        #expect(expanded.lineNumbers(at: 9).old == nil)
        #expect(expanded.gaps[1] == DiffLayout.Gap(region: 1, lower: 10, upper: 24, followsHunk: true, precedesHunk: true))
        #expect(expanded.gaps.count == 2)  // 末段全部露出，尾部的折叠行消失
        #expect(expanded.text(at: 18) == "line 30")
        #expect(expanded.copyText(rows: 5...9) == " line 6\n line 7\n line 8\n line 9\n")
        // 补丁用的行位置不变：第二块的删除行仍是 (1, 1)。
        #expect(expanded.lineIDs(forRows: IndexSet(integer: 12)) == [GitDiffLineID(hunk: 1, line: 1)])
        #expect(expanded.rowRange(ofHunkAt: 11) == 10...14)
        #expect(expanded.rowRange(ofHunkAt: 6) == nil)
        #expect(expanded.hunkIndex(atRow: 6) == nil)
        // 选区换到新版式：按 (hunk, 行) 对过去，折叠 / 展开行丢掉。
        #expect(layout.remapSelection(IndexSet([0, 3, 9, 10]), to: expanded) == IndexSet([3, 12, 13]))
    }

    @Test("行号位数算上展开出来的行")
    func digitsIncludeExpanded() throws {
        let layout = try Self.layout()
        let source = DiffSourceLines(lines: (1...150).map { "l\($0)" })
        let expanded = layout.expanded(source: source, revealed: IndexSet(integersIn: 27...150))
        #expect(expanded.newNumberDigits == 3)
        #expect(layout.newNumberDigits == 2)
    }

    @Test("忽略空白：-w / -b 的版式禁止按行暂存，原因写明；不忽略时允许")
    func whitespaceBlocksStaging() throws {
        #expect(DiffLineStagingBlock.reason(whitespace: .none) == nil)
        #expect(DiffLineStagingBlock.reason(whitespace: .ignoreAll) == .ignoringWhitespace)
        #expect(DiffLineStagingBlock.reason(whitespace: .ignoreChange) == .ignoringWhitespace)
        #expect(try Self.layout(whitespace: .ignoreAll).lineStagingBlock == .ignoringWhitespace)
        #expect(try Self.layout().lineStagingBlock == nil)
        #expect(DiffLineStagingBlock.ignoringWhitespace.message.contains("忽略空白"))
        // 展开后选项不变。
        let expanded = try Self.layout(whitespace: .ignoreChange).expanded(source: Self.source, revealed: IndexSet(integer: 2))
        #expect(expanded.lineStagingBlock == .ignoringWhitespace)
    }

    @Test("全文切行：CRLF 保留 \\r、末尾换行不多出空行、不以换行结尾的最后一行照算")
    func sourceLines() {
        #expect(DiffSourceLines(data: Data("a\nb\n".utf8)).lines == ["a", "b"])
        #expect(DiffSourceLines(data: Data("a\r\nb".utf8)).lines == ["a\r", "b"])
        #expect(DiffSourceLines(data: Data()).lines == [])
        #expect(DiffSourceLines(data: Data("\n\n".utf8)).lines == ["", ""])
        #expect(DiffSourceLines(lines: ["x"]).line(0) == nil)
        #expect(DiffSourceLines(lines: ["x"]).line(1) == "x")
    }

    @Test("加载选项：改动文件可展开；新增 / 删除 / 未跟踪不可；空白模式随请求")
    func loaderOptions() throws {
        let file = try #require(try GitDiffParser.parse(Self.diff).first)
        let repository = URL(fileURLWithPath: "/tmp/r")
        var request = DiffLoader.Request(repository: repository, target: .workingTree, paths: ["f.txt"])
        #expect(DiffLoader.options(for: request, file: file) == DiffLayout.Options(expandable: true, whitespace: .none))
        request.whitespace = .ignoreAll
        #expect(DiffLoader.options(for: request, file: file).whitespace == .ignoreAll)
        request.target = .untracked(path: "f.txt")
        #expect(!DiffLoader.options(for: request, file: file).expandable)
        var added = file
        added.change = .added
        added.oldPath = nil
        #expect(!DiffLoader.options(for: DiffLoader.Request(repository: repository, target: .staged, paths: []), file: added).expandable)
    }

    @Test("新旧两侧从哪读：工作区 / 暂存区 / 提交 / 未跟踪 / 两点与三点比较；重命名旧侧用旧路径")
    func blobSides() {
        let renamed = GitFileDiff(oldPath: "old.png", newPath: "new.png", change: .renamed(similarity: 90), isBinary: true)
        #expect(DiffBlobSource.sides(for: .workingTree, file: renamed) == (.index("old.png"), .workingTree("new.png")))
        #expect(DiffBlobSource.sides(for: .staged, file: renamed) == (.revision("HEAD", "old.png"), .index("new.png")))
        #expect(DiffBlobSource.sides(for: .commit("abc"), file: renamed) == (.revision("abc^", "old.png"), .revision("abc", "new.png")))
        #expect(DiffBlobSource.sides(for: .untracked(path: "n.png"), file: GitFileDiff(oldPath: nil, newPath: "n.png", change: .added))
                == (nil, .workingTree("n.png")))
        let deleted = GitFileDiff(oldPath: "d.png", newPath: nil, change: .deleted)
        #expect(DiffBlobSource.sides(for: .staged, file: deleted) == (.revision("HEAD", "d.png"), nil))
        // 历史页多选比较：新 = head；两点旧 = base，三点旧 = 合并基础（读时再算）。
        #expect(DiffBlobSource.sides(for: .compare(base: "b", head: "h", threeDot: false), file: renamed)
                == (.revision("b", "old.png"), .revision("h", "new.png")))
        #expect(DiffBlobSource.sides(for: .compare(base: "b", head: "h", threeDot: true), file: renamed)
                == (.mergeBase("b", "h", "old.png"), .revision("h", "new.png")))
        #expect(DiffBlobSource.sides(for: .compare(base: "b", head: "h", threeDot: true), file: deleted) == (.mergeBase("b", "h", "d.png"), nil))
    }

    @Test("偏好：缺键时的默认值；改了写进（私有）defaults，重建后读回；坏值退回默认")
    func preferencesPersist() throws {
        let suite = "uGitTests.diffPrefs.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let fresh = DiffPreferences(defaults: defaults)
        #expect(fresh.viewMode == .unified)
        #expect(fresh.whitespace == .none)
        #expect(fresh.imageMode == .twoUp)
        #expect(fresh.syntaxHighlighting)
        fresh.viewMode = .split
        fresh.whitespace = .ignoreChange
        fresh.imageMode = .onionSkin
        fresh.syntaxHighlighting = false
        let reread = DiffPreferences(defaults: defaults)
        #expect(reread.viewMode == .split)
        #expect(reread.whitespace == .ignoreChange)
        #expect(reread.imageMode == .onionSkin)
        #expect(!reread.syntaxHighlighting)
        #expect(defaults.string(forKey: DefaultsKey.diffWhitespace) == "ignoreChange")
        defaults.set("bogus", forKey: DefaultsKey.diffViewMode)
        #expect(DiffPreferences(defaults: defaults).viewMode == .unified)
        // 新建的 diff 区按偏好里的空白模式起步。
        #expect(DiffSlot(preferences: reread).whitespace == .ignoreChange)
    }
}
