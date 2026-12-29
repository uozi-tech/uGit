import Foundation
import Testing
@testable import uGit

/// U16：每个窗口按 `@SceneStorage` 记下的仓库和页各自恢复；没有记录时只有 App 的第一个窗口打开
/// 最近一次的仓库，⌘N 新开的窗口显示欢迎页（不再所有窗口都打开同一个「最近一次」）。
@Suite("多窗口恢复")
struct WindowRestorationTests {
    @Test("恢复计划：有记录按记录；没记录时第一个窗口打开最近一次，其余是欢迎页")
    func plan() {
        typealias R = WindowModel.Restoration
        #expect(R.plan(scenePath: "/r/a", sceneSection: "history", isFirstWindow: false) == .repository(path: "/r/a", section: .history))
        #expect(R.plan(scenePath: "/r/a", sceneSection: "", isFirstWindow: true) == .repository(path: "/r/a", section: nil))
        #expect(R.plan(scenePath: "/r/a", sceneSection: "nonsense", isFirstWindow: true) == .repository(path: "/r/a", section: nil))
        #expect(R.plan(scenePath: "", sceneSection: "history", isFirstWindow: true) == .lastOpened)
        #expect(R.plan(scenePath: "", sceneSection: "", isFirstWindow: false) == .welcome)
    }

    @Test("两个窗口各自恢复到自己的仓库和页；新窗口是欢迎页")
    @MainActor
    func windowsRestoreIndependently() async throws {
        let fixture = try UIFixture()
        let alpha = try await fixture.makeRepository("alpha")
        let beta = try await fixture.makeRepository("beta")
        _ = await fixture.library.add([alpha, beta])
        fixture.library.markOpened(path: beta.path)   // 最近一次是 beta

        let first = fixture.makeWindowModel()
        first.restore(.plan(scenePath: alpha.path, sceneSection: "branches", isFirstWindow: true), isFirstWindow: true)
        let second = fixture.makeWindowModel()
        second.restore(.plan(scenePath: beta.path, sceneSection: "stashes", isFirstWindow: false), isFirstWindow: false)
        let fresh = fixture.makeWindowModel()
        fresh.restore(.plan(scenePath: "", sceneSection: "", isFirstWindow: false), isFirstWindow: false)
        defer { first.closeRepository(); second.closeRepository() }

        #expect(first.repository?.root.path == alpha.path)
        #expect(first.section == .branches)
        #expect(second.repository?.root.path == beta.path)
        #expect(second.section == .stashes)
        #expect(fresh.repository == nil)
    }

    @Test("记下的仓库已从列表移除：第一个窗口退回最近一次，其余是欢迎页")
    @MainActor
    func removedRepositoryFallsBack() async throws {
        let fixture = try UIFixture()
        let alpha = try await fixture.makeRepository("alpha")
        _ = await fixture.library.add([alpha])
        fixture.library.markOpened(path: alpha.path)

        let first = fixture.makeWindowModel()
        first.restore(.repository(path: "/nowhere/gone", section: .history), isFirstWindow: true)
        let other = fixture.makeWindowModel()
        other.restore(.repository(path: "/nowhere/gone", section: .history), isFirstWindow: false)
        defer { first.closeRepository() }

        #expect(first.repository?.root.path == alpha.path)
        #expect(other.repository == nil)
    }
}
