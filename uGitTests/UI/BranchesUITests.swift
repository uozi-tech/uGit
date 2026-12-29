import AppKit
import GitKit
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 分支页：真实临时仓库（隔离配置的 git），经 AX 按分支行、在过滤框里打字。
    @Suite("分支页")
    struct Branches {
        /// main：2 个提交；feature/login：在 main 第 1 个提交上再加 2 个提交。
        private func open(_ fixture: UIFixture) async throws -> RepositoryModel {
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "Initial commit", in: url)
            try await fixture.git("branch", "feature/login", in: url)
            try await fixture.commit(["README.md": "hello\nworld\n"], message: "Update readme", in: url)
            try await fixture.git("checkout", "--quiet", "feature/login", in: url)
            try await fixture.commit(["login.swift": "struct Login {}\n"], message: "Add login screen", in: url)
            try await fixture.commit(["login.swift": "struct Login { var user = \"\" }\n"], message: "Remember user", in: url)
            try await fixture.git("checkout", "--quiet", "main", in: url)

            let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
            await model.start()
            let loaded = await UIProbe.waitUntil { model.branches.count == 2 }
            try #require(loaded, "分支没加载出来：\(model.errorMessage ?? "-")")
            return model
        }

        @Test("U14：refs 还没读到时显示「正在载入…」而不是「还没有分支」；读到后显示分支")
        func loadingIsNotEmpty() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "Initial commit", in: url)
            let model = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
            let window = await UIProbe.mount(BranchesView(repository: model), size: NSSize(width: 900, height: 500))
            let stash = await UIProbe.mount(StashView(repository: model), size: NSSize(width: 900, height: 500))
            defer { model.stop(); UIProbe.close(window); UIProbe.close(stash) }

            #expect(await UIProbe.waitForNode(in: window) { $0.label == "正在载入…" } != nil)
            #expect(!UIProbe.nodes(in: window).contains { $0.label == "还没有分支" })
            #expect(await UIProbe.waitForNode(in: stash) { $0.label == "正在载入…" } != nil)
            #expect(!UIProbe.nodes(in: stash).contains { $0.label == "没有储藏" })

            await model.start()
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("main") } != nil)
            #expect(await UIProbe.waitForNode(in: stash) { $0.label == "没有储藏" } != nil)
        }

        @Test("U14：读 refs 失败时显示原因和「重试」，不显示成空")
        func loadFailureShowsRetry() async throws {
            let fixture = try UIFixture()
            let plain = try fixture.makeDirectory("not-a-repo")
            let model = RepositoryModel(root: plain, environment: fixture.environment, credentials: fixture.credentials)
            await model.start()
            defer { model.stop() }
            #expect(await UIProbe.waitUntil { model.refsError != nil })
            let window = await UIProbe.mount(BranchesView(repository: model), size: NSSize(width: 900, height: 500))
            defer { UIProbe.close(window) }

            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "重试" } != nil)
            #expect(!UIProbe.nodes(in: window).contains { $0.label == "还没有分支" })
        }

        @Test("按分支行：选中它并加载它的最近提交")
        func selectBranchLoadsCommits() async throws {
            let fixture = try UIFixture()
            let model = try await open(fixture)
            let window = await UIProbe.mount(BranchesView(repository: model), size: NSSize(width: 900, height: 500))
            defer { model.stop(); UIProbe.close(window) }

            #expect(model.branchesPage.selectedRef == nil)
            let row = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("feature/login") })
            #expect(row.press())

            let loaded = await UIProbe.waitUntil { model.branchesPage.recentCommits.count == 3 }
            #expect(loaded)
            #expect(model.branchesPage.selectedRef == "refs/heads/feature/login")
            #expect(model.branchesPage.recentCommits.map(\.subject) == ["Remember user", "Add login screen", "Initial commit"])
            // 右栏标题换成了选中的分支。
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "最近提交" } != nil)
        }

        @Test("分支信息在宽窄窗口里都不越界、按钮完整；长分支名折行，高度跟着内容变", arguments: [1200, 780])
        func headerAdapts(width: CGFloat) async throws {
            // 主窗口最窄 900，去掉导航轨和边距，这一页最少也有 840 左右；780 再收紧一点。
            let fixture = try UIFixture()
            let model = try await open(fixture)
            let long = "feature/一个名字很长的分支-with-a-really-long-name-that-keeps-going-and-going"
            try await fixture.git("branch", long, in: model.root)
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.branches.count == 3 })
            let window = await UIProbe.mount(BranchesView(repository: model), size: NSSize(width: width, height: 500))
            defer { model.stop(); UIProbe.close(window) }
            let content = try #require(window.contentView)
            func select(_ name: String) async throws {
                let row = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "branch-row:refs/heads/\(name)" })
                #expect(row.press())
                #expect(await UIProbe.waitUntil { UIProbe.views(of: UDLabel.self, in: content).contains { $0.text == name } })
                #expect(await UIProbe.waitUntil { LayoutAssertions.problems(in: content).isEmpty }, "\(name)：\(LayoutAssertions.problems(in: content))")
            }
            try await select("feature/login")
            func title() -> UDLabel? { UIProbe.views(of: UDLabel.self, in: content).first { $0.style == .section } }
            #expect(try #require(title()).frame.height < 30)
            try await select(long)
            if width < 800 { #expect(await UIProbe.waitUntil { (title()?.frame.height ?? 0) > 35 }, "窄窗口里长分支名没有折行：\(title()?.frame ?? .zero)") }
        }

        @Test("⌘ 点击多选：不触发双击切换，详情显示个数；右键给批量操作；过滤掉的移出多选")
        func multipleSelection() async throws {
            let fixture = try UIFixture()
            let model = try await open(fixture)
            try await fixture.git("branch", "feature/logout", in: model.root)
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.branches.count == 3 })
            let window = await UIProbe.mount(BranchesView(repository: model), size: NSSize(width: 900, height: 500))
            defer { model.stop(); UIProbe.close(window) }
            let page = model.branchesPage

            func center(_ ref: String) async throws -> NSPoint {
                let row = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "branch-row:\(ref)" })
                let frame = try #require(UIProbe.windowFrame(of: row, in: window))
                return NSPoint(x: frame.midX, y: frame.midY)
            }
            let main = "refs/heads/main", login = "refs/heads/feature/login", logout = "refs/heads/feature/logout"
            let loginPoint = try await center(login), logoutPoint = try await center(logout)
            UIProbe.click(at: loginPoint, in: window)
            UIProbe.click(at: logoutPoint, in: window, modifiers: .command)
            #expect(page.selectedRefs == [login, logout] && page.selectedRef == nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "已选 2 个分支" } != nil)

            // 按着 ⌘ 连点：只是增减，不切换分支。
            UIProbe.click(at: logoutPoint, in: window, modifiers: .command)
            UIProbe.click(at: logoutPoint, in: window, modifiers: .command, clickCount: 2)
            #expect(page.selectedRefs == [login, logout] && model.activity == nil)

            let menu = try #require(UIProbe.contextMenu(at: loginPoint, in: window))
            #expect(menu.items.map(\.title) == ["复制 2 个分支名", "删除 2 个分支…"])
            // 没选中的行只管它自己。
            let mainPoint = try await center(main)
            let single = try #require(UIProbe.contextMenu(at: mainPoint, in: window))
            #expect(single.items.contains { $0.title == "重命名…" })

            let content = try #require(window.contentView)
            let field = try #require(UIProbe.editableTextFields(in: content).first)
            await UIProbe.type("logout", into: field, in: window)
            #expect(await UIProbe.waitUntil { page.selectedRefs == [logout] })
        }

        @Test("过滤框：只留名字匹配的分支；全不匹配时显示空状态")
        func filterField() async throws {
            let fixture = try UIFixture()
            let model = try await open(fixture)
            let window = await UIProbe.mount(BranchesView(repository: model), size: NSSize(width: 900, height: 500))
            defer { model.stop(); UIProbe.close(window) }

            func branchRows() -> [String] {
                UIProbe.nodes(in: window).filter { $0.isButton && ($0.label.hasPrefix("main") || $0.label.hasPrefix("feature/login")) }.map(\.label)
            }
            #expect(await UIProbe.waitUntil { branchRows().count == 2 })

            let content = try #require(window.contentView)
            let field = try #require(UIProbe.editableTextFields(in: content).first)
            await UIProbe.type("LOGIN", into: field, in: window)
            #expect(await UIProbe.waitUntil { branchRows().count == 1 })
            #expect(branchRows().first?.hasPrefix("feature/login") == true)

            await UIProbe.type("x", into: field, in: window)
            #expect(await UIProbe.waitUntil { branchRows().isEmpty })
            #expect(UIProbe.nodes(in: window).contains { $0.label == "没有匹配的分支" })
        }
    
        @Test("选分支对话框：从分支行发起即预选并给出预览，当前分支不在候选里；确认后合并")
        func chooseBranchDialog() async throws {
            let fixture = try UIFixture()
            let model = try await open(fixture)
            let feature = try #require(model.branches.first { $0.name == "feature/login" })
            let window = await UIProbe.mount(BranchDialogView(repository: model, dialog: .chooseBranch(.merge, preselected: feature)),
                                             size: NSSize(width: 700, height: 600))
            defer { model.stop(); UIProbe.close(window) }

            // main 有 1 个独有提交，feature/login 有 2 个，改的文件不同。
            let preview = await UIProbe.waitForNode(in: window) { $0.identifier == "choose-branch-preview" && $0.label.contains("将把 2 个提交合并进 main，不会有冲突") }
            #expect(preview != nil, "预览没出来：\(UIProbe.node(identifier: "choose-branch-preview", in: window)?.label ?? "-")")
            #expect(UIProbe.node(identifier: "choose-branch-row:refs/heads/main", in: window) == nil, "当前分支不该出现在候选里")

            let before = model.headBranch?.sha
            let confirm = try #require(UIProbe.button("把 feature/login 合并进来", in: window))
            #expect(confirm.press())
            #expect(await UIProbe.waitUntil { model.activity == nil && model.headBranch?.sha != before })
            #expect(model.alert == nil)
            let merges = try await fixture.git("rev-list", "--count", "--merges", "HEAD", in: model.root)
            #expect(merges.trimmingCharacters(in: .whitespacesAndNewlines) == "1")
        }
}
}
