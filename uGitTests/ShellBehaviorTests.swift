import SwiftUI
import Testing
import UDesignKit
@testable import uGit

/// 窗口外壳的小行为：⌘K 高亮（U3）、刷新指示（U22）、标题栏颜色（U20）。
@Suite("窗口外壳行为")
struct ShellBehaviorTests {
    @Test("U3：⌘K 悬停只改高亮、不请求滚动；键盘移动才请求，且到头再按也是新请求")
    func switcherHighlight() {
        var highlight = SwitcherHighlight()
        highlight.hover(5)
        #expect(highlight.index == 5)
        #expect(highlight.scrollRequest == nil)

        highlight.move(1, count: 10)
        #expect(highlight.index == 6)
        #expect(highlight.scrollRequest == .init(index: 6, serial: 1))
        highlight.hover(2)
        #expect(highlight.scrollRequest?.index == 6, "悬停不改滚动请求")

        highlight.move(100, count: 10)
        #expect(highlight.index == 9)
        let atEnd = highlight.scrollRequest
        highlight.move(1, count: 10)
        #expect(highlight.index == 9)
        #expect(highlight.scrollRequest != atEnd, "到底再按也要能把末行滚回可视区")

        highlight.reset()
        #expect(highlight.index == 0)
        #expect(highlight.scrollRequest == nil)
        highlight.move(1, count: 0)
        #expect(highlight.index == 0)
    }

    @Test("标题栏仓库下拉：无查询不高亮，↓ 从第一行、↑ 从最后一行开始；有查询默认第一行；悬停只改高亮")
    func repositoryPickerHighlight() {
        let keys = ["g|a", "g|b", "g|c"]
        var highlight = RepositoryPickerHighlight()
        #expect(highlight.current(in: keys) == nil, "平时打开下拉不该有一行被点亮")
        highlight.move(-1, in: keys)
        #expect(highlight.current(in: keys) == "g|c")
        highlight.move(1, in: keys)
        #expect(highlight.current(in: keys) == "g|c", "到底不越界")
        #expect(highlight.scrollRequest == .init(key: "g|c", serial: 2), "到底再按也是新的滚动请求")

        highlight.queryDidChange("b")
        #expect(highlight.current(in: keys) == "g|a", "有查询时 ↩ 打开第一个命中的")
        #expect(highlight.scrollRequest == nil)
        highlight.move(1, in: keys)
        #expect(highlight.current(in: keys) == "g|b", "从默认的第一行往下挪")

        highlight.hover("g|c")
        #expect(highlight.current(in: keys) == "g|c")
        #expect(highlight.scrollRequest?.key == "g|b", "悬停不请求滚动")
        #expect(highlight.current(in: ["g|a"]) == "g|a", "选中的行不在结果里时回到默认")

        highlight.queryDidChange("  ")
        #expect(highlight.current(in: keys) == nil, "清空查询回到不高亮")
        highlight.move(1, in: [])
        #expect(highlight.current(in: keys) == nil)
    }

    @Test("U22：后台刷新超过延迟才显示转圈，提前结束就不显示")
    @MainActor
    func backgroundRefreshIndicatorIsDelayed() async {
        let indicator = RefreshIndicator(delay: .milliseconds(120))
        indicator.begin(manual: false)
        #expect(!indicator.isVisible)
        try? await Task.sleep(for: .milliseconds(40))
        indicator.end()
        try? await Task.sleep(for: .milliseconds(200))
        #expect(!indicator.isVisible, "很快跑完的后台刷新不该闪转圈")

        indicator.begin(manual: false)
        #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { indicator.isVisible })
        #expect(!indicator.isManualRun)
        indicator.end()
        #expect(!indicator.isVisible)
    }

    @Test("U22：手动刷新立即显示；后台刷新途中按 ⌘R 也立即显示并算作手动")
    @MainActor
    func manualRefreshIndicatorIsImmediate() {
        let indicator = RefreshIndicator(delay: .seconds(60))
        indicator.begin(manual: true)
        #expect(indicator.isVisible)
        #expect(indicator.isManualRun)
        indicator.end()

        indicator.begin(manual: false)
        #expect(!indicator.isVisible)
        indicator.promoteToManual()
        #expect(indicator.isVisible)
        #expect(indicator.isManualRun)
        indicator.end()
        indicator.promoteToManual()
        #expect(!indicator.isVisible, "没有刷新在跑时 promote 不该点亮")
    }

    @Test("U22：真实仓库——后台刷新不改状态栏的「已刷新」时间，手动刷新才改")
    @MainActor
    func statusBarTimeOnlyOnManualRefresh() async throws {
        let fixture = try UIFixture()
        let url = try await fixture.makeRepository("repo")
        let model = try await fixture.openRepository(url)
        defer { model.stop() }
        #expect(await UIProbe.waitUntil { model.statusRefreshedAt != nil && !model.isRefreshing })
        let first = try #require(model.statusRefreshedAt)

        try await Task.sleep(for: .milliseconds(20))
        model.refreshOnActivation()   // 后台（去抖）刷新
        #expect(await UIProbe.waitUntil { model.lastRefreshedAt.map { $0 > first } == true && !model.isRefreshing })
        #expect(model.statusRefreshedAt == first)

        model.refreshNow()
        #expect(model.refreshIndicator.isVisible, "手动刷新立即显示转圈")
        #expect(await UIProbe.waitUntil { model.statusRefreshedAt.map { $0 > first } == true })
        #expect(await UIProbe.waitUntil { !model.refreshIndicator.isVisible })
    }

    @Test("U20：标题文字窗口在前台用主文字色，退到后台变灰")
    @MainActor
    func titleColors() {
        // 是否在前台由 `WindowActivityReader` 判断（打开标题栏下拉不算失焦，见 TitleBarActivityTests）。
        #expect(TitleBarStyle.primary(true) == UD.text)
        #expect(TitleBarStyle.primary(false) == UD.text3)
        #expect(TitleBarStyle.secondary(true) == UD.text2)
        #expect(TitleBarStyle.secondary(false) == UD.text4)
    }
}
