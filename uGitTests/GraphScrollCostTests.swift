import AppKit
import GitGraphKit
import GitKit
import SwiftUI
import XCTest
@testable import uGit

/// Git Graph 的首屏与滚动成本。
///
/// - 合成 4 万行（带合并、芯片）：跳跃滚动逼每帧画全新的行，量单帧主线程耗时；判据是结构 + 同轮相对差
///   （4 万行对 1 千行的单帧 p50 比值、建出来的单元格数不随行数涨），绝对毫秒只打印（CLAUDE.md 约定）；
/// - 真实仓库（只在设了 `UGIT_GRAPH_PERF_REPO` 时跑，`xcodebuild` 传 `TEST_RUNNER_UGIT_GRAPH_PERF_REPO=<路径>`）：
///   第一批（git + 解析 + 布局）、挂上表格到画出首屏、追加 30 批、光标停在表格上逐行滚动。只读，不改仓库。
///
/// 窗口用 `.transparentOnScreen`（屏内、alpha 0）；XCTest 在 Swift Testing 之前串行跑完，计时不被别的套件抢主线程。
nonisolated final class GraphScrollCostTests: XCTestCase {
    private struct Frames {
        var p50: Double
        var p95: Double
        var max: Double
        var count: Int
    }

    @MainActor
    private func jumpScroll(_ table: GraphTable, rows: Int, step: CGFloat) -> Frames {
        let clip = table.enclosingScrollView!.contentView
        let rep = table.bitmapImageRepForCachingDisplay(in: table.visibleRect)!
        var frames: [Double] = []
        var y: CGFloat = 0
        let total = table.frame.height
        while y < total - clip.bounds.height, frames.count < 1500 {
            let start = CACurrentMediaTime()
            clip.scroll(to: NSPoint(x: 0, y: y))
            table.enclosingScrollView!.reflectScrolledClipView(clip)
            table.cacheDisplay(in: table.visibleRect, to: rep)
            frames.append((CACurrentMediaTime() - start) * 1000)
            y += step
        }
        frames.sort()
        return Frames(p50: frames[frames.count / 2], p95: frames[Int(Double(frames.count) * 0.95)], max: frames.last ?? 0, count: frames.count)
    }

    @MainActor
    private func mountTable(_ snapshot: GraphSnapshot, cursorAt: NSPoint?) async -> (UIProbe.Window, GraphTable) {
        let holder = GraphTableHolder(snapshot: snapshot)
        let size = NSSize(width: 900, height: 700)
        let window = await UIProbe.mount(GraphTableHost(holder: holder), size: size, placement: .transparentOnScreen(cursorAt: cursorAt))
        let table = UIProbe.views(of: GraphTable.self, in: window.contentView!).first!
        return (window, table)
    }

    @MainActor
    func testSynthetic40kRowsJumpScroll() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        let commits = GraphFixtures.commits(40_000)
        let layoutStart = CACurrentMediaTime()
        let big = GraphFixtures.snapshot(commits)
        let layoutMs = (CACurrentMediaTime() - layoutStart) * 1000
        let small = GraphFixtures.snapshot(Array(commits.prefix(1000)))

        let (smallWindow, smallTable) = await mountTable(small, cursorAt: NSPoint(x: 300, y: 350))
        let smallFrames = jumpScroll(smallTable, rows: 1000, step: 34 * 7)
        UIProbe.close(smallWindow)

        let (window, table) = await mountTable(big, cursorAt: NSPoint(x: 300, y: 350))
        defer { UIProbe.close(window) }
        XCTAssertEqual(table.numberOfRows, 40_000)
        // 每帧跳过约 120 行：画的全是新行（最坏情况）。
        let frames = jumpScroll(table, rows: 40_000, step: 34 * 120)
        let cells = UIProbe.views(of: GraphCellView.self, in: table).count
        print(String(format: "[graph-scroll] layout40k=%.1fms columns=%d | 1k: p50=%.2f p95=%.2f | 40k: frames=%d p50=%.2fms p95=%.2fms max=%.2fms cells=%d",
                     layoutMs, big.layout.columnCount, smallFrames.p50, smallFrames.p95, frames.count, frames.p50, frames.p95, frames.max, cells))
        XCTAssertGreaterThan(frames.count, 300)
        // 结构：只建可见行（700 / 34 ≈ 21 行，加复用余量）。
        XCTAssertLessThanOrEqual(cells, 40)
        // 同轮相对：4 万行的单帧不应因为行数多而变贵（布局按行取，绘制只画可见行）。
        XCTAssertLessThan(frames.p50, max(smallFrames.p50 * 3, smallFrames.p50 + 4))
    }

    @MainActor
    func testRealRepositoryFirstScreenAndScroll() async throws {
        guard let path = ProcessInfo.processInfo.environment["UGIT_GRAPH_PERF_REPO"], !path.isEmpty else {
            throw XCTSkip("设 TEST_RUNNER_UGIT_GRAPH_PERF_REPO=<仓库路径> 才跑（只读）")
        }
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕") }
        let fixture = try UIFixture()
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let total = try await fixture.environment.runner.run(["rev-list", "--all", "--count"], in: url, options: .readOnly).trimmedStdout

        // 首屏：第一批（git + 解析 + 布局）。
        let model = GraphModel()
        let source = GraphModel.Source(repository: url, client: fixture.environment.client, remoteNames: ["origin"])
        let start = CACurrentMediaTime()
        model.reload(source)
        let loaded = await UIProbe.waitUntil(timeout: .seconds(30)) { model.hasLoaded && !model.isLoading }
        XCTAssertTrue(loaded, model.errorMessage ?? "")
        let firstBatchMs = (CACurrentMediaTime() - start) * 1000

        // 挂表格到画出首屏。
        let mountStart = CACurrentMediaTime()
        let holder = GraphTableHolder(snapshot: model.snapshot)
        let window = await UIProbe.mount(GraphTableHost(holder: holder), size: NSSize(width: 900, height: 700),
                                         placement: .transparentOnScreen(cursorAt: NSPoint(x: 300, y: 350)))
        defer { UIProbe.close(window) }
        let table = try XCTUnwrap(UIProbe.views(of: GraphTable.self, in: window.contentView!).first)
        let rep = try XCTUnwrap(table.bitmapImageRepForCachingDisplay(in: table.visibleRect))
        table.cacheDisplay(in: table.visibleRect, to: rep)
        let firstPaintMs = (CACurrentMediaTime() - mountStart) * 1000 - 150  // 去掉 mount 里固定的 settle

        // 追加 30 批。
        var batchMs: [Double] = []
        for _ in 0..<30 where !model.reachedEnd {
            let batchStart = CACurrentMediaTime()
            model.loadMore()
            _ = await UIProbe.waitUntil(timeout: .seconds(30)) { !model.isLoading }
            batchMs.append((CACurrentMediaTime() - batchStart) * 1000)
            holder.snapshot = model.snapshot
        }
        await UIProbe.settle(100)
        batchMs.sort()

        // 光标停在表格上，逐行滚动（每帧 3 行），再跳跃滚动。
        let smooth = jumpScroll(table, rows: model.snapshot.rowCount, step: 34 * 3)
        let jump = jumpScroll(table, rows: model.snapshot.rowCount, step: 34 * 60)
        print(String(format: "[graph-real] repo=%@ commits=%@ firstBatch=%.1fms(%.0fms git+parse+layout) firstPaint≈%.1fms batches=%d batch p50=%.1fms max=%.1fms rows=%d columns=%d | smooth: frames=%d p50=%.2f p95=%.2f max=%.2f | jump: p50=%.2f p95=%.2f max=%.2f",
                     url.lastPathComponent, total, firstBatchMs, model.firstBatchDuration.map { Double($0.milliseconds) } ?? -1, firstPaintMs,
                     batchMs.count, batchMs.isEmpty ? 0 : batchMs[batchMs.count / 2], batchMs.last ?? 0,
                     model.snapshot.rowCount, model.snapshot.layout.columnCount,
                     smooth.count, smooth.p50, smooth.p95, smooth.max, jump.p50, jump.p95, jump.max))
        XCTAssertEqual(model.snapshot.rowCount, min(31 * GraphModel.batchSize, Int(total) ?? 0))
    }
}
