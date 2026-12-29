import AppKit
import GitKit
import Observation
import SwiftUI
import XCTest
@testable import uGit

/// U7：更改列表在 2000 / 20000 个文件档的挂载、滚动与刷新成本；另有一档把合成光标钉在列表上滚动
/// （行减负前后对比用：悬停才建的控件在光标底下被反复拆建，见 ux-lessons E1）。
///
/// 判据只用结构与同轮相对差，绝对毫秒只打印：
/// - 挂载后的 NSView 数不随文件数涨（`LazyVStack` 只建可见行）；
/// - 状态没变的刷新不触发列表重算（`sections` 不发变更）；
/// - 分区计算随文件数近线性（20000 / 2000 的耗时比远小于平方级的 100）；
/// - 滚动单帧耗时：两档之比在宽松倍数内（打印 p50 / p95，供 M4 改行结构前后对比）。
///
/// 用 XCTest：在 Swift Testing 之前串行跑，计时时没有别的套件抢主线程。建 2 万个文件要几秒，所以两档
/// 共用一个夹具、各建一个仓库。
nonisolated final class ChangesListCostTests: XCTestCase {
    /// 20000 / 2000 档滚动 p50 之比上限。懒加载列表每帧只布局可见行，理想比值约为 1；给到 4 倍。
    private static let scrollRatioBudget = 4.0
    /// 20000 / 2000 档分区计算耗时比上限（10 倍文件，排序是 n log n，平方级会到 100）。
    private static let sectionsRatioBudget = 25.0

    private struct Tier {
        var files: Int
        var model: RepositoryModel
    }

    @MainActor
    private func makeTier(_ fixture: UIFixture, files: Int) async throws -> Tier {
        let url = try await fixture.makeRepository("repo-\(files)")
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
        let directory = url.appendingPathComponent("src", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for index in 0..<files {
            let name = String(format: "module-%05d/file-%05d.swift", index / 100, index)
            let file = directory.appendingPathComponent(name)
            if index % 100 == 0 {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            }
            FileManager.default.createFile(atPath: file.path, contents: Data("let x = \(index)\n".utf8))
        }
        let model = try await fixture.openRepository(url)
        let loaded = await UIProbe.waitUntil(timeout: .seconds(60)) { model.changes.totalCount == files }
        XCTAssertTrue(loaded, "\(files) 个文件没加载出来：\(model.changes.totalCount)，\(model.errorMessage ?? "-")")
        return Tier(files: files, model: model)
    }

    private struct ScrollMeasurement {
        var frames: [Double]
        var viewCount: Int
        var p50: Double { frames[frames.count / 2] }
        var p95: Double { frames[Int(Double(frames.count) * 0.95)] }
    }

    /// 挂上更改页，把文件列表从头往下滚 `steps` 帧（每帧 3 行），每帧强制布局 + 绘制。
    @MainActor
    private func measureScroll(_ tier: Tier, steps: Int) async throws -> ScrollMeasurement {
        let window = await UIProbe.mount(ChangesView(repository: tier.model), size: NSSize(width: 1000, height: 640),
                                         placement: .transparentOnScreen)
        defer { UIProbe.close(window) }
        let content = try XCTUnwrap(window.contentView)
        await UIProbe.settle(300)
        let viewCount = UIProbe.views(of: NSView.self, in: content).count
        let list = try XCTUnwrap(UIProbe.views(of: NSScrollView.self, in: content)
            .filter { $0.convert($0.bounds, to: nil).minX < 330 }
            .max { $0.frame.height < $1.frame.height })
        let clip = list.contentView
        var frames: [Double] = []
        var y: CGFloat = 0
        for _ in 0..<steps {
            y += 27 * 3
            let start = CACurrentMediaTime()
            clip.scroll(to: NSPoint(x: 0, y: y))
            list.reflectScrolledClipView(clip)
            content.layoutSubtreeIfNeeded()
            content.displayIfNeeded()
            frames.append((CACurrentMediaTime() - start) * 1000)
            // SwiftUI 的懒加载在 runloop 上补建新出现的行：每帧让出一下，计入下一帧前完成。
            await Task.yield()
        }
        XCTAssertGreaterThan(clip.bounds.origin.y, 27 * 3 * CGFloat(steps) * 0.9, "列表没真的滚动：探针失效")
        frames.sort()
        return ScrollMeasurement(frames: frames, viewCount: viewCount)
    }

    @MainActor func testScrollAndRefreshCostAtTwoThousandAndTwentyThousandFiles() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        let fixture = try UIFixture()
        let small = try await makeTier(fixture, files: 2_000)
        defer { small.model.stop() }
        let large = try await makeTier(fixture, files: 20_000)
        defer { large.model.stop() }

        // 挂载与滚动。
        let smallScroll = try await measureScroll(small, steps: 120)
        let largeScroll = try await measureScroll(large, steps: 120)
        for (tier, m) in [(small, smallScroll), (large, largeScroll)] {
            print(String(format: "[changes-list] files=%d views=%d scroll p50=%.2fms p95=%.2fms max=%.2fms",
                         tier.files, m.viewCount, m.p50, m.p95, m.frames.last ?? 0))
        }
        XCTAssertLessThanOrEqual(Double(largeScroll.viewCount), Double(smallScroll.viewCount) * 1.2 + 10,
                                 "挂载的视图数随文件数涨了：\(smallScroll.viewCount) → \(largeScroll.viewCount)")
        let scrollRatio = largeScroll.p50 / max(smallScroll.p50, 0.05)
        print(String(format: "[changes-list] scroll p50 ratio 20000/2000 = %.2f（上限 %.1f）", scrollRatio, Self.scrollRatioBudget))
        XCTAssertLessThan(scrollRatio, Self.scrollRatioBudget)

        // 刷新：分区计算近线性。
        func timeSections(_ entries: [GitStatusEntry]) -> Double {
            let start = CACurrentMediaTime()
            for _ in 0..<3 { _ = ChangesModel.sections(for: entries) }
            return (CACurrentMediaTime() - start) * 1000 / 3
        }
        let smallEntries = try XCTUnwrap(small.model.status?.entries)
        let largeEntries = try XCTUnwrap(large.model.status?.entries)
        let smallSections = timeSections(smallEntries), largeSections = timeSections(largeEntries)
        let sectionsRatio = largeSections / max(smallSections, 0.01)
        print(String(format: "[changes-list] sections 2000=%.2fms 20000=%.2fms ratio=%.1f（上限 %.0f）",
                     smallSections, largeSections, sectionsRatio, Self.sectionsRatioBudget))
        XCTAssertLessThan(sectionsRatio, Self.sectionsRatioBudget)

        // 刷新：状态没变时 `sections` 不发变更（列表不重算）。
        final class Flag: @unchecked Sendable { var value = false }
        let changed = Flag()
        withObservationTracking { _ = large.model.changes.sections } onChange: { changed.value = true }
        large.model.changes.update(entries: largeEntries, repository: large.model.root, client: large.model.client)
        XCTAssertFalse(changed.value, "同样的 status 不该让文件列表重算")
    }

    /// 光标钉在列表中间滚动：每一步都有新行滑进光标底下（悬停才建的控件在这时被反复拆建，ux-lessons E1）。
    /// 判据：
    /// - 结构：行内不再常驻 `UDDropdown`（每个带一个锚定浮层平台视图），滚完只剩悬停 / 选中行上的一两个；
    /// - 同轮相对：光标压在列表上滚，单帧 p50 不比光标在列表外（详情栏上）贵出一截——`scrollHoverGate`
    ///   挂错位置（挂在 ScrollView 外面、找不到 clip view）时悬停照常逐帧转发，这一条会红。
    @MainActor func testCursorPinnedScrollKeepsRowControlsLean() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        let fixture = try UIFixture()
        let tier = try await makeTier(fixture, files: 2_000)
        defer { tier.model.stop() }

        struct Run { var views: Int; var visibleRows: Int; var presentersBefore: Int; var presentersAfter: Int; var frames: [Double] }
        func run(cursor: NSPoint) async throws -> Run {
            let size = NSSize(width: 1000, height: 640)
            let window = await UIProbe.mount(ChangesView(repository: tier.model), size: size, placement: .transparentOnScreen(cursorAt: cursor))
            defer { UIProbe.close(window) }
            let content = try XCTUnwrap(window.contentView)
            await UIProbe.settle(300)
            func presenters() -> Int {
                UIProbe.views(of: NSView.self, in: content).filter { String(describing: type(of: $0)).contains("AnchoredPanelPresenter") }.count
            }
            let views = UIProbe.views(of: NSView.self, in: content).count
            let presentersBefore = presenters()
            let list = try XCTUnwrap(UIProbe.views(of: NSScrollView.self, in: content)
                .filter { $0.convert($0.bounds, to: nil).minX < 330 }
                .max { $0.frame.height < $1.frame.height })
            let clip = list.contentView
            clip.scroll(to: .zero)
            list.reflectScrolledClipView(clip)
            await UIProbe.settle(250)
            var frames: [Double] = []
            var y: CGFloat = 0
            for _ in 0..<200 {
                y += 27 * 3
                let start = CACurrentMediaTime()
                clip.scroll(to: NSPoint(x: 0, y: y))
                list.reflectScrolledClipView(clip)
                content.layoutSubtreeIfNeeded()
                content.displayIfNeeded()
                frames.append((CACurrentMediaTime() - start) * 1000)
                await Task.yield()
            }
            frames.sort()
            return Run(views: views, visibleRows: Int(clip.bounds.height / 27) + 1, presentersBefore: presentersBefore,
                       presentersAfter: presenters(), frames: frames)
        }

        let outside = try await run(cursor: NSPoint(x: 800, y: 320))
        let inside = try await run(cursor: NSPoint(x: 160, y: 320))
        func p(_ frames: [Double], _ q: Double) -> Double { frames[min(frames.count - 1, Int(Double(frames.count) * q))] }
        print(String(format: "[changes-list-cursor] files=2000 visibleRows≈%d views=%d (%.1f/row) presenters=%d→%d | cursor on list p50=%.2fms p95=%.2fms max=%.2fms | off list p50=%.2fms p95=%.2fms",
                     inside.visibleRows, inside.views, Double(inside.views) / Double(max(inside.visibleRows, 1)),
                     inside.presentersBefore, inside.presentersAfter, p(inside.frames, 0.5), p(inside.frames, 0.95), inside.frames.last ?? 0,
                     p(outside.frames, 0.5), p(outside.frames, 0.95)))
        // 非行内的固定浮层：提交编辑区的 ⚙ 选项、提交者头像、列表头的下拉等（随布局增减），
        // 行内常驻会是每个可见行一个（≈20+），所以只钉「滚动前后不涨」和一个宽松上限。
        XCTAssertLessThanOrEqual(inside.presentersAfter, inside.presentersBefore + 2, "滚动后浮层变多：行内常驻了下拉？")
        XCTAssertLessThanOrEqual(inside.presentersAfter, 6, "每行常驻了下拉（锚定浮层 \(inside.presentersAfter) 个）")
        let ratio = p(inside.frames, 0.5) / max(p(outside.frames, 0.5), 0.05)
        XCTAssertLessThan(ratio, 2.5, "光标压在列表上滚动比在列表外贵 \(String(format: "%.1f", ratio)) 倍：悬停没被滚动闸门拦住？")
    }
}
