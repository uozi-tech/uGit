import AppKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 贴内容高的 AppKit 块：高度跟着宽度和内容变，而且量完就停，不会和窗口布局来回触发（会让 AppKit 抛异常）。
    @Suite("AppKitBlock")
    struct AppKitBlockSizing {
        private final class Note: BlockView {
            let label = UDLabel(String(repeating: "一段会折行的说明 some wrapping text ", count: 6), style: .note)

            init() {
                super.init(frame: .zero)
                pin(UDDialogStack.row([label, UDButtonView("撤销", style: .secondary, height: 28)]), inset: 8)
            }

            @available(*, unavailable)
            required init?(coder: NSCoder) { fatalError() }

            func set(_ text: String) {
                label.text = text
                heightChanged()
            }
        }

        @Test("页面保活着但切走时，铺进去的 AppKit 内容整块藏起来（不占光标和悬停），切回来再显示")
        func hidesWithScreen() async throws {
            struct Page: View {
                let hidden: DialogState<Bool>
                var body: some View {
                    VStack { AppKitPane { PlaceholderView(symbol: "tray", title: "空") }; AppKitBlock(make: { Note() }) }
                        .environment(\.appKitScreenHidden, hidden.value)
                }
            }
            let hidden = DialogState(false)
            let window = await UIProbe.mount(Page(hidden: hidden), size: NSSize(width: 500, height: 400))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            // 机器忙时 SwiftUI 要晚一两轮才把视图铺进来。
            #expect(await UIProbe.waitUntil { !UIProbe.views(of: PlaceholderView.self, in: content).isEmpty && !UIProbe.views(of: Note.self, in: content).isEmpty })
            let pane = try #require(UIProbe.views(of: PlaceholderView.self, in: content).first), note = try #require(UIProbe.views(of: Note.self, in: content).first)
            #expect(!pane.isHidden && !note.isHidden)
            try await Task.sleep(for: .milliseconds(200))
            let settled = note.measureCount, height = note.frame.height
            hidden.value = true
            #expect(await UIProbe.waitUntil { pane.isHidden && note.isHidden })
            // 切走时不量；藏着的时候内容变了，切回来才量，高度是新的。
            note.set("一行")
            try await Task.sleep(for: .milliseconds(200))
            #expect(note.measureCount == settled, "切走的页还在量高度：\(settled) 到 \(note.measureCount)")
            hidden.value = false
            #expect(await UIProbe.waitUntil { !pane.isHidden && !note.isHidden })
            #expect(await UIProbe.waitUntil { note.frame.height < height - 5 }, "切回来还是旧高度：\(height)，\(note.frame.height)")
        }

        @Test("铺满的 AppKit 面板里约束怎么变，外面都不重新量（列表滚动时每一行换位置都算一次）")
        func paneIsolatesConstraintChanges() async throws {
            final class Count: @unchecked Sendable { nonisolated(unsafe) var value = 0 }
            struct Counting: Layout {
                let count: Count
                func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
                    count.value += 1
                    return subviews[0].sizeThatFits(proposal)
                }
                func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
                    count.value += 1
                    subviews[0].place(at: bounds.origin, proposal: .init(bounds.size))
                }
            }
            final class Pane: NSView {
                lazy var row = subviews[0].topAnchor.constraint(equalTo: topAnchor)
            }
            let count = Count()
            let window = await UIProbe.mount(Counting(count: count) {
                AppKitPane {
                    let pane = Pane(), child = NSView()
                    child.translatesAutoresizingMaskIntoConstraints = false
                    pane.addSubview(child)
                    NSLayoutConstraint.activate([pane.row, child.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
                                                 child.widthAnchor.constraint(equalToConstant: 20), child.heightAnchor.constraint(equalToConstant: 20)])
                    return pane
                }
            }, size: NSSize(width: 400, height: 300))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { UIProbe.views(of: Pane.self, in: content).first?.frame.width == 400 })
            let pane = try #require(UIProbe.views(of: Pane.self, in: content).first)
            try await Task.sleep(for: .milliseconds(300))
            let settled = count.value
            for step in 1...10 {
                pane.row.constant = CGFloat(step)
                window.layoutIfNeeded()
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect(pane.subviews[0].frame.height == 20)
            #expect(count.value == settled, "外面跟着重新量了 \(count.value - settled) 次")
        }

        @Test("高度跟着宽度和内容变；停下来之后不再重新量")
        func settles() async throws {
            let window = await UIProbe.mount(VStack(spacing: 0) { Color.clear; AppKitBlock(make: { Note() }) }, size: NSSize(width: 800, height: 400))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            let note = try #require(UIProbe.views(of: Note.self, in: content).first)
            #expect(await UIProbe.waitUntil { note.frame.width == 800 && note.frame.height > 0 })
            let wide = note.frame.height

            window.setContentSize(NSSize(width: 300, height: 400))
            #expect(await UIProbe.waitUntil { note.frame.width == 300 && note.frame.height > wide + 15 }, "变窄后没有变高：\(note.frame)")
            note.set("短")
            #expect(await UIProbe.waitUntil { note.frame.height <= wide }, "内容变短后没有变矮：\(note.frame)")

            await UIProbe.settle(200)
            let settled = note.measureCount
            for _ in 0..<5 {
                content.needsLayout = true
                await UIProbe.settle(40)
            }
            #expect(note.measureCount == settled, "什么都没变还在重新量：\(settled) 到 \(note.measureCount)")
            #expect(settled < 40, "量得太多：\(settled)")
        }
    }
}
