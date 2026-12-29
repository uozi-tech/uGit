import AppKit
import GitKit
import XCTest
@testable import uGit

/// 超大 diff（10 万行的 `yarn.lock` 式改动）的滚动成本：每一步滚动逼一次正文 + 行号栏的完整绘制。
///
/// 判据只用**结构**与**同轮相对差**，不写死毫秒（ux-lessons U36 / R：机器忙时同一份代码能慢 2.7 倍，
/// uTable 实锤过「35.014 vs 35.0 判红一整轮」）：
/// - 单帧画的行数与可见行数成比例（不随 diff 总行数涨）；
/// - 视图数不随行数涨（自绘，不按行建视图）；
/// - 同一轮里 10 万行 vs 1 万行的帧耗时比在一个宽松倍数之内（行数 10 倍，帧耗时不该跟着涨）。小档取 1 万行
///   而不是更少：行文本缓存上限 800 行，小档要大到跳跃滚动时同样几乎不命中缓存，两档才可比。
/// 绝对毫秒（p50 / p95 / max）只打印，供人看趋势。
///
/// 窗口用 `.transparentOnScreen`（屏内、alpha 0）：屏外窗口计时偏高且方差大得多（uTable `ProbeWindow`
/// 的 A/B 实测）。用 XCTest：XCTest 用例在 Swift Testing 之前串行跑完，计时时没有别的套件在并行抢主线程；
/// 没有屏幕（无头环境）时要 `XCTSkip`。
nonisolated final class DiffScrollCostTests: XCTestCase {
    /// 10 万行档与 1 万行档 p50 帧耗时之比的上限。两档每帧画的行数相同，理想比值是 1；给到 3 倍留给机器抖动，
    /// 真退化（按总行数计算 / 绘制）会接近行数之比（10 倍）。
    private static let frameRatioBudget = 3.0
    /// 单帧画的行数上限 = 可见行数 × 这个系数 + 余量：正文与行号栏两个视图，每帧滚动时各画一遍、
    /// `cacheDisplay` 再各画一遍（实测 10 万行档每帧 145 行、可见 36 行）。
    private static let drawPassesPerFrame = 4
    private static let rowsPerFrameMargin = 12

    /// `hunks` 个 hunk × 1000 行，三分之一 context、三分之一新增、三分之一删除；每行约 110 字符。
    private static func makeYarnLockDiff(hunks: Int, path: String = "yarn.lock") -> String {
        var text = "diff --git a/\(path) b/\(path)\nindex 1111111..2222222 100644\n--- a/\(path)\n+++ b/\(path)\n"
        let pad = String(repeating: "ab", count: 20)
        for hunk in 0..<hunks {
            text += "@@ -\(hunk * 1000 + 1),667 +\(hunk * 1000 + 1),667 @@\n"
            for line in 0..<1000 {
                let marker = line % 3 == 0 ? " " : (line % 3 == 1 ? "+" : "-")
                text += "\(marker)  resolved \"https://registry.yarnpkg.com/pkg-\(hunk)-\(line)/-/pkg-\(line).tgz#\(pad)\"\n"
            }
        }
        return text
    }

    private struct Measurement {
        var rowCount: Int
        var frames: [Double]
        var maxRowsPerFrame: Int
        var visibleRows: Int
        var viewCount: Int
        var inlinePairs = 0
        /// 每帧主线程的 CPU 时间（`CLOCK_THREAD_CPUTIME_ID`，排序后）：机器忙时墙钟抖得厉害，CPU 时间稳得多。
        var cpuFrames: [Double] = []
        var cpuP50: Double { cpuFrames.isEmpty ? 0 : cpuFrames[cpuFrames.count / 2] }

        var p50: Double { frames[frames.count / 2] }
        var p95: Double { frames[Int(Double(frames.count) * 0.95)] }
    }

    /// 跳跃滚动 `steps` 帧（每帧跳过约 120 行，画的全是没缓存过的新行，最坏情况）。
    @MainActor
    private func measure(hunks: Int, steps: Int, mode: DiffViewMode = .unified, path: String = "yarn.lock",
                         inline: Bool = true) async throws -> Measurement {
        let file = try XCTUnwrap(try GitDiffParser.parse(Self.makeYarnLockDiff(hunks: hunks, path: path)).first)
        let layout = DiffLayout(file: file)
        let size = NSSize(width: 1000, height: 700)
        let view = DiffContainerView(frame: NSRect(origin: .zero, size: size))
        let window = await UIProbe.mount(nsView: view, size: size, placement: .transparentOnScreen)
        defer { UIProbe.close(window) }
        view.setMode(mode)
        view.document.inlineHighlighting = inline
        view.setLayout(layout)

        let clip = view.scrollView.contentView
        let document = view.document
        let total = document.frame.height
        let documentRep = try XCTUnwrap(document.bitmapImageRepForCachingDisplay(in: document.visibleRect))
        // 并排模式行号栏隐藏、宽 0（行号画在正文里），不缓存它。
        let gutterRep = mode == .unified ? try XCTUnwrap(view.gutter.bitmapImageRepForCachingDisplay(in: view.gutter.bounds)) : nil
        let visibleRows = Int((clip.bounds.height / document.geometry.lineHeight).rounded(.up)) + 1

        var frames: [Double] = []
        var cpuFrames: [Double] = []
        func threadCPU() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1_000_000 }
        var maxRows = 0
        var y: CGFloat = 0
        for _ in 0..<steps {
            if y >= total - size.height { y = 0 }
            let before = document.drawnRowCount + view.gutter.drawnRowCount
            let start = CACurrentMediaTime()
            let cpuStart = threadCPU()
            clip.scroll(to: NSPoint(x: 0, y: y))
            view.scrollView.reflectScrolledClipView(clip)
            document.cacheDisplay(in: document.visibleRect, to: documentRep)
            if let gutterRep { view.gutter.cacheDisplay(in: view.gutter.bounds, to: gutterRep) }
            frames.append((CACurrentMediaTime() - start) * 1000)
            cpuFrames.append(threadCPU() - cpuStart)
            maxRows = max(maxRows, document.drawnRowCount + view.gutter.drawnRowCount - before)
            y += 2400
        }
        frames.sort()
        cpuFrames.sort()
        return Measurement(rowCount: document.displayRowCount, frames: frames, maxRowsPerFrame: maxRows,
                           visibleRows: visibleRows, viewCount: UIProbe.views(of: NSView.self, in: view).count,
                           inlinePairs: document.inlineComputedPairs, cpuFrames: cpuFrames)
    }

    @MainActor func testJumpScrollingHundredThousandRows() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        // 同一轮里先量小档再量大档，再量一次小档（取两次小档里较慢的，避免先跑的那档吃到冷启动的亏而放宽比值）。
        let smallFirst = try await measure(hunks: 10, steps: 400)
        let large = try await measure(hunks: 100, steps: 400)
        let smallAgain = try await measure(hunks: 10, steps: 400)
        let small = smallFirst.p50 > smallAgain.p50 ? smallFirst : smallAgain

        for m in [small, large] {
            print(String(format: "[diff-scroll] rows=%d frames=%d p50=%.2fms p95=%.2fms max=%.2fms rows/frame=%d visible=%d views=%d",
                         m.rowCount, m.frames.count, m.p50, m.p95, m.frames.last ?? 0, m.maxRowsPerFrame, m.visibleRows, m.viewCount))
        }
        XCTAssertEqual(large.rowCount, 100_100)
        XCTAssertEqual(small.rowCount, 10_010)

        // 结构：单帧画的行数（正文 + 行号栏）与可见行数成比例，与总行数无关。
        for m in [small, large] {
            XCTAssertLessThanOrEqual(m.maxRowsPerFrame, m.visibleRows * Self.drawPassesPerFrame + Self.rowsPerFrameMargin,
                                     "\(m.rowCount) 行档单帧画了 \(m.maxRowsPerFrame) 行，可见 \(m.visibleRows) 行")
            XCTAssertGreaterThan(m.maxRowsPerFrame, 0)
        }
        XCTAssertLessThanOrEqual(abs(large.maxRowsPerFrame - small.maxRowsPerFrame), 4, "单帧画的行数不该随总行数变")
        // 结构：视图数不随行数涨。
        XCTAssertEqual(large.viewCount, small.viewCount)
        // 同轮相对差：行数涨 10 倍，帧耗时不该跟着涨。
        let ratio = large.p50 / max(small.p50, 0.05)
        print(String(format: "[diff-scroll] p50 ratio 100k/10k = %.2f（上限 %.1f）", ratio, Self.frameRatioBudget))
        XCTAssertLessThan(ratio, Self.frameRatioBudget)
    }

    /// 并排模式（M6）：同样跳跃滚动 10 万行 / 1 万行两档。并排的显示行是「行对」（这份 diff 是「上下文、+、-」
    /// 循环，新增在删除之前，不配对，所以行对数 = 行数，每对一侧是空位），行号画在正文里（行号栏隐藏、不画）。判据同统一模式：单帧画的行对数与可见行数
    /// 成比例、不随总行数涨；视图数不随行数涨；10 万 / 1 万的帧耗时比在同一上限内。另外同一轮里和统一模式的
    /// 10 万行档比一次（每行要画两列、两次裁剪，给 4 倍上限），只防「并排按总行数做事」这类退化。
    @MainActor func testJumpScrollingSplitHundredThousandRows() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        let smallFirst = try await measure(hunks: 10, steps: 400, mode: .split)
        let large = try await measure(hunks: 100, steps: 400, mode: .split)
        let smallAgain = try await measure(hunks: 10, steps: 400, mode: .split)
        let unified = try await measure(hunks: 100, steps: 400)
        let small = smallFirst.p50 > smallAgain.p50 ? smallFirst : smallAgain

        for (label, m) in [("split", small), ("split", large), ("unified", unified)] {
            print(String(format: "[diff-scroll] mode=%@ rows=%d frames=%d p50=%.2fms p95=%.2fms max=%.2fms rows/frame=%d visible=%d views=%d",
                         label, m.rowCount, m.frames.count, m.p50, m.p95, m.frames.last ?? 0, m.maxRowsPerFrame, m.visibleRows, m.viewCount))
        }
        XCTAssertEqual(large.rowCount, 100_100)
        XCTAssertEqual(small.rowCount, 10_010)

        // 结构：并排时只有正文在画（行号栏不画），每帧画的行对数与可见行数成比例。
        for m in [small, large] {
            XCTAssertLessThanOrEqual(m.maxRowsPerFrame, m.visibleRows * Self.drawPassesPerFrame + Self.rowsPerFrameMargin,
                                     "并排 \(m.rowCount) 对档单帧画了 \(m.maxRowsPerFrame) 行，可见 \(m.visibleRows) 行")
            XCTAssertGreaterThan(m.maxRowsPerFrame, 0)
        }
        XCTAssertLessThanOrEqual(abs(large.maxRowsPerFrame - small.maxRowsPerFrame), 4, "单帧画的行对数不该随总行数变")
        XCTAssertEqual(large.viewCount, small.viewCount)

        let ratio = large.p50 / max(small.p50, 0.05)
        let versusUnified = large.p50 / max(unified.p50, 0.05)
        print(String(format: "[diff-scroll] split p50 ratio 100k/10k = %.2f（上限 %.1f）；split/unified 100k = %.2f（上限 4.0）",
                     ratio, Self.frameRatioBudget, versusUnified))
        XCTAssertLessThan(ratio, Self.frameRatioBudget)
        XCTAssertLessThan(versusUnified, 4.0)
    }

    /// 并排版式的构建成本（10 万行 diff → 行对）。只打印，结构判据是「一次线性扫描」（构建结果的行对数正确）。
    @MainActor func testSplitLayoutBuild() throws {
        let file = try XCTUnwrap(try GitDiffParser.parse(Self.makeYarnLockDiff(hunks: 100)).first)
        let layout = DiffLayout(file: file)
        let start = CACurrentMediaTime()
        let split = DiffSplitLayout(layout)
        print(String(format: "[diff-split] build %d rows → %d pairs in %.1fms", layout.rowCount, split.count, (CACurrentMediaTime() - start) * 1000))
        XCTAssertEqual(split.pairOfRow.count, layout.rowCount)
        XCTAssertEqual(split.count, 100_100)
    }

    /// 语法高亮（M6）：同一份 10 万行 diff 当成 `.ts` 文件（每行都有字符串、关键字可扫），跳跃滚动时每帧的
    /// 新行都要现扫 token、建带颜色的 CTLine。同一轮里和不高亮（`yarn.lock`）比，给 3 倍上限；结构判据同上。
    @MainActor func testSyntaxHighlightingCost() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        let plainFirst = try await measure(hunks: 100, steps: 400)
        let highlighted = try await measure(hunks: 100, steps: 400, path: "deps.ts")
        let plainAgain = try await measure(hunks: 100, steps: 400)
        let plain = plainFirst.p50 > plainAgain.p50 ? plainFirst : plainAgain
        let ratio = highlighted.p50 / max(plain.p50, 0.05)
        print(String(format: "[diff-syntax] plain p50=%.2fms highlighted p50=%.2fms p95=%.2fms ratio=%.2f（上限 3.0）rows/frame=%d",
                     plain.p50, highlighted.p50, highlighted.p95, ratio, highlighted.maxRowsPerFrame))
        XCTAssertLessThanOrEqual(highlighted.maxRowsPerFrame, highlighted.visibleRows * Self.drawPassesPerFrame + Self.rowsPerFrameMargin)
        XCTAssertLessThan(ratio, 3.0)
    }

    /// 行内逐词高亮（P2）：这份 diff 是「上下文、+、-」循环，每段一增一删、数目相等，按 Desktop 的规则全都配对，
    /// 跳跃滚动时每帧的新行都要现算词级区间（最坏情况）。同一轮里和关掉逐词高亮比主线程 CPU 时间的 p50（并行跑
    /// 别的测试时墙钟抖得太厉害），给 1.5 倍上限；结构判据：
    /// 算过区间的行对数与画过的帧数 × 可见行数成比例（只为画到的行算，不随总行数涨），且确实算了。
    @MainActor func testInlineHighlightCost() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        // 开 / 关交替各量两次：开取较快的一次、关取较慢的一次（机器忙时某一次被调度到能效核上会慢一倍，
        // 两次里挑一次只为抵掉这种抖动；真退化——比如按总行数算——会慢上百倍，挑哪次都拦得住）。
        let offFirst = try await measure(hunks: 100, steps: 400, inline: false)
        let onFirst = try await measure(hunks: 100, steps: 400)
        let offAgain = try await measure(hunks: 100, steps: 400, inline: false)
        let onAgain = try await measure(hunks: 100, steps: 400)
        let splitOn = try await measure(hunks: 100, steps: 400, mode: .split)
        let off = offFirst.cpuP50 > offAgain.cpuP50 ? offFirst : offAgain
        let on = onFirst.cpuP50 < onAgain.cpuP50 ? onFirst : onAgain
        let ratio = on.cpuP50 / max(off.cpuP50, 0.05)
        print(String(format: "[diff-inline] off p50=%.2fms cpu=%.2fms on p50=%.2fms cpu=%.2fms p95=%.2fms cpu ratio=%.2f（上限 1.5）pairs=%d split p50=%.2fms cpu=%.2fms pairs=%d",
                     off.p50, off.cpuP50, on.p50, on.cpuP50, on.p95, ratio, on.inlinePairs, splitOn.p50, splitOn.cpuP50, splitOn.inlinePairs))
        XCTAssertGreaterThan(on.inlinePairs, 0)
        XCTAssertEqual(off.inlinePairs, 0)
        XCTAssertLessThanOrEqual(on.inlinePairs, on.frames.count * on.visibleRows)
        XCTAssertLessThanOrEqual(splitOn.inlinePairs, splitOn.frames.count * splitOn.visibleRows)
        XCTAssertLessThan(ratio, 1.5)
    }
}
