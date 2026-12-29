import AppKit
import GitKit
import XCTest
@testable import uGit

/// U5：提交表格 representable 的更新成本。4 万行时，头像 / CI 到达这类与行无关的更新（每秒十几二十次）
/// 不能触发整表重载，也不能每次都做 O(n) 的数组比较 / 线性找选中。
///
/// 判据：结构（重载 / 追加的次数）+ 同轮相对差（4 万行 vs 400 行的单次 `apply` 耗时比），绝对耗时只打印。
/// 用 XCTest：在 Swift Testing 之前串行跑，计时时没有别的套件抢主线程。
nonisolated final class CommitTableCostTests: XCTestCase {
    /// 4 万行 vs 400 行（100 倍）单次 apply 耗时之比的上限。做到 O(1) 时理想比值约为 1；退化成 O(n) 时接近 100。
    private static let applyRatioBudget = 8.0

    @MainActor
    private final class Harness {
        let coordinator = CommitTableView.Coordinator()
        let window: UIProbe.Window
        var list: CommitList

        init(count: Int) async {
            list = CommitList(commits: CommitFactory.commits(count), generation: 1)
            let scrollView = CommitTableView.makeScrollView(coordinator: coordinator)
            window = await UIProbe.mount(nsView: scrollView, size: NSSize(width: 360, height: 600), placement: .transparentOnScreen)
            apply(selected: nil)
        }

        func apply(selected: String?, version: Int = 0, unpushed: Set<String> = []) {
            coordinator.apply(CommitTableView(list: list, selectedSHA: selected, onSelect: { _ in }, onNeedMore: {},
                                              decorations: nil, decorationsVersion: version, unpushedSHAs: unpushed))
        }

        /// `rounds` 次「装饰版本 +1，选中在两行之间来回」的更新，返回每次的平均耗时（µs）。
        func timeUpdates(rounds: Int, rows: (Int, Int)) -> Double {
            let a = list.commits[rows.0].sha, b = list.commits[rows.1].sha
            let start = CACurrentMediaTime()
            for round in 0..<rounds {
                apply(selected: round.isMultiple(of: 2) ? a : b, version: round + 1)
            }
            return (CACurrentMediaTime() - start) * 1_000_000 / Double(rounds)
        }

        func close() { UIProbe.close(window) }
    }

    /// 未推送集合变了（提交 / 推送后）：已建好的行就地改标识，不整表重载；之后新建的行按新集合画。
    @MainActor func testUnpushedMarksFollowSetWithoutReload() async throws {
        let harness = await Harness(count: 400)
        defer { harness.close() }
        let table = try XCTUnwrap(harness.coordinator.table)
        table.layoutSubtreeIfNeeded()
        func cell(_ row: Int) throws -> CommitCellView {
            try XCTUnwrap(table.view(atColumn: 0, row: row, makeIfNecessary: false) as? CommitCellView, "第 \(row) 行应已建好")
        }
        XCTAssertFalse(try cell(0).isUnpushed)

        let top = Set(harness.list.commits.prefix(2).map(\.sha))
        harness.apply(selected: nil, unpushed: top)
        XCTAssertTrue(try cell(0).isUnpushed)
        XCTAssertTrue(try cell(1).isUnpushed)
        XCTAssertFalse(try cell(2).isUnpushed)
        XCTAssertEqual(harness.coordinator.reloadCount, 1, "只改标识，不重载")
        // VoiceOver：自绘的格子整格是一段文字，没推送的再读一句「未推送」。
        XCTAssertTrue(try cell(0).isAccessibilityElement())
        let commit = harness.list.commits[0]
        let spoken = try XCTUnwrap(try cell(0).accessibilityValue() as? String)
        XCTAssertTrue(spoken.contains(commit.subject) && spoken.contains(commit.shortSHA), spoken)
        XCTAssertTrue(spoken.hasSuffix("未推送"), spoken)
        XCTAssertFalse(try XCTUnwrap(try cell(2).accessibilityValue() as? String).contains("未推送"))

        // 推送后清空。
        harness.apply(selected: nil, unpushed: [])
        XCTAssertFalse(try cell(0).isUnpushed)
        XCTAssertEqual(harness.coordinator.reloadCount, 1)

        // 换代时与新集合同一次 apply：重载出来的行直接带标识。
        harness.list = CommitList(commits: CommitFactory.commits(50, salt: 3), generation: 2)
        harness.apply(selected: nil, unpushed: [harness.list.commits[0].sha])
        table.layoutSubtreeIfNeeded()
        XCTAssertTrue(try cell(0).isUnpushed)
        XCTAssertFalse(try cell(1).isUnpushed)
    }

    @MainActor func testUnrelatedUpdatesDoNotReload() async throws {
        let harness = await Harness(count: 40_000)
        defer { harness.close() }
        let table = try XCTUnwrap(harness.coordinator.table)
        XCTAssertEqual(harness.coordinator.reloadCount, 1, "首次 apply 整表载入一次")

        // 每秒 20 次装饰更新 × 10 秒：同一个列表对象，一次重载 / 追加都不该有。
        for version in 1...200 { harness.apply(selected: nil, version: version) }
        XCTAssertEqual(harness.coordinator.reloadCount, 1)
        XCTAssertEqual(harness.coordinator.insertCount, 0)

        // 选中经 sha → 行号索引同步。
        harness.apply(selected: CommitFactory.sha(39_999), version: 201)
        XCTAssertEqual(table.selectedRow, 39_999)

        // 翻页：同一代、前缀不变、数量变多 → 只追加。
        harness.list = CommitList(commits: harness.list.commits + CommitFactory.commits(200, salt: 1), generation: 1)
        harness.apply(selected: CommitFactory.sha(39_999), version: 202)
        XCTAssertEqual(harness.coordinator.insertCount, 1)
        XCTAssertEqual(harness.coordinator.reloadCount, 1)
        XCTAssertEqual(table.numberOfRows, 40_200)

        // 内容一样但换了个新的列表对象（`HistoryModel` 重新包了一次）：数量与末尾 sha 没变就不重载。
        harness.list = CommitList(commits: harness.list.commits, generation: 1)
        harness.apply(selected: CommitFactory.sha(39_999), version: 203)
        XCTAssertEqual(harness.coordinator.reloadCount, 1)

        // 换代（顶部变了）：整表重载一次。
        harness.list = CommitList(commits: CommitFactory.commits(100, salt: 2), generation: 2)
        harness.apply(selected: nil, version: 204)
        XCTAssertEqual(harness.coordinator.reloadCount, 2)
        XCTAssertEqual(table.numberOfRows, 100)
        XCTAssertEqual(table.selectedRow, -1)
    }

    @MainActor func testApplyCostDoesNotScaleWithRowCount() async throws {
        guard UIProbe.fastestScreen != nil else { throw XCTSkip("没有屏幕，计时探针需要屏内窗口") }
        let small = await Harness(count: 400)
        defer { small.close() }
        let large = await Harness(count: 40_000)
        defer { large.close() }
        // 先各热身一轮（建索引、首帧），再交替量三轮取中位数。
        _ = small.timeUpdates(rounds: 200, rows: (10, 390))
        _ = large.timeUpdates(rounds: 200, rows: (10, 39_990))
        var smallTimes: [Double] = [], largeTimes: [Double] = []
        for _ in 0..<3 {
            smallTimes.append(small.timeUpdates(rounds: 1_000, rows: (10, 390)))
            largeTimes.append(large.timeUpdates(rounds: 1_000, rows: (10, 39_990)))
        }
        let s = smallTimes.sorted()[1], l = largeTimes.sorted()[1]
        let ratio = l / max(s, 0.5)
        print(String(format: "[commit-table] apply 400 行 %.1fµs / 4 万行 %.1fµs，比值 %.2f（上限 %.1f）", s, l, ratio, Self.applyRatioBudget))
        XCTAssertLessThan(ratio, Self.applyRatioBudget)
        XCTAssertEqual(large.coordinator.reloadCount, 1)
    }
}
