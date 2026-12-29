import AppKit
import HostingKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// PR 详情栏：CI 检查行整行可点、嵌入式 CI 面板撑满宽度、正文按 Markdown 排版、讨论与回复、合并入口。
    /// 托管 API 走 `HostingStub`（`PullRequestDetailHarness`），打开网页的动作换成记录用的闭包。
    @Suite("PR 详情栏")
    struct PullRequestDetail {
        @MainActor
        final class Opened {
            var urls: [URL] = []
        }

        private static let summary = CommitStatusSummary(state: .success, checks: [
            CommitCheck(source: .checkRun, name: "build (macos)", state: .success, rawState: "success",
                        description: "Successful in 2m", targetURL: URL(string: "https://ci.example.com/runs/1"), appName: "GitHub Actions"),
            CommitCheck(source: .status, name: "lint", state: .success, rawState: "success", description: "ok"),
        ])

        /// 节点上的文字：标签、标题或值，哪个有用哪个。
        private func text(_ node: UIProbe.Node) -> String {
            if !node.label.isEmpty { return node.label }
            return (UIProbe.value("accessibilityValue", of: node.object) as? String) ?? ""
        }

        /// `UDButton` 带图标时无障碍标签可能是「图标描述, 标题」：按最后一段比。
        private func isButton(_ node: UIProbe.Node, titled title: String) -> Bool {
            guard node.isButton else { return false }
            return node.label == title || node.label.hasSuffix(", \(title)") || node.label.hasSuffix("，\(title)")
        }

        @Test("CI 检查行：有网址的整行是一个按钮，按下经注入的闭包打开；没有网址的不是按钮；没有单独的「打开」图标按钮")
        func checkRowsOpenWholeRow() async throws {
            let opened = Opened()
            let panel = CommitChecksPanel(summary: Self.summary, entry: nil, presentation: .inline, onOpen: { opened.urls.append($0) })
                .frame(width: 600)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            let window = await UIProbe.mount(panel, size: NSSize(width: 700, height: 300))
            defer { UIProbe.close(window) }

            let row = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("build (macos)") },
                                   "有网址的检查行应该是按钮")
            #expect(row.label.contains("通过") && row.label.contains("GitHub Actions"), "无障碍标签带上状态与来源：\(row.label)")
            #expect(row.press())
            #expect(opened.urls.map(\.absoluteString) == ["https://ci.example.com/runs/1"])

            let nodes = UIProbe.nodes(in: window)
            #expect(!nodes.contains { $0.isButton && $0.label.contains("lint") }, "没有网址的检查行不可点")
            #expect(nodes.contains { text($0).contains("lint") }, "没有网址的检查仍然列出来")
            #expect(!nodes.contains { $0.isButton && $0.label == "在浏览器中打开" }, "行尾不再有单独的图标按钮")
            #expect(nodes.contains { text($0) == "2 项通过" })

            // 嵌入式：行撑满面板宽度（600 减两侧内边距），不是 340 的浮层宽。
            let frame = try #require(UIProbe.windowFrame(of: row, in: window))
            #expect(frame.width > 560, "嵌入式检查行宽 \(frame.width)")
        }

        @Test("CI 浮层（提交详情徽标、历史行悬停）：同一种行，整行可点；宽度仍是固定的 340")
        func floatingPanelRows() async throws {
            let opened = Opened()
            let panel = CommitChecksPanel(summary: Self.summary, entry: nil, onOpen: { opened.urls.append($0) })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            let window = await UIProbe.mount(panel, size: NSSize(width: 700, height: 300))
            defer { UIProbe.close(window) }

            let row = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("build (macos)") })
            #expect(row.press())
            #expect(opened.urls.count == 1)
            let frame = try #require(UIProbe.windowFrame(of: row, in: window))
            #expect(frame.width <= CommitChecksPanel.width, "浮层里的行宽 \(frame.width)")
            #expect(!UIProbe.nodes(in: window).contains { $0.isButton && $0.label == "在浏览器中打开" })
        }

        @Test("CI 面板只有总结论时：标题写结论、列表处显示正在读取明细，并在出现时去查明细；有明细就不再查")
        func panelLoadsDetailsWhenOnlyStateKnown() async throws {
            final class Calls { var count = 0 }
            let calls = Calls()
            let entry = CommitStatusStore.Entry(summary: .stateOnly(.failure), fetchedAt: Date(), failed: false)
            let panel = CommitChecksPanel(summary: .stateOnly(.failure), entry: entry, loadDetails: { calls.count += 1 }, onOpen: { _ in })
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            let window = await UIProbe.mount(panel, size: NSSize(width: 500, height: 300))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitUntil { calls.count == 1 })
            let nodes = UIProbe.nodes(in: window)
            #expect(nodes.contains { text($0) == "失败" })
            #expect(nodes.contains { text($0) == "正在读取检查明细…" })

            let full = Calls()
            let detailed = CommitChecksPanel(summary: Self.summary, entry: nil, loadDetails: { full.count += 1 }, onOpen: { _ in })
            let other = await UIProbe.mount(detailed, size: NSSize(width: 500, height: 300))
            defer { UIProbe.close(other) }
            await UIProbe.settle(120)
            #expect(full.count == 0, "已有明细时不查")
        }

        @Test("Markdown 正文：标题、行内代码、加粗、列表的标记不出现在界面文字里；链接经注入的闭包打开")
        func markdownRendersWithoutMarkers() async throws {
            let markdown = """
            ## Summary

            Fixes the `foo` crash in **bar**.

            - first item
            - [x] done item

            ```swift
            let x = 1
            ```
            """
            let view = MarkdownView(markdown: markdown, onOpenLink: { _ in })
                .padding(20)
                .frame(width: 600, alignment: .leading)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            let window = await UIProbe.mount(view, size: NSSize(width: 700, height: 420))
            defer { UIProbe.close(window) }

            #expect(await UIProbe.waitForNode(in: window) { text($0) == "Fixes the foo crash in bar." } != nil)
            let texts = UIProbe.nodes(in: window).map(text).filter { !$0.isEmpty }
            #expect(texts.contains("Summary"), "标题：\(texts)")
            #expect(texts.contains("first item"))
            #expect(texts.contains("done item"))
            #expect(texts.contains("let x = 1"))
            #expect(!texts.contains { $0.contains("##") || $0.contains("**") || $0.contains("`") || $0.hasPrefix("- ") }, "还有没去掉的标记：\(texts)")
        }

        @Test("详情栏整体：正文排版、讨论列出评论与审查、回复发出后接在末尾、合并按钮弹确认；已合并后换成状态说明")
        func detailColumn() async throws {
            let harness = try await PullRequestDetailHarness()
            defer { harness.stop() }
            harness.model.selectedPullRequestNumber = 6
            let column = PullRequestDetailColumn(repository: harness.repository, model: harness.model)
            let window = await UIProbe.mount(column, size: NSSize(width: 760, height: 900))
            defer { UIProbe.close(window) }

            // 正文：`## Summary` 排成标题；评论里的 **main** 不带星号。
            #expect(await UIProbe.waitForNode(in: window) { text($0) == "可以合了" } != nil, "审查结论没显示")
            var texts = UIProbe.nodes(in: window).map(text)
            #expect(texts.contains("Summary"))
            #expect(texts.contains("Fixes foo."))
            #expect(texts.contains("先合 main 再说。"))
            // 评论头部（谁、审查结论、时间）是自绘的，读作这条评论的标签。
            #expect(UIProbe.nodes(in: window).contains { $0.identifier.hasPrefix("pull-request-comment:") && $0.label.hasPrefix("reviewer，批准了改动") })
            #expect(!texts.contains { $0.contains("## Summary") })

            // 能合并：状态一行 + 合并 / 关闭按钮；空草稿时「评论」不可用。
            #expect(await UIProbe.waitForNode(in: window) { text($0) == "可以合并" } != nil)
            #expect(await UIProbe.waitForNode(in: window) { isButton($0, titled: "合并") } != nil)
            #expect(UIProbe.nodes(in: window).contains { isButton($0, titled: "关闭 PR") })
            // 空草稿：「评论」按不动。
            let disabledPost = try #require(await UIProbe.waitForNode(in: window) { isButton($0, titled: "评论") })
            #expect(!disabledPost.press())
            #expect(harness.requests("POST", "/issues/6/comments").isEmpty)
            #expect(!UIProbe.nodes(in: window).contains { isButton($0, titled: "重新打开") })

            // 回复。
            harness.stub.on("\(PullRequestDetailHarness.api)/issues/6/comments", method: "POST", status: 201, json: """
            { "id": 36, "user": { "id": 7, "login": "jacky" }, "body": "收到，**马上**改", "created_at": "2024-06-04T09:00:00Z" }
            """)
            harness.detail.thread.draft = "收到，**马上**改"
            // 状态变了之后 AX 树下一轮才重建：等一下再找按钮（之前拿到的节点还是禁用态）。
            await UIProbe.settle(200)
            let post = try #require(await UIProbe.waitForNode(in: window) { isButton($0, titled: "评论") })
            #expect(post.press())
            #expect(await UIProbe.waitForNode(in: window) { text($0) == "收到，马上改" } != nil, "新评论没接到讨论末尾")
            #expect(harness.detail.thread.draft.isEmpty)

            // 合并：按下只弹确认。
            await UIProbe.settle(200)
            let merge = try #require(await UIProbe.waitForNode(in: window) { isButton($0, titled: "合并") })
            #expect(merge.press())
            let confirmation = try #require(harness.repository.confirmation)
            #expect(confirmation.title == "合并 #6？")
            #expect(harness.requests("POST", "/pulls/6/merge").isEmpty)

            // 确认 → 平台合并成功 → 状态换成「已合并」，合并 / 关闭按钮消失。
            harness.stub.on("\(PullRequestDetailHarness.api)/pulls/6/merge", method: "POST", json: "")
            harness.stub.on("\(PullRequestDetailHarness.api)/pulls", json: "[]")
            harness.stub.on("\(PullRequestDetailHarness.api)/pulls/6", json: PullRequestDetailHarness.pullJSON(state: "closed", merged: true))
            harness.repository.confirmation = nil
            confirmation.action()
            #expect(await UIProbe.waitForNode(in: window) { text($0).hasPrefix("已合并") } != nil)
            await UIProbe.settle(200)
            texts = UIProbe.nodes(in: window).map(text)
            #expect(!UIProbe.nodes(in: window).contains { isButton($0, titled: "合并") || isButton($0, titled: "关闭 PR") })
            #expect(UIProbe.nodes(in: window).contains { isButton($0, titled: "重新打开") } == false, "已合并的 PR 不能重新打开")
            #expect(texts.contains("已合并"), "标题旁的状态标签")
        }

        @Test("已关闭列表：前两页全是已合并的，列表自己往下翻到有为止，不显示「没有」；翻到底真的没有才显示")
        func closedListSkipsMergedPages() async throws {
            typealias Harness = PullRequestDetailHarness
            let harness = try await Harness()
            defer { harness.stop() }
            let model = harness.model
            let merged = (100...219).map { Harness.ended($0) }
            harness.stub.on("\(Harness.api)/pulls", pagedItems: merged + [Harness.ended(300, merged: false)])
            let view = PullRequestsView(repository: harness.repository).environment(harness.hosting)
            let window = await UIProbe.mount(view, size: NSSize(width: 1100, height: 700))
            defer { UIProbe.close(window) }
            let pages = {
                harness.stub.requests.filter { $0.url.query?.contains("state=closed") == true }
                    .compactMap { URLComponents(url: $0.url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "page" }?.value }
            }

            model.pullRequestFilter = .closed
            #expect(await UIProbe.waitUntil { model.listedPullRequests.map(\.number) == [300] })
            #expect(pages() == ["1", "2", "3"])
            #expect(!model.listedPullRequestsHaveMore)

            // 换成一条已关闭的都没有：刷新后同样翻到底，这时才说没有。
            harness.stub.on("\(Harness.api)/pulls", pagedItems: merged)
            model.refreshListedPullRequests()
            #expect(await UIProbe.waitForNode(in: window) { text($0) == "最近没有关闭（未合并）的 PR" } != nil)
            #expect(model.listedPullRequests.isEmpty && !model.listedPullRequestsHaveMore)
            #expect(pages() == ["1", "2", "3", "1", "2", "3"])
        }
    }
}
