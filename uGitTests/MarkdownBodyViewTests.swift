import AppKit
import Testing
@testable import uGit

@Suite("Markdown 正文视图")
@MainActor
struct MarkdownBodyViewTests {
    private let blocks = """
    ## 标题

    正文 **一**。

    | a | b |
    | --- | --- |
    | 1 | 2 |

    > 引用
    >
    > - [ ] 待办

    - [x] 做完了
    """

    @Test("边写边排：前面没变的块留着原来的视图，只更新最后一块")
    func streamingKeepsSettledBlocks() {
        let view = MarkdownBodyView()
        view.show(blocks, onOpen: nil)
        let before = view.subviews
        view.show(blocks + "\n\n最后一段", onOpen: nil)
        #expect(Array(view.subviews.prefix(before.count)) == before)
        #expect(view.subviews.count == before.count + 1)
        let last = view.subviews.last
        let height = view.height(width: 300)
        view.show(blocks + "\n\n最后一段又长了一截，" + String(repeating: "一直写下去，", count: 20), onOpen: nil)
        #expect(view.subviews.last === last, "同一段文字就地更新")
        #expect(view.height(width: 300) > height)
    }

    @Test("宽窄都不越界、块不重叠；变窄时变高")
    func blocksStackAtAnyWidth() {
        let view = MarkdownBodyView()
        view.show(blocks + "\n\n" + String(repeating: "长长的一段文字。", count: 30), onOpen: nil)
        var heights: [CGFloat] = []
        for width in [900.0, 420, 240] {
            let height = view.height(width: width)
            view.frame = NSRect(x: 0, y: 0, width: width, height: height)
            view.layoutSubtreeIfNeeded()
            let frames = view.subviews.map(\.frame)
            #expect(frames.allSatisfy { $0.maxX <= width + 0.5 && $0.height > 0 })
            for (upper, lower) in zip(frames, frames.dropFirst()) { #expect(upper.maxY < lower.minY) }
            #expect(abs((frames.last?.maxY ?? 0) - height) < 0.5)
            heights.append(height)
        }
        #expect(heights == heights.sorted())
        #expect(heights[0] < heights[2])
    }

    @Test("能不能勾随时可以切换，引用里的也跟着变")
    func togglingTasksUpdatesInPlace() {
        let view = MarkdownBodyView()
        view.show(blocks, onOpen: nil)
        func boxes() -> [MarkdownTaskBox] { UIProbe.views(of: MarkdownTaskBox.self, in: view) }
        #expect(boxes().map { $0.accessibilityRole() } == [.image, .image])
        var toggled: [Int] = []
        view.show(blocks, onOpen: nil, onToggleTask: { toggled.append($0) })
        #expect(boxes().count == 2)
        for box in boxes() { #expect(box.accessibilityPerformPress()) }
        #expect(toggled.sorted() == [0, 1])
    }
}
