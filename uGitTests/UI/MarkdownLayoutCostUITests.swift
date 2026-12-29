import AppKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// 长正文的排版开销（结构判据，不卡毫秒）：点开 Renovate 那种几十 KB 的 PR 曾要等半秒多才出详情。
    @Suite("Markdown 长正文：懒加载、表格一个宿主、窄宽度不真排版")
    struct MarkdownLayoutCost {
        /// 200 段带链接的段落 + 一张 10 行的表：形状同 Renovate 的依赖更新 PR。
        static let longBody: String = {
            let table = (["| Package | Change | Type |", "|---|---|---|"]
                + (0..<10).map { "| [pkg\($0)](https://e.test/\($0)) | [`1.\($0)` → `1.\($0 + 1)`](https://e.test/d/\($0)) | patch |" })
                .joined(separator: "\n")
            let paragraphs = (0..<200).map { "Release note \($0): fixed [issue #\($0)](https://e.test/i/\($0)) and improved things." }
            return ([table] + paragraphs).joined(separator: "\n\n")
        }()

        @Test("PR 详情同款 LazyVStack 里只建看得见的块：200 段的正文首屏只有表格加少量段落的文字视图")
        func lazyBlocksBuildOnlyVisible() async throws {
            let view = LazyScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    MarkdownBlocks(markdown: Self.longBody, firstBlockSpacing: 20)
                }
                .padding(20)
            }
            let window = await UIProbe.mount(view, size: NSSize(width: 820, height: 600))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitUntil { !UIProbe.views(of: MarkdownTableNSView.self, in: window.contentView!).isEmpty })
            let paragraphs = UIProbe.views(of: MarkdownNSTextView.self, in: window.contentView!)
                .filter { $0.string.hasPrefix("Release note") }
            #expect(!paragraphs.isEmpty, "首屏应该有段落")
            #expect(paragraphs.count < 60, "200 段只该建首屏附近的：实际 \(paragraphs.count)")
        }

        @Test("表格整张一个 AppKit 视图：单元格同列左对齐、表头下有分隔线，链接照常带 .link")
        func tableIsOneHost() async throws {
            let markdown = """
            | Package | Change |
            |---|---|
            | [a](https://e.test/a) | short |
            | b | a much longer change description |
            """
            let window = await UIProbe.mount(MarkdownView(markdown: markdown).padding(20).frame(width: 600),
                                              size: NSSize(width: 700, height: 300))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitUntil { !UIProbe.views(of: MarkdownTableNSView.self, in: window.contentView!).isEmpty })
            let tables = UIProbe.views(of: MarkdownTableNSView.self, in: window.contentView!)
            #expect(tables.count == 1)
            let table = try #require(tables.first)
            #expect(table.cells.map(\.count) == [2, 2, 2])
            let columnX = (0..<2).map { c in Set(table.cells.map { $0[c].frame.minX }) }
            #expect(columnX.allSatisfy { $0.count == 1 }, "同一列的单元格左边对齐：\(columnX)")
            #expect(table.cells[1][1].frame.minX > table.cells[2][0].frame.maxX, "第二列在第一列最宽单元格右边")
            #expect(table.cells[1][0].link(at: 0) == URL(string: "https://e.test/a"))
            #expect(table.cells[0][0].frame.maxY < table.cells[1][0].frame.minY, "表头在数据行上面")
            #expect(table.contentSize.width >= table.cells[0].last!.frame.maxX)
        }

        @Test("量尺寸：建议宽度不比自然宽度窄时按单行；极窄宽度（SwiftUI 探最小尺寸）不按每字断行去量；真折行时变高")
        func fittingSizeShortcuts() {
            let view = MarkdownNSTextView()
            view.apply(.init(source: "a fairly long sentence that wraps when narrow", style: .paragraph(dimmed: false), linkColor: .systemBlue))
            let natural = view.fittingSize(width: nil)
            #expect(view.fittingSize(width: natural.width + 100) == CGSize(width: natural.width + 100, height: natural.height))
            #expect(view.fittingSize(width: 1).height == natural.height, "极窄宽度不真排版")
            #expect(view.fittingSize(width: 0).height == natural.height)
            #expect(view.fittingSize(width: 80).height > natural.height, "真折行时变高")
            #expect(view.fittingSize(width: 80) == view.fittingSize(width: 80.4), "同一整数宽度复用缓存")
        }
    }
}
