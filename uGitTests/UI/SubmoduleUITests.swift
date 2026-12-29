import AppKit
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// M6 子模块 / LFS 的界面：更改页顶部的「更新子模块」提示条（AX 按下即更新）、diff 区的子模块说明与两个按钮。
    @Suite("子模块（界面）")
    struct Submodules {
        @Test("更改页：未初始化的子模块出提示条，按「更新子模块」后提示消失")
        func changesBannerUpdates() async throws {
            let fixture = try UIFixture()
            let library = try await fixture.makeRepository("lib")
            try await fixture.commit(["lib.txt": "1\n"], message: "lib 1", in: library)
            let parent = try await fixture.makeRepository("parent")
            try await fixture.commit(["README": "parent\n"], message: "parent", in: parent)
            try await fixture.git("submodule", "add", "--quiet", library.path, "vendor/lib", in: parent)
            try await fixture.git("commit", "--quiet", "--no-verify", "--no-gpg-sign", "-m", "add submodule", in: parent)
            let clone = parent.deletingLastPathComponent().appendingPathComponent("clone")
            try await fixture.git("clone", "--quiet", parent.path, clone.path, in: parent.deletingLastPathComponent())

            let model = try await fixture.openRepository(clone)
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 900, height: 560))
            defer {
                model.stop()
                UIProbe.close(window)
            }
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("vendor/lib 尚未初始化") } != nil)
            let update = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "更新子模块" })
            #expect(update.press())
            #expect(await UIProbe.waitUntil(timeout: .seconds(20)) { model.activity == nil && model.submodules.first?.state == .current })
            #expect(await UIProbe.waitUntil { UIProbe.button("更新子模块", in: window) == nil })
        }

        @Test("diff 区：子模块改动（DiffContent.submodule）显示旧 → 新与 dirty 说明，「打开子模块」「更新到记录的提交」可按；只读时没有按钮")
        func specialDiffButtons() async throws {
            let change = GitSubmoduleChange(path: "vendor/lib", oldSHA: String(repeating: "1", count: 40),
                                            newSHA: String(repeating: "2", count: 40), isDirty: true)
            var opened: [String] = []
            var updated: [String] = []
            let actions = SubmoduleDiffActions(open: { opened.append($0) }, update: { updated.append($0) })
            // 走正式路径：slot 里是 classifier 给的 .submodule，DiffContentView 的穷尽 switch 交给 DiffSubmoduleView。
            let slot = DiffSlot()
            slot.show(.submodule(change))
            let window = await UIProbe.mount(DiffContentView(slot: slot, onForceLoad: {}, submoduleActions: actions),
                                             size: NSSize(width: 600, height: 400))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "子模块 vendor/lib" } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "1111111111" } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("-dirty") } != nil)
            #expect(try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "打开子模块" }).press())
            #expect(try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "更新到记录的提交" }).press())
            #expect(await UIProbe.waitUntil { opened == ["vendor/lib"] && updated == ["vendor/lib"] })

            let readOnly = await UIProbe.mount(DiffContentView(slot: slot, onForceLoad: {}), size: NSSize(width: 600, height: 400))
            defer { UIProbe.close(readOnly) }
            #expect(await UIProbe.waitForNode(in: readOnly) { $0.label == "子模块 vendor/lib" } != nil)
            #expect(UIProbe.button("打开子模块", in: readOnly) == nil)
        }
    }
}
