import Foundation
import Testing
import GitKit
@testable import uGit

@Suite("diff 版式")
struct DiffLayoutTests {
    private static let sample = """
    diff --git a/a.txt b/a.txt
    index 1111111..2222222 100644
    --- a/a.txt
    +++ b/a.txt
    @@ -1,3 +1,3 @@ section
     keep
    -old\tvalue
    +new\tvalue
     tail
    @@ -98,2 +98,3 @@
     ctx
    +added
     end

    """

    @Test("行展开：hunk 头 + 各行，计数与行号位数")
    func rows() throws {
        let file = try #require(try GitDiffParser.parse(Self.sample).first)
        let layout = DiffLayout(file: file)
        #expect(layout.rows.map(\.kind) == [.hunkHeader, .context, .removed, .added, .context, .hunkHeader, .context, .added, .context])
        #expect(layout.addedCount == 2)
        #expect(layout.removedCount == 1)
        #expect(layout.oldNumberDigits == 3)  // 98 + 2 = 100
        #expect(layout.newNumberDigits == 3)
        #expect(layout.text(at: 0) == "@@ -1,3 +1,3 @@ section")
        #expect(layout.text(at: 2) == "old\tvalue")
        #expect(layout.line(at: 0) == nil)
        #expect(layout.line(at: 3)?.newLineNumber == 2)
    }

    @Test("列宽：制表符跳到 4 列，CJK 按 2 列")
    func columns() {
        #expect(DiffLayout.columns(of: "") == 0)
        #expect(DiffLayout.columns(of: "abc") == 3)
        #expect(DiffLayout.columns(of: "\tx") == 5)
        #expect(DiffLayout.columns(of: "ab\tx") == 5)
        #expect(DiffLayout.columns(of: "中文") == 4)
        #expect(DiffLayout.columns(of: "é") == 1)
        #expect(DiffLayout.expandingTabs("ab\tx") == "ab  x")
        #expect(DiffLayout.expandingTabs("中\tx") == "中  x")
        #expect(DiffLayout.columns(of: DiffLayout.expandingTabs("a\tb\tc")) == DiffLayout.columns(of: "a\tb\tc"))
    }

    @Test("复制文本带前缀")
    func copyText() throws {
        let layout = DiffLayout(file: try #require(try GitDiffParser.parse(Self.sample).first))
        #expect(layout.copyText(rows: 1...3) == " keep\n-old\tvalue\n+new\tvalue\n")
    }

    @Test("几何：行号 ↔ y、可见行区间、夹紧")
    func geometry() {
        let geometry = DiffGeometry(lineHeight: 20, topInset: 6, bottomInset: 12)
        #expect(geometry.y(forRow: 0) == 6)
        #expect(geometry.y(forRow: 10) == 206)
        #expect(geometry.contentHeight(rowCount: 100) == 2018)
        #expect(geometry.row(atY: 0, rowCount: 100) == 0)
        #expect(geometry.row(atY: 25, rowCount: 100) == 0)
        #expect(geometry.row(atY: 26, rowCount: 100) == 1)
        #expect(geometry.row(atY: 99_999, rowCount: 100) == 99)
        #expect(geometry.rows(intersecting: 0, 50, rowCount: 100) == 0..<3)
        #expect(geometry.rows(intersecting: 1990, 3000, rowCount: 100) == 99..<100)
        #expect(geometry.rows(intersecting: 0, 50, rowCount: 0).isEmpty)
        // 默认首行贴着凹槽顶边（不在首个折叠行 / hunk 头上方留一条没底色的缝）。
        #expect(DiffGeometry(lineHeight: 20).y(forRow: 0) == 0)
    }

    @Test("占位：二进制、仅模式、仅重命名、过大")
    func placeholders() throws {
        let binary = "diff --git a/i.png b/i.png\nindex 1..2 100644\nBinary files a/i.png and b/i.png differ\n"
        guard case .binary = try DiffLoader.content(for: Data(binary.utf8), force: false) else { Issue.record("binary"); return }

        let mode = "diff --git a/s.sh b/s.sh\nold mode 100644\nnew mode 100755\n"
        guard case .modeChanged(let old, let new) = try DiffLoader.content(for: Data(mode.utf8), force: false) else { Issue.record("mode"); return }
        #expect(old == "100644" && new == "100755")

        let rename = "diff --git a/a b/b\nsimilarity index 100%\nrename from a\nrename to b\n"
        guard case .renamed(let from, let to) = try DiffLoader.content(for: Data(rename.utf8), force: false) else { Issue.record("rename"); return }
        #expect(from == "a" && to == "b")

        guard case .empty = try DiffLoader.content(for: Data(), force: false) else { Issue.record("empty"); return }

        let big = Data(repeating: 0x0A, count: DiffLoader.maxLines + 1)
        guard case .tooLarge(let bytes, let lines) = try DiffLoader.content(for: big, force: false) else { Issue.record("large"); return }
        #expect(bytes == DiffLoader.maxLines + 1)
        #expect(lines == DiffLoader.maxLines + 1)
        // force 时不再拦截（这份数据解析出来没有文件）。
        guard case .empty = try DiffLoader.content(for: big, force: true) else { Issue.record("forced"); return }
    }

    /// 性能：10 万行的 diff（解析后的模型）构建版式要足够快。Debug（-Onone）下测，Release 只会更快。
    @Test("性能：10 万行 diff 构建版式")
    func performance() throws {
        var lines: [GitDiffLine] = []
        lines.reserveCapacity(100_000)
        for index in 0..<100_000 {
            let text = "    let value\(index) = compute(\(index), \"中文注释\")\t// line \(index)"
            switch index % 3 {
            case 0: lines.append(GitDiffLine(kind: .context, text: text, oldLineNumber: index, newLineNumber: index))
            case 1: lines.append(GitDiffLine(kind: .added, text: text, oldLineNumber: nil, newLineNumber: index))
            default: lines.append(GitDiffLine(kind: .removed, text: text, oldLineNumber: index, newLineNumber: nil))
            }
        }
        let hunks = stride(from: 0, to: lines.count, by: 1_000).map { start in
            GitDiffHunk(oldStart: start, oldCount: 0, newStart: start, newCount: 0, lines: Array(lines[start..<min(start + 1_000, lines.count)]))
        }
        let file = GitFileDiff(oldPath: "big.swift", newPath: "big.swift", change: .modified, hunks: hunks)

        let clock = ContinuousClock()
        var layout: DiffLayout?
        let elapsed = clock.measure { layout = DiffLayout(file: file) }
        let built = try #require(layout)
        #expect(built.rowCount == 100_100)
        #expect(built.maxColumns > 40)

        // 版式之后的几何查询（滚动时每帧做的事）是 O(1)。
        let geometry = DiffGeometry(lineHeight: 19)
        let lookups = clock.measure {
            for y in stride(from: CGFloat(0), to: geometry.contentHeight(rowCount: built.rowCount), by: 700) {
                _ = geometry.rows(intersecting: y, y + 700, rowCount: built.rowCount)
            }
        }
        print("DiffLayout 100k rows: build \(elapsed), \(Int(geometry.contentHeight(rowCount: built.rowCount) / 700)) range lookups \(lookups)")
        #expect(elapsed < .seconds(2), "构建 10 万行版式用了 \(elapsed)")
        #expect(lookups < .milliseconds(50))
    }

    @Test("制表符宽度（设置 › Git › Diff）：版式的列宽、显示文本按选项展开；偏好缺键 / 坏值退回 4，改了读回")
    func tabWidth() throws {
        #expect(DiffLayout.columns(of: "\tx", tabWidth: 2) == 3)
        #expect(DiffLayout.columns(of: "\tx", tabWidth: 8) == 9)
        #expect(DiffLayout.columns(of: "abc\tx", tabWidth: 2) == 5)
        #expect(DiffLayout.expandingTabs("a\tb", tabWidth: 8) == "a       b")
        #expect(DiffLayout.columns(of: DiffLayout.expandingTabs("a\tb\tc", tabWidth: 2), tabWidth: 2)
                == DiffLayout.columns(of: "a\tb\tc", tabWidth: 2))

        let file = try #require(try GitDiffParser.parse(Self.sample).first)
        let four = DiffLayout(file: file)
        let eight = DiffLayout(file: file, options: DiffLayout.Options(tabWidth: 8))
        #expect(four.displayText(at: 2) == "old value")
        #expect(eight.displayText(at: 2) == "old     value")
        // 换宽度重排版：行、展开状态不变，id 换新（绘制层据此重画）。
        let two = eight.relaid(options: DiffLayout.Options(tabWidth: 2))
        #expect(two.displayText(at: 2) == "old value")
        #expect(two.rows == eight.rows)
        #expect(two.id != eight.id)

        let suite = "uGitTests.diffTabWidth.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        #expect(DiffPreferences(defaults: defaults).tabWidth == 4)
        defaults.set(3, forKey: DefaultsKey.diffTabWidth)
        #expect(DiffPreferences(defaults: defaults).tabWidth == 4)
        let preferences = DiffPreferences(defaults: defaults)
        preferences.tabWidth = 8
        #expect(DiffPreferences(defaults: defaults).tabWidth == 8)
        #expect(defaults.integer(forKey: DefaultsKey.diffTabWidth) == 8)
    }

    @Test("制表符宽度：diff 区就地重排版，不重跑 git；储藏页的单文件 diff 按偏好的宽度建版式")
    @MainActor
    func slotTabWidth() async throws {
        let suite = "uGitTests.diffTabWidthSlot.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let preferences = DiffPreferences(defaults: defaults)
        preferences.tabWidth = 2
        let slot = DiffSlot(preferences: preferences)
        #expect(slot.tabWidth == 2)
        let file = try #require(try GitDiffParser.parse(Self.sample).first)
        slot.show(DiffLoader.content(for: file, options: DiffLayout.Options(tabWidth: slot.tabWidth)))
        #expect(slot.state.textLayout?.displayText(at: 2) == "old value")
        slot.setTabWidth(8)
        let relaid = await UIProbe.waitUntil { slot.state.textLayout?.options.tabWidth == 8 }
        #expect(relaid)
        #expect(slot.state.textLayout?.displayText(at: 2) == "old     value")
    }
}
