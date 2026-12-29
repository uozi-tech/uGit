import AppKit
import SwiftUI
import Foundation
import HostingKit
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// PR 页与 Issue 页的列表栏（AppKit）：筛选、空状态、提示条、换宽度。托管 API 走 `HostingStub`。
    @Suite("PR 与 Issue 的列表栏")
    struct HostingLists {
        private let size = NSSize(width: 1000, height: 640)

        @Test("Issue：列出行、切「已关闭」；搜索停手才生效；标签 / 范围成了可移除的条件，「清除」全清并清空输入框")
        func issues() async throws {
            let harness = try await IssuesHarness()
            let issues = harness.issues
            let window = await UIProbe.mount(IssuesView(repository: harness.repository).environment(harness.hosting), size: size)
            defer { harness.repository.stop(); UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "issue-row:7" } != nil)

            try #require(await UIProbe.waitForNode(in: window) { $0.label == HostingIssue.State.closed.title }).press()
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "issue-row:5" } != nil)
            #expect(issues.filter == .closed)

            let content = try #require(window.contentView)
            let search = try #require(UIProbe.views(of: UDSearchFieldView.self, in: content).first)
            search.onChange?("登")
            search.onChange?("登录")
            #expect(issues.searchText.isEmpty, "还在打字就去查了")
            #expect(await UIProbe.waitUntil { issues.searchText == "登录" })

            issues.labelFilter = "bug"
            issues.scope = .assignedToMe
            let chip = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.hasPrefix("bug，") })
            chip.press()
            #expect(issues.labelFilter == nil && issues.scope == .assignedToMe)
            search.text = "登录"
            try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "issue-filter-clear" }).press()
            #expect(search.text.isEmpty && !issues.isFiltered)
            #expect(await UIProbe.waitUntil { UIProbe.node(identifier: "issue-filter-clear", in: window) == nil })
        }

        @Test("Issue 详情头部：窄栏里折行、按钮不越界；换了标签跟着变；标签面板能搜、点一项就写回，读取失败给「重试」")
        func issueHead() async throws {
            let harness = try await IssuesHarness()
            let issues = harness.issues
            try await harness.selectSeven()
            let issue = try #require(issues.selectedIssue)
            let head = IssueHeadView(repository: harness.repository, issues: issues, issue: issue)
            let window = await UIProbe.mount(ScrollView { AppKitBlock(make: { head }) }, size: NSSize(width: 760, height: 500))
            defer { harness.repository.stop(); UIProbe.close(window) }
            await UIProbe.settle(150)
            let wide = head.frame.height
            window.setContentSize(NSSize(width: 340, height: 500))
            #expect(await UIProbe.waitUntil { head.frame.width <= 340 })
            await UIProbe.settle(150)
            #expect(head.frame.height >= wide)
            for button in UIProbe.views(of: NSButton.self, in: head) where !button.isHiddenOrHasHiddenAncestor {
                let frame = button.convert(button.bounds, to: head)
                #expect(frame.minX >= -1 && frame.maxX <= head.bounds.width + 1, "\(button.accessibilityLabel() ?? "") \(frame)")
            }
            var changed = issue
            changed.labels = [HostingLabel(name: "docs", color: nil)]
            head.show(changed)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "docs" } != nil)
            #expect(UIProbe.nodes(in: window).first { $0.label == "bug" } == nil)
        }

        @Test("回复框：占位提示、套格式改草稿与选区、写长了跟着长到上限、窄了收起部分按钮；预览能看，没写时说明；发送后清空")
        func composer() async throws {
            let harness = try await IssuesHarness()
            try await harness.selectSeven()
            let thread = harness.detail.thread
            let composer = HostingCommentComposer(thread: thread, onOpenLink: { _ in })
            let window = await UIProbe.mount(ScrollView { AppKitBlock(make: { composer }) }, size: NSSize(width: 700, height: 600))
            defer { harness.repository.stop(); UIProbe.close(window) }
            let editor = try #require(UIProbe.views(of: CommentEditorView.self, in: composer).first)
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "pull-request-comment-editor" } != nil)
            #expect(UIProbe.button("评论", in: window)?.press() != true, "没写内容不能发")
            await UIProbe.settle(100)
            let short = editor.frame.height

            thread.draft = "看看这里"
            #expect(await UIProbe.waitUntil { editor.text == "看看这里" })
            editor.selection = NSRange(location: 0, length: 4)
            try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "加粗" }).press()
            #expect(thread.draft == "**看看这里**" && editor.text == thread.draft)
            #expect(editor.selection == NSRange(location: 2, length: 4), "套完格式选中原文字")

            thread.draft = (0..<60).map { "第 \($0) 行" }.joined(separator: "\n")
            #expect(await UIProbe.waitUntil { editor.frame.height > short + 100 })
            #expect(editor.frame.height <= 281)

            window.setContentSize(NSSize(width: 330, height: 600))
            #expect(await UIProbe.waitUntil { !UIProbe.nodes(in: window).contains { $0.isButton && $0.label == "任务列表" } })
            #expect(UIProbe.nodes(in: window).contains { $0.isButton && $0.label == "加粗" })
            window.setContentSize(NSSize(width: 700, height: 600))

            // 表格是托管的 SwiftUI：量高度途中排它会崩，预览里必须带上。
            thread.draft = "## 标题\n\n正文一句\n\n| 甲 | 乙 |\n| --- | --- |\n| 1 | 2 |"
            await UIProbe.settle(100)
            try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "pull-request-composer-tab:preview" }).press()
            let text = try #require(UIProbe.views(of: MarkdownBodyView.self, in: composer).first)
            #expect(await UIProbe.waitUntil { UIProbe.views(of: NSTextView.self, in: text).contains { $0.string.contains("正文一句") && $0.frame.height > 10 } })
            #expect(editor.isHidden)
            try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "pull-request-composer-tab:write" }).press()
            #expect(!editor.isHidden)

            harness.stub.on("\(IssuesHarness.api)/issues/7/comments", method: "POST", json: """
            { "id": 99, "user": { "id": 7, "login": "jacky" }, "body": "好", "created_at": "2024-06-02T10:00:00Z" }
            """)
            try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "评论" }).press()
            #expect(await UIProbe.waitUntil { thread.draft.isEmpty && editor.text.isEmpty })
        }

        @Test("发布面板：填好仓库名才能发布；失败写原因、内容留着；窄窗口里不越界")
        func publishPanel() async throws {
            let harness = try await IssuesHarness()
            let window = await UIProbe.mount(PublishRepositoryPanel(repository: harness.repository, model: harness.model).environment(harness.hosting),
                                             size: NSSize(width: 700, height: 600))
            defer { harness.repository.stop(); UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "发布仓库" } != nil)
            let content = try #require(window.contentView)
            let name = try #require(UIProbe.views(of: UDTextFieldView.self, in: content).first)
            #expect(name.text == harness.repository.name)
            let publish = try #require(UIProbe.views(of: UDButtonView.self, in: content).first { $0.title == "发布" })
            name.onChange?("  ")
            #expect(await UIProbe.waitUntil { !publish.isEnabled })
            name.onChange?("new-repo")
            harness.stub.on("https://git.example.com:3000/api/v1/user/repos", method: "POST", status: 409, json: #"{"message":"The repository with the same name already exists."}"#)
            #expect(await UIProbe.waitUntil { publish.isEnabled })
            publish.performClick(nil)
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("已存在") || $0.label.contains("already exists") } != nil)
            #expect(name.text == "new-repo")
            window.setContentSize(NSSize(width: 360, height: 600))
            await UIProbe.settle(200)
            for view in UIProbe.views(of: NSControl.self, in: content) where !view.isHiddenOrHasHiddenAncestor {
                let frame = view.convert(view.bounds, to: content)
                #expect(frame.minX >= 0 && frame.maxX <= content.bounds.width + 1, "\(type(of: view)) \(frame)")
            }
        }

        @Test("克隆的托管仓库：列出来、过滤、点一行回调带地址；没有匹配时说明；压到很矮也不越界")
        func hostedRepositories() async throws {
            let harness = try await IssuesHarness()
            defer { harness.repository.stop() }
            harness.stub.fallback { request in
                if request.path.hasSuffix("/user") { return (200, Data(#"{ "id": 7, "login": "jacky" }"#.utf8)) }
                guard request.path.hasSuffix("/repos/search") else { return (200, Data("[]".utf8)) }
                func repo(_ id: Int, _ owner: String, _ name: String) -> String {
                    "{ \"id\": \(id), \"owner\": { \"id\": \(id), \"login\": \"\(owner)\" }, \"name\": \"\(name)\", \"full_name\": \"\(owner)/\(name)\", \"private\": true, \"html_url\": \"https://git.example.com:3000/\(owner)/\(name)\", \"default_branch\": \"main\" }"
                }
                return (200, Data("{ \"ok\": true, \"data\": [\(repo(1, "jacky", "alpha")), \(repo(2, "team", "beta"))] }".utf8))
            }
            var picked: [HostedRepositorySelection] = []
            let picker = HostedRepositoryPicker(scope: .gitea, hosting: harness.hosting) { picked.append($0) }
            let window = await UIProbe.mount(AppKitPane { picker }, size: NSSize(width: 480, height: 320))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.hasPrefix("team/beta") } != nil)
            let search = try #require(UIProbe.views(of: UDSearchFieldView.self, in: picker).first)
            search.onChange?("alp")
            #expect(await UIProbe.waitUntil { !UIProbe.nodes(in: window).contains { $0.label.hasPrefix("team/beta") } })
            try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.hasPrefix("jacky/alpha") }).press()
            #expect(picked.first?.cloneURL.absoluteString.hasSuffix("jacky/alpha.git") == true)
            search.onChange?("zzz")
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "没有匹配的仓库" } != nil)
            window.setContentSize(NSSize(width: 340, height: 160))
            await UIProbe.settle(150)
            for button in UIProbe.views(of: NSButton.self, in: picker) where !button.isHiddenOrHasHiddenAncestor {
                #expect(button.convert(button.bounds, to: picker).maxX <= picker.bounds.width + 1)
            }
        }

        @Test("选择面板：搜索过滤、点一行回调且不收起；单选的带「无」、选完收起；没有候选、失败分开说")
        func picker() async throws {
            var picked: [String] = [], closed = 0, retried = 0
            let load = DialogState(HostingLoadState.loaded), names = DialogState(["bug", "docs"])
            func option(_ name: String) -> HostingPicker.Option {
                .init(id: name, spoken: name, matches: { name.contains($0) }, label: [HostingPickerLabel.title(name)]) { picked.append(name) }
            }
            func view(single: Bool) -> HostingPickerView {
                HostingPickerView(HostingPicker(searchPlaceholder: "搜索", options: { names.value.map(option) }, load: { load.value }, loadingText: "读取中", emptyText: "没有",
                                                failedText: { "失败：\($0)" }, isBusy: { false }, onRetry: { retried += 1 }, clear: single ? { option("无") } : nil)) { closed += 1 }
            }
            let window = await UIProbe.mount(AppKitPane { view(single: false) }, size: NSSize(width: 300, height: 260))
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)
            let search = try #require(UIProbe.views(of: UDSearchFieldView.self, in: content).first)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "bug" } != nil)
            search.onChange?("doc")
            #expect(await UIProbe.waitUntil { !UIProbe.nodes(in: window).contains { $0.label == "bug" } })
            try #require(await UIProbe.waitForNode(in: window) { $0.label == "docs" }).press()
            #expect(picked == ["docs"] && closed == 0)
            search.onChange?("zzz")
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "没有匹配的项" } != nil)
            search.onChange?("")
            names.value = []
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "没有" } != nil)
            load.value = .failed("断网")
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "失败：断网" } != nil)
            try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "重试" }).press()
            #expect(retried == 1)

            load.value = .loaded
            names.value = ["v1"]
            let single = await UIProbe.mount(AppKitPane { view(single: true) }, size: NSSize(width: 300, height: 260))
            defer { UIProbe.close(single) }
            try #require(await UIProbe.waitForNode(in: single) { $0.label == "无" }).press()
            #expect(picked.last == "无" && closed == 1)
        }

        @Test("操作提示条：没有时不占位置；出现后把列表往下推，长文字折行不越界，点 × 收起")
        func operationBanner() async throws {
            let harness = try await IssuesHarness()
            let window = await UIProbe.mount(AppKitPane { ListColumnView(header: [], blocks: [HostingOperationBannerView(model: harness.model)]) },
                                             size: NSSize(width: 340, height: 300))
            defer { harness.repository.stop(); UIProbe.close(window) }
            let content = try #require(window.contentView)
            let banner = try #require(UIProbe.views(of: HostingOperationBannerView.self, in: content).first)
            #expect(banner.isHidden)
            harness.model.reportOperation(.failed("创建失败"))
            #expect(await UIProbe.waitUntil { !banner.isHidden && banner.frame.height > 0 })
            await UIProbe.settle(100)
            let single = banner.frame.height
            harness.model.reportOperation(.failed(String(repeating: "一段很长的失败原因，", count: 12)))
            #expect(await UIProbe.waitUntil { banner.frame.height > single + 30 })
            #expect(banner.frame.maxX <= 340)
            let close = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "关闭" })
            close.press()
            #expect(await UIProbe.waitUntil { banner.isHidden })
        }
    }
}
