import AppKit
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    @Suite("更改页：列表不留白")
    struct ChangesBlankList {
        private let size = NSSize(width: 1200, height: 720)

        @Test("藏在别的页时改动从无到有，切回更改页行要画出来")
        func appearWhileHidden() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("blank")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            let model = fixture.makeWindowModel()
            model.open(path: url.path)
            let repository = try #require(model.repository)
            #expect(await UIProbe.waitUntil { repository.status != nil })
            let window = await UIProbe.mount(MainWindowView(window: model).environment(HostingServices.live(isRunningTests: true)), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }
            await UIProbe.settle(300)

            model.selectSection(.history)
            await UIProbe.settle(300)
            for index in 0..<4 {
                try "x\(index)\n".write(to: url.appendingPathComponent("n\(index).txt"), atomically: true, encoding: .utf8)
            }
            repository.refreshNow()
            #expect(await UIProbe.waitUntil { repository.changes.totalCount == 4 })
            await UIProbe.settle(300)
            model.selectSection(.changes)
            let row = await UIProbe.waitForNode(in: window, timeout: .seconds(5)) { $0.identifier.hasPrefix("change-row:") }
            #expect(row != nil, "切回更改页后文件行没画出来")
        }

        @Test("滚到底后文件骤减到 4 个，行要画出来")
        func shrinkWhileScrolled() async throws {
            let fixture = try UIFixture()
            let model = try await UITests.Changes.makeRepository(fixture, files: 120)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 520))
            defer { UIProbe.close(window) }
            for _ in 0...119 { await UIProbe.keyDown(UIProbe.Key.down, in: window) }
            await UIProbe.settle(300)
            for index in 4..<120 {
                try FileManager.default.removeItem(at: model.root.appendingPathComponent(String(format: "f%03d.txt", index)))
            }
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 4 })
            await UIProbe.settle(500)
            let row = await UIProbe.waitForNode(in: window, timeout: .seconds(5)) { $0.identifier == UITests.Changes.rowID(0) }
            #expect(row != nil, "文件骤减后行没画出来")
        }
        @Test("外部 git commit 掉一批已暂存文件、剩 4 个未暂存：列表滚在下面时行也要画出来")
        func externalCommitWhileScrolled() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("ext")
            var initial: [String: String] = [:]
            for index in 0..<4 { initial[String(format: "m%d.txt", index)] = "a\n" }
            try await fixture.commit(initial, message: "init", in: url)
            for index in 0..<4 {
                try "b\n".write(to: url.appendingPathComponent(String(format: "m%d.txt", index)), atomically: true, encoding: .utf8)
            }
            for index in 0..<120 {
                try "s\(index)\n".write(to: url.appendingPathComponent(String(format: "s%03d.txt", index)), atomically: true, encoding: .utf8)
            }
            try await fixture.git("add", "--", ".", ":!m*.txt", in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 124 })
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 520))
            defer { UIProbe.close(window) }
            await UIProbe.settle(300)

            // 鼠标滚轮式滚到中下部（不经选中）。
            let list = try UITests.Changes.listScrollView(in: window)
            for y in stride(from: 0, through: 2400, by: 200) {
                list.contentView.scroll(to: NSPoint(x: 0, y: y))
                list.reflectScrolledClipView(list.contentView)
                await UIProbe.settle(30)
            }
            await UIProbe.settle(300)
            let before = list.contentView.bounds.origin.y

            try await fixture.git("commit", "-m", "batch", in: url)
            // 不手动刷新：等 FSEvents 触发。
            #expect(await UIProbe.waitUntil(timeout: .seconds(15)) { model.changes.totalCount == 4 })
            await UIProbe.settle(800)
            let after = try UITests.Changes.listScrollView(in: window)
            let row = await UIProbe.waitForNode(in: window, timeout: .seconds(3)) { $0.identifier.hasPrefix("change-row:") }
            #expect(row != nil, "外部提交后文件行没画出来")
            // 画面上真的有字：四行文件每一行里都要有深色（文字）像素。
            let rep = await UIProbe.render(after, appearance: .aqua)
            let table = try #require(after.documentView as? NativeListTable)
            let scale = CGFloat(rep.pixelsWide) / after.bounds.width
            let files = (0..<table.numberOfRows).filter { (table.view(atColumn: 0, row: $0, makeIfNecessary: false) as? NativeListCell)?.content != nil }
            #expect(files.count == 4)
            for row in files {
                let rect = after.convert(table.rect(ofRow: row), from: table)
                var ink = 0
                for y in Int(rect.minY * scale)..<Int(rect.maxY * scale) {
                    for x in Int(rect.minX * scale)..<Int(rect.maxX * scale) {
                        guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB), color.alphaComponent > 0.5 else { continue }
                        if UIProbe.relativeLuminance(color) < 0.2 { ink += 1 }
                    }
                }
                #expect(ink > 20, "第 \(row) 行没画出文字（\(ink) 个深色像素）")
            }
        }

        @Test("↓ 要滚去的那一行在视图更新前就被刷新拿掉：列表不留白")
        func scrollTargetRemovedBeforeViewUpdate() async throws {
            let fixture = try UIFixture()
            let model = try await UITests.Changes.makeRepository(fixture, files: 120)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 520))
            defer { UIProbe.close(window) }
            await UIProbe.settle(300)
            let entries = try #require(model.status?.entries)
            let kept = Array(entries.sorted { $0.path < $1.path }.prefix(4))
            for index in 4..<120 {
                try FileManager.default.removeItem(at: model.root.appendingPathComponent(String(format: "f%03d.txt", index)))
            }
            // 同一轮主线程里：键盘把选中移到最后一行（请求滚到它），紧接着 status 落地、这一行没了。
            model.changes.moveSelection(by: 1000, repository: model.root, client: model.client)
            model.changes.update(entries: kept, repository: model.root, client: model.client)
            #expect(await UIProbe.waitUntil { model.status?.entries.count == 4 })
            await UIProbe.settle(800)
            let list = try UITests.Changes.listScrollView(in: window)
            let rows = UIProbe.nodes(in: window).filter { $0.identifier.hasPrefix("change-row:") }.count
            #expect(rows == 4, "滚动目标消失后只画出 \(rows) 行（y=\(list.contentView.bounds.origin.y)，文档高 \(list.documentView?.frame.height ?? -1)）")
        }

        // MARK: - 显示器休眠 / 唤醒（换屏、缩放倍率变化、窗口不可见）期间内容变化

        /// 能改缩放倍率的测试窗口：显示器休眠 / 唤醒、外接屏断开重连时，窗口的 `backingScaleFactor` 会变（2 → 1 → 2），
        /// AppKit 给每个视图发 `viewDidChangeBackingProperties`，SwiftUI 据此换 `displayScale` 重排。
        private final class ScaleWindow: NSWindow {
            var scale: CGFloat = 2
            override var backingScaleFactor: CGFloat { scale }
            override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
            override var mouseLocationOutsideOfEventStream: NSPoint { UIProbe.mouseBlindOrigin }

            func setScale(_ value: CGFloat) {
                scale = value
                func notify(_ view: NSView) {
                    view.viewDidChangeBackingProperties()
                    view.subviews.forEach(notify)
                }
                if let contentView { notify(contentView) }
                NotificationCenter.default.post(name: NSWindow.didChangeBackingPropertiesNotification, object: self)
                NotificationCenter.default.post(name: NSWindow.didChangeScreenNotification, object: self)
                NotificationCenter.default.post(name: NSApplication.didChangeScreenParametersNotification, object: NSApp)
            }
        }

        enum DisplayVariant: String, CaseIterable, CustomTestStringConvertible {
            /// 对照：不休眠，只是滚下去后骤减。
            case control
            /// 缩放倍率掉到 1 的那段时间里内容骤减，之后恢复。
            case shrinkWhileScaleDropped
            /// 窗口收起（不可见）期间内容骤减，之后放回。
            case shrinkWhileOrderedOut
            /// 窗口收起 + 倍率掉到 1 期间内容骤减，之后都恢复（最接近休眠 → 唤醒）。
            case shrinkWhileAsleep
            /// 「休眠」期间内容从 4 个涨到 124 个，「唤醒」之后再骤减回 4 个。
            case growAsleepThenShrinkAwake

            var testDescription: String { rawValue }
        }

        @Test("显示器休眠 / 唤醒前后内容变化：剩下的行要画出来", arguments: DisplayVariant.allCases)
        func contentChangesAcrossDisplaySleep(_ variant: DisplayVariant) async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("sleep")
            var initial: [String: String] = [:]
            for index in 0..<4 { initial[String(format: "m%d.txt", index)] = "a\n" }
            try await fixture.commit(initial, message: "init", in: url)
            for index in 0..<4 {
                try "b\n".write(to: url.appendingPathComponent(String(format: "m%d.txt", index)), atomically: true, encoding: .utf8)
            }
            func addStaged() async throws {
                for index in 0..<120 {
                    try "s\(index)\n".write(to: url.appendingPathComponent(String(format: "dir%d/s%03d.txt", index % 7, index)),
                                             atomically: true, encoding: .utf8)
                }
                try await fixture.git("add", "--", ".", ":!m*.txt", in: url)
            }
            for index in 0..<7 {
                try FileManager.default.createDirectory(at: url.appendingPathComponent("dir\(index)"), withIntermediateDirectories: true)
            }
            if variant != .growAsleepThenShrinkAwake { try await addStaged() }
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            let startCount = variant == .growAsleepThenShrinkAwake ? 4 : 124
            #expect(await UIProbe.waitUntil { model.changes.totalCount == startCount })

            UIProbe.enableAccessibilityTree()
            let window = ScaleWindow(contentRect: NSRect(origin: UIProbe.offScreenOrigin, size: NSSize(width: 1000, height: 900)),
                                     styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: ChangesView(repository: model))
            window.makeKeyAndOrderFront(nil)
            defer { UIProbe.close(window) }
            await UIProbe.settle(400)

            func scrollDown() async throws {
                let list = try UITests.Changes.listScrollView(in: window)
                for y in stride(from: 0, through: 1800, by: 300) {
                    list.contentView.scroll(to: NSPoint(x: 0, y: y))
                    list.reflectScrolledClipView(list.contentView)
                    await UIProbe.settle(30)
                }
                await UIProbe.settle(300)
            }
            func sleepDisplay() async {
                guard variant != .control else { return }
                if variant != .shrinkWhileScaleDropped { window.orderOut(nil) }
                if variant != .shrinkWhileOrderedOut { window.setScale(1) }
                await UIProbe.settle(300)
            }
            func wakeDisplay() async {
                guard variant != .control else { return }
                if variant != .shrinkWhileOrderedOut { window.setScale(2) }
                if variant != .shrinkWhileScaleDropped { window.orderFront(nil) }
                await UIProbe.settle(500)
            }
            func commitBatch() async throws {
                try await fixture.git("commit", "-m", "batch", in: url)
                #expect(await UIProbe.waitUntil(timeout: .seconds(15)) { model.changes.totalCount == 4 })
                await UIProbe.settle(600)
            }

            if variant == .growAsleepThenShrinkAwake {
                await sleepDisplay()
                try await addStaged()
                #expect(await UIProbe.waitUntil(timeout: .seconds(15)) { model.changes.totalCount == 124 })
                await UIProbe.settle(600)
                await wakeDisplay()
                try await scrollDown()
                try await commitBatch()
            } else {
                try await scrollDown()
                await sleepDisplay()
                try await commitBatch()
                await wakeDisplay()
            }

            let list = try UITests.Changes.listScrollView(in: window)
            let rows = UIProbe.nodes(in: window).filter { $0.identifier.hasPrefix("change-row:") }.count
            #expect(rows == 4, "\(variant)：只画出 \(rows) 行（y=\(list.contentView.bounds.origin.y)，文档高 \(list.documentView?.frame.height ?? -1)）")
        }
    }
}
