import AppKit
import Foundation
import Testing
@testable import uGit

extension UITests {
    /// 标题栏的分支下拉：按下当前分支 → 子面板列出本地分支 → 按另一个分支即切过去（工作区干净，不弹窗）。
    @Suite("标题栏分支下拉")
    struct BranchPicker {
        @Test("按分支行切换分支；「管理分支」进分支页")
        func switchesBranch() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            try await fixture.git("branch", "feature", in: url)
            try fixture.seed([url.path])
            let model = fixture.makeWindowModel()
            let window = await UIProbe.mount(MainWindowView(window: model), size: NSSize(width: 1100, height: 700))
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }
            model.open(path: url.path)
            #expect(await UIProbe.waitUntil { (model.repository?.branches.count ?? 0) >= 2 })

            let trigger = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("当前分支 main") },
                                       "标题栏的分支不是可按的下拉触发器")
            // 触发器是随仓库打开刚建的 AppKit 视图：读屏树里先有它，下一拍才挂进窗口，没挂上时按了没反应。
            await UIProbe.settle()
            #expect(trigger.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            let panel = try #require(window.childWindows?.first?.contentView)
            var feature: UIProbe.Node?
            await UIProbe.waitUntil {
                feature = UIProbe.nodes(in: panel).first { $0.identifier == "branch-picker-row:refs/heads/feature" }
                return feature != nil
            }
            #expect(UIProbe.nodes(in: panel).contains { $0.identifier == "branch-picker-row:refs/heads/main" })
            #expect(try #require(feature).press())
            #expect(await UIProbe.waitUntil { model.repository?.currentBranchName == "feature" })
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty }, "选了分支后下拉应收起")

            // 再打开，按「管理分支」进分支页。UDDropdown 收起后 0.25 秒内再按触发器会被去抖吞掉（防同一下点击
            // 收起又打开），刚收起就按偶尔落进这个窗口，先等过去。
            await UIProbe.settle(400)
            let again = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("当前分支 feature") })
            #expect(again.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            let panel2 = try #require(window.childWindows?.first?.contentView)
            var manage: UIProbe.Node?
            await UIProbe.waitUntil {
                manage = UIProbe.nodes(in: panel2).first { $0.isButton && $0.label.contains("管理分支") }
                return manage != nil
            }
            #expect(try #require(manage).press())
            #expect(await UIProbe.waitUntil { model.section == .branches })
        }
    }
}
