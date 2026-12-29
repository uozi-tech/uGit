import AppKit
import GitKit
import SwiftUI
import XCTest
@testable import uGit

/// 清理窗口左边列表在 200 / 2000 行档的挂载、勾选与滚动成本（「全部仓库」范围下可能上千行）。
///
/// 判据只用结构与同轮相对差，绝对毫秒只打印：
/// - 挂载后的 NSView 数不随行数涨（懒加载只建可见行）；
/// - 勾选一行时重画的行数与可见行数无关（只有被勾的那一行和它联动的行），整表不重载；
/// - 勾选、滚动的单帧耗时：2000 / 200 档之比在宽松倍数内（O(n) 的派生计算放在 body 里时会随行数涨）；
/// - 光标压在列表上滚动不比光标在列表外贵出一截（悬停被滚动闸门拦住）。
///
/// 用 XCTest：在 Swift Testing 之前串行跑，计时时没有别的套件抢主线程。
nonisolated final class CleanupListCostTests: XCTestCase {
    /// 2000 / 200 档单帧耗时之比上限：只布局可见行时理想比值约为 1，body 里做 O(n) 计算时会到 10 附近。
    private static let ratioBudget = 4.0
    private static let windowSize = NSSize(width: 1120, height: 720)

    private struct Tier {
        var rows: Int
        var model: CleanupModel
    }

    /// 一个仓库，`branches` 个都已合并的分支（直接写 packed-refs，不逐个起 git）。
    @MainActor
    private func makeTier(_ fixture: UIFixture, branches: Int) async throws -> Tier {
        let url = try await fixture.makeRepository("cleanup-\(branches)")
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
        let head = try await fixture.git("rev-parse", "HEAD", in: url).trimmingCharacters(in: .whitespacesAndNewlines)
        var packed = "# pack-refs with: peeled fully-peeled sorted \n"
        for index in 0..<branches {
            packed += "\(head) refs/heads/\(String(format: "feature/topic-%05d", index))\n"
        }
        try packed.write(to: url.appendingPathComponent(".git/packed-refs"), atomically: true, encoding: .utf8)
        _ = await fixture.library.add([url])
        let model = CleanupModel(library: fixture.library, environment: fixture.environment, credentials: nil,
                                 store: nil, center: CleanupCenter())
        model.present(scope: .all)
        let scanned = await UIProbe.waitUntil(timeout: .seconds(120)) { model.hasScanned && !model.isScanning }
        XCTAssertTrue(scanned, "\(branches) 个分支没扫完")
        XCTAssertGreaterThanOrEqual(model.allRows.count, branches, model.sections.first?.failure ?? "-")
        return Tier(rows: model.allRows.count, model: model)
    }

    private struct Run {
        var views: Int
        var toggleFrames: [Double]
        var rowDrawsPerToggle: [Int]
        var reloadsWhileToggling: Int
        var scrollFrames: [Double]
    }

    private static func p(_ frames: [Double], _ q: Double) -> Double {
        let sorted = frames.sorted()
        return sorted[min(sorted.count - 1, Int(Double(sorted.count) * q))]
    }

    @MainActor
    private func listScrollView(in content: NSView) throws -> NSScrollView {
        try XCTUnwrap(UIProbe.views(of: NSScrollView.self, in: content)
            .filter { $0.convert($0.bounds, to: nil).minX < 200 }
            .max { $0.frame.height < $1.frame.height }, "找不到左边的列表")
    }

    /// 挂上窗口：先量勾选（前几个可见行来回勾），再从头往下滚 `steps` 帧（每帧约 3 行）。
    @MainActor
    private func run(_ tier: Tier, cursor: NSPoint? = nil, steps: Int = 120) async throws -> Run {
        let window = await UIProbe.mount(CleanupWindowView(model: tier.model), size: Self.windowSize,
                                         placement: .transparentOnScreen(cursorAt: cursor))
        defer { UIProbe.close(window) }
        let content = try XCTUnwrap(window.contentView)
        await UIProbe.settle(300)
        let views = UIProbe.views(of: NSView.self, in: content).count

        // 勾选：可见区里的几行来回勾，每次都等 SwiftUI 把这次变更画完。
        let rows = Array(tier.model.allRows.filter { tier.model.isSelectable($0) }.prefix(6))
        let table = try XCTUnwrap(UIProbe.views(of: NativeListTable.self, in: content).first, "找不到左边的列表")
        let coordinator = try XCTUnwrap(table.owner as? NativeListCoordinator<CleanupModel.Row>)
        let reloads = coordinator.reloadCount
        var toggleFrames: [Double] = []
        var draws: [Int] = []
        for round in 0..<24 {
            let row = rows[round % rows.count]
            let changes = coordinator.rowChangeCount
            let start = CACurrentMediaTime()
            tier.model.toggle(row)
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            toggleFrames.append((CACurrentMediaTime() - start) * 1000)
            await UIProbe.settle(20)
            content.layoutSubtreeIfNeeded()
            draws.append(coordinator.rowChangeCount - changes)
        }

        let reloaded = coordinator.reloadCount - reloads

        // 滚动。
        let list = try listScrollView(in: content)
        let clip = list.contentView
        clip.scroll(to: .zero)
        list.reflectScrolledClipView(clip)
        await UIProbe.settle(200)
        var scrollFrames: [Double] = []
        var y: CGFloat = 0
        for _ in 0..<steps {
            y += 130
            let start = CACurrentMediaTime()
            clip.scroll(to: NSPoint(x: 0, y: y))
            list.reflectScrolledClipView(clip)
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            scrollFrames.append((CACurrentMediaTime() - start) * 1000)
            await Task.yield()
        }
        XCTAssertGreaterThan(clip.bounds.origin.y, 130 * CGFloat(steps) * 0.9, "列表没真的滚动：探针失效")
        return Run(views: views, toggleFrames: toggleFrames, rowDrawsPerToggle: draws, reloadsWhileToggling: reloaded, scrollFrames: scrollFrames)
    }

    @MainActor func testToggleAndScrollCostAtTwoHundredAndTwoThousandRows() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        let fixture = try UIFixture()
        let small = try await makeTier(fixture, branches: 200)
        let large = try await makeTier(fixture, branches: 2_000)
        // 两档各跑两遍取后一遍（第一遍含字体、符号图片等一次性缓存）。
        _ = try await run(small, steps: 20)
        // 200 行的列表高 9300pt 左右：两档都只滚 60 帧（7800pt），都没到底，每一帧都真的滚进新行，才比得出来。
        let smallRun = try await run(small, steps: 60)
        let largeRun = try await run(large, steps: 60)
        for (tier, m) in [(small, smallRun), (large, largeRun)] {
            print(String(format: "[cleanup-list] rows=%d views=%d toggle p50=%.2fms p95=%.2fms rowDraws/toggle median=%d max=%d | scroll p50=%.2fms p95=%.2fms max=%.2fms",
                         tier.rows, m.views, Self.p(m.toggleFrames, 0.5), Self.p(m.toggleFrames, 0.95),
                         m.rowDrawsPerToggle.sorted()[m.rowDrawsPerToggle.count / 2], m.rowDrawsPerToggle.max() ?? 0,
                         Self.p(m.scrollFrames, 0.5), Self.p(m.scrollFrames, 0.95), m.scrollFrames.max() ?? 0))
        }
        // 模型这一层勾一行的耗时（打印给定位用）：勾选汇总增量维护，不随行数涨。
        for tier in [small, large] {
            let model = tier.model
            let rows = Array(model.allRows.filter { model.isSelectable($0) }.prefix(6))
            let start = CACurrentMediaTime()
            for round in 0..<200 { model.toggle(rows[round % rows.count]) }
            let toggle = (CACurrentMediaTime() - start) * 1_000_000 / 200
            print(String(format: "[cleanup-list] rows=%d model.toggle=%.1fµs summary=%d 项", tier.rows, toggle, model.selectionSummary.count))
            // 汇总与逐行现算的一致。
            XCTAssertEqual(model.selectionSummary.count, model.selectedRows.count)
            XCTAssertEqual(model.selectionSummary.review, model.selectedRows.filter { $0.verdict == .review }.count)
        }
        XCTAssertLessThanOrEqual(Double(largeRun.views), Double(smallRun.views) * 1.2 + 10,
                                 "挂载的视图数随行数涨了：\(smallRun.views) → \(largeRun.views)")
        for m in [smallRun, largeRun] {
            XCTAssertEqual(m.reloadsWhileToggling, 0, "勾选时整表重载了")
            XCTAssertGreaterThan(m.rowDrawsPerToggle.max() ?? 0, 0, "勾选没有重画任何行：探针失效")
            XCTAssertLessThanOrEqual(m.rowDrawsPerToggle.max() ?? .max, 2, "勾一行重画了 \(m.rowDrawsPerToggle.max() ?? 0) 行")
        }
        let toggleRatio = Self.p(largeRun.toggleFrames, 0.5) / max(Self.p(smallRun.toggleFrames, 0.5), 0.05)
        let scrollRatio = Self.p(largeRun.scrollFrames, 0.5) / max(Self.p(smallRun.scrollFrames, 0.5), 0.05)
        print(String(format: "[cleanup-list] ratio 2000/200: toggle=%.2f scroll=%.2f（上限 %.1f）", toggleRatio, scrollRatio, Self.ratioBudget))
        XCTAssertLessThan(toggleRatio, Self.ratioBudget)
        XCTAssertLessThan(scrollRatio, Self.ratioBudget)
    }

    /// 光标钉在列表中间滚动 vs 钉在详情栏上滚动（同轮相对差）。
    @MainActor func testCursorPinnedScrollStaysCheap() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        let fixture = try UIFixture()
        let tier = try await makeTier(fixture, branches: 1_000)
        _ = try await run(tier, steps: 20)
        let outside = try await run(tier, cursor: NSPoint(x: 900, y: 360), steps: 160)
        let inside = try await run(tier, cursor: NSPoint(x: 240, y: 360), steps: 160)
        print(String(format: "[cleanup-list-cursor] rows=%d cursor on list p50=%.2fms p95=%.2fms | off list p50=%.2fms p95=%.2fms",
                     tier.rows, Self.p(inside.scrollFrames, 0.5), Self.p(inside.scrollFrames, 0.95),
                     Self.p(outside.scrollFrames, 0.5), Self.p(outside.scrollFrames, 0.95)))
        let ratio = Self.p(inside.scrollFrames, 0.5) / max(Self.p(outside.scrollFrames, 0.5), 0.05)
        XCTAssertLessThan(ratio, 2.5, "光标压在列表上滚动比在列表外贵 \(String(format: "%.1f", ratio)) 倍：悬停没被滚动闸门拦住？")
    }
}
