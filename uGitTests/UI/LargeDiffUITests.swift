import AppKit
import Foundation
import GitKit
import Testing
@testable import uGit

extension UITests {
    /// 大文件：超过阈值先显示占位，按「仍然显示」后真的加载并挂上自绘 diff 视图。
    @Suite("大文件 diff")
    struct LargeDiff {
        @Test("21 万行的未跟踪文件：先是占位，按「仍然显示」后渲染全文")
        func tooLargeThenShowAnyway() async throws {
            let fixture = try UIFixture()
            let repository = try await fixture.makeRepository("big")
            // 每行 16–21 字节，约 3.9 MB / 21 万行：没超 5 MB，靠行数（> 20 万）触发占位。
            var text = ""
            text.reserveCapacity(4_500_000)
            for index in 0..<210_000 { text += "pkg-\(index)@^1.0.0:\n" }
            try text.write(to: repository.appendingPathComponent("yarn.lock"), atomically: true, encoding: .utf8)

            let slot = DiffSlot()
            let client = fixture.environment.client
            slot.load(DiffLoader.Request(repository: repository, target: .untracked(path: "yarn.lock"), paths: ["yarn.lock"]), client: client)
            #expect(await UIProbe.waitUntil(timeout: .seconds(30)) { !slot.isLoading })
            guard case .loaded(.tooLarge(let bytes, let lines)) = slot.state else {
                Issue.record("应先显示占位：\(slot.state)")
                return
            }
            #expect(lines > DiffLoader.maxLines)
            #expect(bytes < DiffLoader.maxBytes)

            let window = await UIProbe.mount(DiffContentView(slot: slot, onForceLoad: { slot.forceLoad(client: client) }),
                                             size: NSSize(width: 900, height: 600))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            #expect(UIProbe.views(of: DiffContainerView.self, in: content).isEmpty)
            #expect(UIProbe.nodes(in: window).contains { $0.label.hasPrefix("文件过大") })

            let showAnyway = try #require(UIProbe.button("仍然显示", in: window))
            #expect(showAnyway.press())

            #expect(await UIProbe.waitUntil(timeout: .seconds(60)) {
                if case .loaded(.text) = slot.state { return !slot.isLoading }
                return false
            })
            guard case .loaded(.text(let layout)) = slot.state else {
                Issue.record("仍然显示后应是文本：\(slot.state)")
                return
            }
            // 1 个 hunk 头 + 21 万行新增。
            #expect(layout.rowCount == 210_001)
            #expect(await UIProbe.waitUntil { !UIProbe.views(of: DiffContainerView.self, in: content).isEmpty })
            let diffView = try #require(UIProbe.views(of: DiffContainerView.self, in: content).first)
            #expect(diffView.document.layout?.rowCount == layout.rowCount)
            #expect(diffView.document.frame.height >= diffView.document.geometry.contentHeight(rowCount: layout.rowCount))
        }
    }
}
