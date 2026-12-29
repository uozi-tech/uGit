import AppKit
import GitKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 工作区没有改动时 diff 区的「没有本地改动」页：建议按状态挑选，按钮经 AX 驱动真的推送 / 拉取；
    /// 「最近提交」点一条去历史页；内容块竖向居中、窄栏换行。
    /// 不按 Finder / 编辑器 / 网页那几条（会打开外部应用）。
    @Suite("没有本地改动")
    struct NoChanges {
        static func card(_ id: String, in window: NSWindow) -> UIProbe.Node? {
            UIProbe.node(identifier: "no-changes-card:\(id)", in: window)
        }

        @Test("干净的本地仓库：显示空状态与建议（发布仓库 / 编辑器 / Finder）；有改动后换回「选择左侧的文件」")
        func emptyStateAndBack() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            var requested: [WorkspaceSection] = []
            model.onRequestSection = { requested.append($0) }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1100, height: 640))
            defer { UIProbe.close(window) }

            #expect(await UIProbe.waitForNode(in: window) { $0.label == "没有本地改动" } != nil)
            #expect(UIProbe.nodes(in: window).first { $0.label == "选择左侧的文件查看改动" } == nil)
            for id in ["publish-repository", "open-in-editor", "reveal-in-finder"] {
                #expect(Self.card(id, in: window) != nil, "缺少「\(id)」卡片")
            }
            #expect(Self.card("view-on-web", in: window) == nil, "没有托管时不显示「在 GitHub 查看」")
            #expect(UIProbe.nodes(in: window).contains { $0.label.contains("设置 › 集成") }, "没有可用编辑器时说明里提示去设置 › 集成")

            // 发布仓库：切到 PR 页（由窗口接上的回调）。
            let publish = try #require(UIProbe.node(identifier: "no-changes-action:publish-repository", in: window))
            #expect(publish.press())
            #expect(requested == [.pullRequests])

            try "x\n".write(to: url.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
            model.refreshNow()
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "选择左侧的文件查看改动" } != nil,
                    "有改动但没选文件时仍提示选择左侧的文件")
            #expect(UIProbe.node(identifier: "no-local-changes", in: window) == nil)
        }

        @Test("领先上游 → 「推送」卡片，按下真的推送；落后 → 「拉取」卡片，按下真的拉取")
        func pushAndPullCards() async throws {
            let fixture = try UIFixture()
            let bare = try fixture.makeDirectory("remote.git")
            try await fixture.git("init", "--quiet", "--bare", "--initial-branch=main", in: bare)
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            try await fixture.git("remote", "add", "origin", bare.path, in: url)
            try await fixture.git("push", "--quiet", "-u", "origin", "main", in: url)
            try await fixture.commit(["a.txt": "a\n"], message: "second", in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1100, height: 640))
            defer { UIProbe.close(window) }

            let push = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "no-changes-action:push" },
                                    "领先 1 个提交时应建议推送")
            #expect(Self.card("publish-repository", in: window) == nil)
            #expect(push.press())
            #expect(await UIProbe.waitUntil(timeout: .seconds(15)) { model.activity == nil && model.status?.branch.aheadBehind?.ahead == 0 })
            #expect(try await fixture.git("rev-parse", "origin/main", in: url) == fixture.git("rev-parse", "HEAD", in: url))
            #expect(await UIProbe.waitUntil { Self.card("push", in: window) == nil }, "推送后不再建议推送")

            // 本地退回一个提交：落后上游 1 个。
            try await fixture.git("reset", "--quiet", "--hard", "HEAD~1", in: url)
            model.refreshNow()
            let pull = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "no-changes-action:pull" },
                                    "落后 1 个提交时应建议拉取")
            #expect(pull.press())
            #expect(await UIProbe.waitUntil(timeout: .seconds(15)) { model.activity == nil && model.status?.branch.aheadBehind?.behind == 0 })
            #expect(FileManager.default.fileExists(atPath: url.appendingPathComponent("a.txt").path))
        }

        @Test("最近提交：列出当前分支最新的几个提交，点一条去历史页并选中它；「查看全部」去历史页")
        func recentCommits() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            for index in 1...7 {
                try await fixture.commit(["f\(index).txt": "\(index)\n"], message: "commit \(index)", in: url)
            }
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            var requested: [WorkspaceSection] = []
            model.onRequestSection = { requested.append($0) }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1100, height: 820))
            defer { UIProbe.close(window) }

            func commitNodes() -> [UIProbe.Node] {
                UIProbe.nodes(in: window).filter { $0.identifier.hasPrefix("no-changes-commit:") }
            }
            #expect(await UIProbe.waitUntil { commitNodes().count == NoChangesLayout.maxRecentCommits },
                    "栏够高时列出最新的 5 个提交")
            #expect(commitNodes().map(\.label).map { $0.components(separatedBy: "，").first ?? "" }
                    == ["commit 7", "commit 6", "commit 5", "commit 4", "commit 3"])
            #expect(UIProbe.nodes(in: window).contains { $0.label == "最近提交" })
            #expect(UIProbe.node(identifier: "no-changes-summary", in: window)?.label == "分支 main 上没有未提交的改动。")

            // 点第二条：历史页选中它。
            let second = try await fixture.git("rev-parse", "HEAD~1", in: url)
            let row = try #require(UIProbe.node(identifier: "no-changes-commit:\(second)", in: window))
            #expect(row.press())
            #expect(requested == [.history])
            #expect(model.history.selectedSHA == second)

            let all = try #require(UIProbe.node(identifier: "no-changes-open-history", in: window))
            #expect(all.press())
            #expect(requested == [.history, .history])
        }

        @Test("还没有提交的空仓库：没有「最近提交」，状态句说明还没有提交")
        func emptyRepository() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1100, height: 820))
            defer { UIProbe.close(window) }

            let summary = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "no-changes-summary" })
            #expect(summary.label.hasPrefix("仓库还没有提交"))
            await UIProbe.settle(300)
            #expect(UIProbe.node(identifier: "no-changes-recent-commits", in: window) == nil)
            #expect(Self.card("publish-repository", in: window) == nil, "没有提交时不建议发布")
            #expect(Self.card("reveal-in-finder", in: window) != nil)
        }

        // MARK: - 版式（直接挂 NoChangesContent，不碰 git）

        static func content(suggestions: [NoChangesSuggestion], commits: Int) -> some View {
            NoChangesContent(
                summary: "分支 main 上没有未提交的改动。", suggestions: suggestions,
                recent: commits > 0 ? .loaded(CommitFactory.commits(commits)) : .hidden, branch: "main", isBusy: false,
                run: { _ in }, openIntegrationSettings: {}, openCommit: { _ in }, openHistory: {}
            )
            .background(UD.panel)
        }

        @Test("内容块竖向居中偏上：上下都有留白，上面的比下面的少；矮栏放不下最近提交时整段不显示")
        func verticalPlacement() async throws {
            let suggestions: [NoChangesSuggestion] = [.openInEditor(editor: "Zed"), .revealInFinder]
            let window = await UIProbe.mount(Self.content(suggestions: suggestions, commits: 3), size: NSSize(width: 820, height: 760))
            defer { UIProbe.close(window) }
            let title = try #require(await UIProbe.waitForNode(in: window) { $0.label == "没有本地改动" })
            #expect(await UIProbe.waitUntil { UIProbe.nodes(in: window).contains { $0.identifier.hasPrefix("no-changes-commit:") } })
            let height = try #require(window.contentView).bounds.height
            let titleFrame = try #require(UIProbe.windowFrame(of: title, in: window))
            let lastCommit = try #require(UIProbe.nodes(in: window).last { $0.identifier.hasPrefix("no-changes-commit:") })
            let lastFrame = try #require(UIProbe.windowFrame(of: lastCommit, in: window))
            // 窗口坐标原点在左下。
            let above = height - titleFrame.maxY
            let below = lastFrame.minY
            #expect(above > height * 0.12, "内容块不再贴着顶边（上方留白 \(above)）")
            #expect(below > above, "比正中偏上：下方留白 \(below) 应大于上方 \(above)")
            #expect(below < above * 2.2, "下方不该再空出一大片（上 \(above) / 下 \(below)）")

            // 矮栏：只留建议。
            let short = await UIProbe.mount(Self.content(suggestions: suggestions, commits: 3), size: NSSize(width: 820, height: 260))
            defer { UIProbe.close(short) }
            #expect(await UIProbe.waitForNode(in: short) { $0.identifier == "no-changes-card:reveal-in-finder" } != nil)
            await UIProbe.settle(200)
            #expect(UIProbe.node(identifier: "no-changes-recent-commits", in: short) == nil)
        }

        @Test("内容比栏高时从顶部排起、可以往下滚，不会把标题顶出去；拖窄再拖宽能换回来")
        func overflowScrollsFromTop() async throws {
            let suggestions: [NoChangesSuggestion] = [.push(remote: "origin", branch: "main", ahead: 2), .openInEditor(editor: nil), .revealInFinder]
            let window = await UIProbe.mount(Self.content(suggestions: suggestions, commits: 3), size: NSSize(width: 420, height: 180))
            defer { UIProbe.close(window) }
            let title = try #require(await UIProbe.waitForNode(in: window) { $0.label == "没有本地改动" })
            await UIProbe.settle(200)
            let content = try #require(window.contentView), titleFrame = try #require(UIProbe.windowFrame(of: title, in: window))
            let above = content.bounds.height - titleFrame.maxY
            #expect(above > 0 && above < 60, "标题离顶边 \(above)")
            let page = try #require(UIProbe.views(of: NoChangesPageView.self, in: content).first)
            let scroll = try #require(UIProbe.views(of: NSScrollView.self, in: page).first)
            let document = try #require(scroll.documentView)
            #expect(document.frame.height > scroll.contentView.bounds.height)

            window.setContentSize(NSSize(width: 820, height: 700))
            #expect(await UIProbe.waitUntil { UIProbe.nodes(in: window).contains { $0.identifier.hasPrefix("no-changes-commit:") } })
            await UIProbe.settle(200)
            let card = try #require(UIProbe.node(identifier: "no-changes-card:push", in: window)), button = try #require(UIProbe.node(identifier: "no-changes-action:push", in: window))
            let cardFrame = try #require(UIProbe.windowFrame(of: card, in: window)), buttonFrame = try #require(UIProbe.windowFrame(of: button, in: window))
            #expect(abs(buttonFrame.maxX - cardFrame.maxX) < 2)
        }

        @Test("宽栏按钮在行右端；窄栏按钮换到文字下面")
        func compactRows() async throws {
            let suggestions: [NoChangesSuggestion] = [.push(remote: "origin", branch: "main", ahead: 2), .revealInFinder]
            func frames(width: CGFloat) async throws -> (card: NSRect, button: NSRect) {
                let window = await UIProbe.mount(Self.content(suggestions: suggestions, commits: 0), size: NSSize(width: width, height: 600))
                defer { UIProbe.close(window) }
                let button = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "no-changes-action:push" })
                await UIProbe.settle(200)
                let card = try #require(UIProbe.node(identifier: "no-changes-card:push", in: window))
                return (try #require(UIProbe.windowFrame(of: card, in: window)),
                        try #require(UIProbe.windowFrame(of: button, in: window)))
            }
            let wide = try await frames(width: 820)
            #expect(wide.button.minX > wide.card.midX, "宽栏：按钮在行的右半边")
            #expect(abs(wide.button.maxX - wide.card.maxX) < 2, "宽栏：按钮贴着行右端")
            let narrow = try await frames(width: 380)
            #expect(narrow.button.minX < narrow.card.midX, "窄栏：按钮从文字左缘起")
            #expect(narrow.button.midY < narrow.card.midY, "窄栏：按钮在文字下面")
            #expect(narrow.button.maxX <= narrow.card.maxX + 1, "窄栏：按钮不超出内容宽度")
        }
    }
}
