import AppKit
import GitKit
import HostingKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 提交详情头部（历史页、图谱页共用）、diff 一行工具条、分支页「最近提交」点开详情。真实 git（`UIFixture` 隔离配置）。
    @Suite("提交详情与 diff 工具条")
    struct CommitDetail {
        static let longBody = (1...40).map { "Line \($0) of a long description." }.joined(separator: "\n")

        /// 两个提交：只有标题的 `Only a title`（a.txt）、带 40 行说明和共同作者的 `Long change`（b.txt 3 行）。
        private func makeRepository(_ fixture: UIFixture) async throws -> (RepositoryModel, title: String, long: String) {
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["a.txt": "one\n"], message: "Only a title", in: url)
            let titleOnly = try await fixture.git("rev-parse", "HEAD", in: url)
            try await fixture.commit(["b.txt": "1\n2\n3\n"],
                                     message: "Long change\n\n\(Self.longBody)\n\nCo-authored-by: Alice <alice@example.com>", in: url)
            let long = try await fixture.git("rev-parse", "HEAD", in: url)
            let model = try await fixture.openRepository(url)
            return (model, titleOnly, long)
        }

        private func frame(_ label: String, in window: NSWindow) async -> NSRect? {
            guard let node = await UIProbe.waitForNode(in: window, where: { $0.label == label }) else { return nil }
            return UIProbe.windowFrame(of: node, in: window)
        }

        @Test("历史页头部：长说明收起时限高 + 「展开」，展开后仍有上限；元信息整合署名 / 短 sha / 行数；只有标题时不留空白")
        func historyHeader() async throws {
            let fixture = try UIFixture()
            let (model, titleOnly, long) = try await makeRepository(fixture)
            let window = await UIProbe.mount(HistoryView(repository: model).environment(HostingServices.live(isRunningTests: true)),
                                             size: NSSize(width: 1200, height: 800))
            defer { model.stop(); UIProbe.close(window) }
            let history = model.history
            #expect(await UIProbe.waitUntil { history.commits.count == 2 })

            history.select(sha: long, repository: model.root, client: model.client)
            #expect(await UIProbe.waitUntil { history.detail?.commit.sha == long && history.detail?.stats != nil })
            #expect(history.detail?.stats == GitDiffStat(added: 3, removed: 0))

            // 元信息：署名含共同作者、短 sha 按钮、行数；不再有单独的「作者」行。
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("Alice <alice@example.com>") } != nil)
            let short = String(long.prefix(7))
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "复制 SHA \(short)" } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "增加 3 行，删除 0 行" } != nil)
            #expect(!UIProbe.nodes(in: window).contains { $0.label == "作者" })

            // 收起：头部高度有上限（文件列表就在下面，不被挤走）。
            let expand = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "展开" }, "长说明没有「展开」")
            let title = try #require(await frame("Long change", in: window))
            let files = try #require(await frame("改动的文件", in: window))
            let collapsed = title.maxY - files.maxY
            #expect(collapsed > 0 && collapsed < 260, "收起时头部高 \(collapsed)")

            // 展开：变高，但在上限内滚动。
            #expect(expand.press())
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "收起" } != nil)
            await UIProbe.settle(200)
            // 展开后标题和说明在同一个文本视图里（能一起选中），头部的顶就是它的顶。
            let content = try #require(window.contentView)
            let expandedText = try #require(UIProbe.views(of: NSTextView.self, in: content).first { $0.string.hasPrefix("Long change\n") })
            #expect(expandedText.string.contains(Self.longBody), "展开后应是全文")
            let textScroll = try #require(expandedText.enclosingScrollView)
            let expandedTitle = textScroll.convert(textScroll.bounds, to: nil)
            let expandedFiles = try #require(await frame("改动的文件", in: window))
            let expanded = expandedTitle.maxY - expandedFiles.maxY
            #expect(expanded > collapsed, "展开后 \(expanded) 不比收起 \(collapsed) 高")
            #expect(expanded < 400, "展开后头部高 \(expanded)，没有上限")

            // 只有标题：不出「展开」，头部紧凑。
            history.select(sha: titleOnly, repository: model.root, client: model.client)
            #expect(await UIProbe.waitUntil { history.detail?.commit.sha == titleOnly })
            let onlyTitle = try #require(await frame("Only a title", in: window))
            let onlyFiles = try #require(await frame("改动的文件", in: window))
            await UIProbe.settle(150)
            #expect(!UIProbe.nodes(in: window).contains { $0.isButton && ($0.label == "展开" || $0.label == "收起") })
            #expect(onlyTitle.maxY - onlyFiles.maxY < 110, "只有标题时头部高 \(onlyTitle.maxY - onlyFiles.maxY)")
        }

        @Test("diff 工具条一行：文件路径、+/− 与查找 / 统一 · 并排同一行")
        func diffToolbarSingleRow() async throws {
            let fixture = try UIFixture()
            let (model, _, long) = try await makeRepository(fixture)
            let window = await UIProbe.mount(HistoryView(repository: model).environment(HostingServices.live(isRunningTests: true)),
                                             size: NSSize(width: 1200, height: 800))
            defer { model.stop(); UIProbe.close(window) }
            let history = model.history
            #expect(await UIProbe.waitUntil { history.commits.count == 2 })
            history.select(sha: long, repository: model.root, client: model.client)
            #expect(await UIProbe.waitUntil { if case .loaded(.text) = history.diff.state { true } else { false } })

            let path = try #require(await frame("b.txt", in: window), "工具条没有文件路径")
            let split = try #require(await UIProbe.waitForNode(in: window) { $0.label == "并排" })
            let find = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "查找" })
            let splitFrame = try #require(UIProbe.windowFrame(of: split, in: window))
            let findFrame = try #require(UIProbe.windowFrame(of: find, in: window))
            #expect(abs(path.midY - splitFrame.midY) < 4, "路径 \(path) 与分段控件 \(splitFrame) 不在一行")
            #expect(abs(findFrame.height - DiffToolbarMetrics.controlHeight) < 1, "查找钮高 \(findFrame.height)")
            #expect(abs(findFrame.midY - splitFrame.midY) < 2, "查找钮与分段控件没对齐")
        }

        @Test("diff 工具条窄宽度：统一 / 并排收成图标（无障碍标签不变）；diff 首行贴着凹槽顶边")
        func diffToolbarCompact() async throws {
            let fixture = try UIFixture()
            let preferences = DiffPreferences(defaults: fixture.defaults)
            let slot = DiffSlot(preferences: preferences)
            let file = try #require(try GitDiffParser.parse(UITests.DiffViewBehavior.diff).first)
            slot.show(.text(DiffLayout(file: file)))
            func width(at size: NSSize) async throws -> CGFloat {
                let window = await UIProbe.mount(
                    DiffContentView(slot: slot, onForceLoad: {}, header: .init(path: "f.txt", placeholder: "-"))
                        .environment(\.diffPreferences, preferences),
                    size: size)
                defer { UIProbe.close(window) }
                let split = try #require(await UIProbe.waitForNode(in: window) { $0.label == "并排" })
                await UIProbe.settle(100)
                let content = try #require(window.contentView)
                let container = try #require(UIProbe.views(of: DiffContainerView.self, in: content).first)
                #expect(container.document.geometry.y(forRow: 0) == 0)
                return try #require(UIProbe.windowFrame(of: split, in: window)).width
            }
            let wide = try await width(at: NSSize(width: 900, height: 400))
            let narrow = try await width(at: NSSize(width: 420, height: 400))
            #expect(narrow < wide, "窄宽度下分段没收成图标：\(narrow) vs \(wide)")
            #expect(narrow <= 30)
        }

        @Test("工具条的动作：宽时是文字按钮、窄时收成图标，名字不变；禁用时按不动；很长的路径先截断，不挤掉按钮")
        func diffToolbarActions() async throws {
            let preferences = DiffPreferences(defaults: try UIFixture().defaults)
            let slot = DiffSlot(preferences: preferences)
            slot.show(.text(DiffLayout(file: try #require(try GitDiffParser.parse(UITests.DiffViewBehavior.diff).first))))
            var runs: [String] = []
            func input(disabled: Bool) -> DiffToolbarView.Input {
                .init(header: .init(path: String(repeating: "很长的目录/", count: 30) + "f.txt", statusCode: "M", detail: "未暂存"), actions: [
                    .init(title: "丢弃文件…", systemImage: "arrow.uturn.backward", style: .ghost, disabled: disabled) { runs.append("丢弃") },
                    .init(title: "暂存文件", systemImage: "plus.square", disabled: disabled) { runs.append("暂存") },
                ])
            }
            let toolbar = DiffToolbarView(slot: slot, preferences: preferences)
            let window = await UIProbe.mount(AppKitPane { toolbar }.frame(height: DiffToolbarMetrics.rowHeight), size: NSSize(width: 900, height: 60))
            defer { UIProbe.close(window) }
            toolbar.show(input(disabled: false))
            for width in [900.0, 420] {
                window.setContentSize(NSSize(width: width, height: 60))
                await UIProbe.settle(200)
                let stage = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "暂存文件" }, "宽 \(width)")
                let frame = try #require(UIProbe.windowFrame(of: stage, in: window))
                #expect(frame.maxX <= width + 1 && frame.minX > 0, "宽 \(width)：按钮 \(frame)")
                #expect(width > 500 ? frame.width > 40 : frame.width < 30, "宽 \(width)：按钮 \(frame)")
                #expect(stage.press())
            }
            #expect(runs == ["暂存", "暂存"])
            toolbar.show(input(disabled: true))
            #expect(UIProbe.button("暂存文件", in: window)?.press() != true)
            #expect(runs.count == 2)
        }

        @Test("图谱页详情与历史页同一个头部：署名、短 sha、展开")
        func graphHeader() async throws {
            let fixture = try UIFixture()
            let (model, _, long) = try await makeRepository(fixture)
            let window = await UIProbe.mount(GraphView(repository: model).environment(HostingServices.live(isRunningTests: true)),
                                             size: NSSize(width: 1200, height: 800))
            defer { model.stop(); UIProbe.close(window) }
            #expect(await UIProbe.waitUntil { model.graph.hasLoaded && model.graph.snapshot.row(of: long) != nil })
            model.graph.select(sha: long)
            #expect(await UIProbe.waitUntil { model.graph.detail.stats == GitDiffStat(added: 3, removed: 0) })
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "复制 SHA \(long.prefix(7))" } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("Alice <alice@example.com>") } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "展开" } != nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "增加 3 行，删除 0 行" } != nil)
        }

        @Test("分支页最近提交：点一行就在本页看提交详情（改动文件 | diff），不跳页；返回回到最近提交；右键有复制 SHA")
        func branchRecentCommits() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "Initial commit", in: url)
            try await fixture.git("branch", "feature/login", in: url)
            try await fixture.commit(["README.md": "hello\nworld\n"], message: "Update readme", in: url)
            try await fixture.git("checkout", "--quiet", "feature/login", in: url)
            try await fixture.commit(["login.swift": "struct Login {}\n"], message: "Add login screen", in: url)
            try await fixture.git("checkout", "--quiet", "main", in: url)
            let model = try await fixture.openRepository(url)
            var sections: [WorkspaceSection] = []
            model.onRequestSection = { sections.append($0) }
            let window = await UIProbe.mount(BranchesView(repository: model).environment(HostingServices.live(isRunningTests: true)),
                                             size: NSSize(width: 1000, height: 600))
            defer { model.stop(); UIProbe.close(window) }
            #expect(await UIProbe.waitUntil { model.branches.count == 2 })

            // 别的分支独有的提交也一样在本页看。
            let feature = try #require(model.branches.first { $0.name == "feature/login" })
            model.branchesPage.select(feature, repository: model.root, client: model.client, remoteNames: model.remoteNames)
            let loginSHA = try await fixture.git("rev-parse", "feature/login", in: url)
            // 行的标签以短 sha 开头（左栏分支行的副标题也含提交标题，按短 sha 区分）。
            let login = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.hasPrefix(String(loginSHA.prefix(7))) },
                                     "最近提交的行不是可按的按钮")
            #expect(login.press())
            #expect(await UIProbe.waitUntil { model.branchesPage.commitDetail.selectedSHA == loginSHA })
            #expect(await UIProbe.waitUntil { model.branchesPage.commitDetail.selectedFilePath == "login.swift" })
            #expect(sections.isEmpty, "不该跳去别的页：\(sections)")
            #expect(model.graph.selectedSHA == nil && model.history.selectedSHA == nil)

            // 返回：回到分支信息与最近提交。
            let back = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("的最近提交") })
            #expect(back.press())
            #expect(await UIProbe.waitUntil { model.branchesPage.commitDetail.commit == nil })
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.hasPrefix(String(loginSHA.prefix(7))) } != nil)

            // 换分支时关掉提交详情。
            let main = try #require(model.branches.first { $0.name == "main" })
            model.branchesPage.showCommit(try #require(model.branchesPage.recentCommits.first), repository: model.root, client: model.client)
            model.branchesPage.select(main, repository: model.root, client: model.client, remoteNames: model.remoteNames)
            #expect(model.branchesPage.commitDetail.commit == nil)

            // 右键菜单复用历史页的引用类操作。
            let commit = try #require(model.branchesPage.recentCommits.first)
            let titles = HistoryMenus.referenceEntries(commit, repository: model).map(\.title)
            #expect(titles.starts(with: ["复制 SHA", "复制标题", "在图谱中定位"]))
        }
    }
}

extension UITests {
    /// 提交详情头部第一行：署名和 CI 徽标。
    @Suite("署名与 CI 徽标")
    struct CommitIdentity {
        @Test("署名占满余下的宽度，窄了截文字不撑开；没有托管服务时不出 CI 徽标")
        func identityRowAdapts() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["a.txt": "one\n"], message: "First", in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            let window = await UIProbe.mount(HistoryView(repository: model).environment(HostingServices.live(isRunningTests: true)), size: NSSize(width: 1000, height: 600))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitUntil { !model.history.commits.isEmpty })
            let commit = try #require(model.history.commits.first)
            let view = CommitIdentityView(repository: model, hosting: nil)
            view.show(commit)
            for width in [600.0, 160] {
                #expect(view.height(for: width) == 20)
                view.frame = NSRect(x: 0, y: 0, width: width, height: 20)
                view.layoutSubtreeIfNeeded()
                let authors = try #require(UIProbe.views(of: CommitAuthorsView.self, in: view).first)
                #expect(abs(authors.frame.width - width) < 0.5)
                #expect(authors.accessibilityLabel()?.contains(commit.author.email) == true)
            }
            #expect(UIProbe.views(of: CommitChecksBadge.self, in: view).first?.isHidden ?? true)
        }

        @Test("CI 浮层：检查很多时列表限高，少时贴内容；换成没有检查时收起列表")
        func checksPanelHeight() {
            func summary(_ count: Int) -> CommitStatusSummary {
                CommitStatusSummary(state: .success, checks: (0..<count).map { CommitCheck(source: .status, name: "check \($0)", state: .success, rawState: "success", description: "ok") })
            }
            let panel = CommitChecksPanelView(.floating, hasRefresh: true)
            var heights: [CGFloat] = []
            for count in [2, 6, 200] {
                panel.show(summary: summary(count), entry: nil, isRefreshing: false)
                heights.append(panel.height(for: CommitChecksPanel.width))
            }
            #expect(heights == heights.sorted() && heights[0] < heights[1])
            #expect(heights[2] < 360, "再多也不超过上限：\(heights)")
            panel.show(summary: nil, entry: .init(summary: nil, fetchedAt: Date(), failed: false), isRefreshing: false)
            #expect(panel.height(for: CommitChecksPanel.width) < heights[0])
        }
    }
}
