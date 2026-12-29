import AppKit
import Testing
@testable import uGit

extension UITests {
    /// ⌘K 在当前仓库里搜：分支 / 提交 / 文件 / 命令，分组显示，键盘跨组移动，选中后走已有入口。
    @Suite("⌘K 仓库内搜索")
    struct CommandPalette {
        /// 一个真实仓库：两个提交、`feature` 分支、两个文件；打开并等首轮刷新。
        private func makeModel(dirty: Bool = false) async throws -> (UIFixture, WindowModel, URL) {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("palette-repo")
            try await fixture.commit(["README.md": "hello\n", "Sources/App/Login.swift": "// login\n"], message: "init", in: url)
            try await fixture.commit(["README.md": "hello world\n"], message: "修复登录跳转", in: url)
            try await fixture.git("branch", "feature/search", in: url)
            if dirty {
                try "changed\n".write(to: url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            }
            let other = try fixture.makeDirectory("other-repo")
            try fixture.seed([url.path, other.path])
            let model = fixture.makeWindowModel()
            model.open(path: url.path)
            let repository = try #require(model.repository)
            #expect(await UIProbe.waitUntil { repository.lastRefreshedAt != nil && repository.branches.count >= 2 })
            if dirty { #expect(await UIProbe.waitUntil { repository.hasLocalChanges }) }
            model.isSwitcherPresented = true
            return (fixture, model, url)
        }

        private func mount(_ model: WindowModel) async -> NSWindow {
            let window = await UIProbe.mount(RepositorySwitcher(window: model), size: NSSize(width: 900, height: 700))
            // 按键监视器要等 `updateNSView` 接上 handlers；索引读完后再输入，结果才包含文件与提交。
            await UIProbe.settle()
            if let repository = model.repository {
                await repository.paletteIndex.waitUntilLoaded()
                await UIProbe.settle()
            }
            return window
        }

        private func type(_ text: String, in window: NSWindow) async throws {
            let content = try #require(window.contentView)
            let field = try #require(UIProbe.editableTextFields(in: content).first)
            #expect(field.placeholderString == "搜索仓库、分支、tag、提交、文件或命令")
            await UIProbe.type(text, into: field, in: window)
        }

        @Test("空查询：分组列出最近仓库、分支和页面跳转；↓ 跨过组边界")
        func defaultsAndCrossGroupNavigation() async throws {
            let (fixture, model, url) = try await makeModel()
            let window = await mount(model)
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "switcher-row:\(url.path)" } != nil)
            #expect(UIProbe.node(identifier: "palette-row:branches:refs/heads/feature/search", in: window) != nil)
            #expect(UIProbe.node(identifier: "palette-row:commands:section.history", in: window) != nil)
            #expect(UIProbe.nodes(in: window).contains { $0.label == "分支" }, "有分组标题")

            // 两个仓库 → 第三行是分支组的第一项。
            await UIProbe.press(UIProbe.Key.down, in: window)
            await UIProbe.press(UIProbe.Key.down, in: window)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)
            #expect(await UIProbe.waitUntil { model.repository?.currentBranchName == "feature/search" })
            #expect(!model.isSwitcherPresented)
        }

        @Test("搜分支 ↩ 切换过去（工作区干净，不弹窗）")
        func switchesBranch() async throws {
            let (fixture, model, _) = try await makeModel()
            let window = await mount(model)
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            try await type("feature/se", in: window)
            #expect(await UIProbe.waitUntil { model.isSwitcherPresented })
            await UIProbe.press(UIProbe.Key.returnKey, in: window)

            #expect(!model.isSwitcherPresented)
            #expect(await UIProbe.waitUntil { model.repository?.currentBranchName == "feature/search" })
        }

        @Test("工作区有改动时选分支：照常问「带走 / 留下」，不直接切")
        func dirtySwitchAsks() async throws {
            let (fixture, model, _) = try await makeModel(dirty: true)
            let window = await mount(model)
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            try await type("feature", in: window)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)

            let repository = try #require(model.repository)
            guard case .switchWithChanges(let target)? = repository.branchDialog else {
                Issue.record("应弹「带走 / 留下」，实际：\(String(describing: repository.branchDialog))")
                return
            }
            #expect(target == .local("feature/search"))
            #expect(repository.currentBranchName == "main")
        }

        @Test("搜提交标题 ↩：进历史页并选中该提交")
        func showsCommit() async throws {
            let (fixture, model, url) = try await makeModel()
            let window = await mount(model)
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }
            let sha = try await fixture.git("rev-parse", "HEAD", in: url)

            try await type("登录跳转", in: window)
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "palette-row:commits:\(sha)" } != nil)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)

            #expect(model.section == .history)
            #expect(await UIProbe.waitUntil { model.repository?.history.selectedSHA == sha })
        }

        @Test("搜文件 ↩：没有改动的文件在 Finder 中显示；有改动的进「更改」页选中")
        func showsFile() async throws {
            let (fixture, model, url) = try await makeModel(dirty: true)
            var revealed: [URL] = []
            model.revealInFinder = { revealed += $0 }
            let window = await mount(model)
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            try await type("login.sw", in: window)
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "palette-row:files:Sources/App/Login.swift" } != nil)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)
            #expect(revealed.map(\.lastPathComponent) == ["Login.swift"])
            #expect(revealed.first?.deletingLastPathComponent().lastPathComponent == "App")

            model.isSwitcherPresented = true
            let again = await mount(model)
            defer { UIProbe.close(again) }
            try await type("readme", in: again)
            await UIProbe.press(UIProbe.Key.returnKey, in: again)
            #expect(model.section == .changes)
            #expect(await UIProbe.waitUntil { model.repository?.changes.selectedItem?.path == "README.md" })
            _ = url
        }

        @Test("命令：输入页面名 ↩ 跳到该页；英文关键词也能搜")
        func runsSectionCommand() async throws {
            let (fixture, model, _) = try await makeModel()
            let window = await mount(model)
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            try await type("graph", in: window)
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "palette-row:commands:section.graph" } != nil)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)
            #expect(model.section == .graph)
            #expect(!model.isSwitcherPresented)
        }

        @Test("仍能切仓库：输入另一个仓库名 ↩ 打开它")
        func stillOpensRepositories() async throws {
            let (fixture, model, _) = try await makeModel()
            let window = await mount(model)
            defer { model.closeRepository(); UIProbe.close(window); _ = fixture }

            try await type("other-repo", in: window)
            await UIProbe.press(UIProbe.Key.returnKey, in: window)
            #expect(await UIProbe.waitUntil { model.repository?.root.lastPathComponent == "other-repo" })
        }
    }
}
