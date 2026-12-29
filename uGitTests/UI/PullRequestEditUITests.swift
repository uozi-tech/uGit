import AppKit
import HostingKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// Markdown 正文的链接（`NSTextView` 排版：链接字符带 `.link`、小手光标、点击走注入的闭包）、
    /// PR 正文的任务勾选框（能改时可点）、编辑标题 / 描述对话框。
    @Suite("PR 正文：链接、勾选框与编辑")
    struct PullRequestEditing {
        @MainActor
        final class Recorder {
            var urls: [URL] = []
            var tasks: [Int] = []
        }

        private func text(_ node: UIProbe.Node) -> String {
            if !node.label.isEmpty { return node.label }
            return (UIProbe.value("accessibilityValue", of: node.object) as? String) ?? ""
        }

        private func isButton(_ node: UIProbe.Node, titled title: String) -> Bool {
            guard node.isButton else { return false }
            return node.label == title || node.label.hasSuffix(", \(title)") || node.label.hasSuffix("，\(title)")
        }

        private func mount(_ markdown: String, recorder: Recorder, toggles: Bool) async -> NSWindow {
            let view = MarkdownView(
                markdown: markdown,
                onOpenLink: { recorder.urls.append($0) },
                onToggleTask: toggles ? { recorder.tasks.append($0) } : nil
            )
            .padding(20)
            .frame(width: 600, alignment: .leading)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            return await UIProbe.mount(view, size: NSSize(width: 700, height: 500))
        }

        @Test("链接：段落 / 列表项 / 表格单元格排在只读 NSTextView 里，链接字符带 .link，小手光标矩形落在链接上；点击走 onOpenLink")
        func linksUseTextView() async throws {
            let recorder = Recorder()
            let markdown = """
            See [the docs](https://example.com/docs) and **bold** `code`.

            - item with ![logo](https://example.com/logo.png)

            | Package | Link |
            | --- | --- |
            | foo | [diff](https://example.com/diff) |
            """
            let window = await mount(markdown, recorder: recorder, toggles: false)
            defer { UIProbe.close(window) }

            #expect(await UIProbe.waitUntil {
                UIProbe.views(of: MarkdownNSTextView.self, in: window.contentView!).count >= 5
            }, "段落和列表项（相邻的排在一个里）、表头两格、单元格两格都是 NSTextView")
            let textViews = UIProbe.views(of: MarkdownNSTextView.self, in: window.contentView!)
            let paragraph = try #require(textViews.first { $0.string.hasPrefix("See the docs") })
            #expect(paragraph.string == "See the docs and bold code.\n\t•\titem with logo", "标记去掉：\(paragraph.string)")
            #expect(!paragraph.isEditable)
            #expect(paragraph.isSelectable, "文字仍可选中复制")
            #expect(!paragraph.drawsBackground)

            let linkStart = (paragraph.string as NSString).range(of: "the docs").location
            #expect(paragraph.link(at: linkStart)?.absoluteString == "https://example.com/docs")
            #expect(paragraph.link(at: 0) == nil, "普通文字不带链接")
            #expect(paragraph.linkTextAttributes?[.cursor] as? NSCursor == NSCursor.pointingHand)
            // 小手的光标矩形：落在链接字符上、在视图范围内、没盖到行首的普通文字。
            let rects = paragraph.linkRects()
            #expect(!rects.isEmpty)
            for rect in rects {
                #expect(paragraph.bounds.insetBy(dx: -1, dy: -1).contains(rect), "\(rect) 在 \(paragraph.bounds) 外")
                #expect(rect.minX > 10, "链接不在行首：\(rect)")
            }
            // 粗体与行内代码：字体换了，链接以外的字符没有 .link。
            let storage = try #require(paragraph.textStorage)
            let boldIndex = (paragraph.string as NSString).range(of: "bold").location
            let boldFont = try #require(storage.attribute(.font, at: boldIndex, effectiveRange: nil) as? NSFont)
            #expect(boldFont.fontDescriptor.symbolicTraits.contains(.bold))
            let codeIndex = (paragraph.string as NSString).range(of: "code").location
            let codeFont = try #require(storage.attribute(.font, at: codeIndex, effectiveRange: nil) as? NSFont)
            #expect(codeFont.fontDescriptor.symbolicTraits.contains(.monoSpace))
            #expect(storage.attribute(MarkdownNSTextView.inlineCode, at: codeIndex, effectiveRange: nil) as? Bool == true, "行内代码有浅底")
            #expect(storage.attribute(.backgroundColor, at: codeIndex, effectiveRange: nil) == nil, "浅底自己画，不交给 TextKit 按选区样式画")
            #expect(!paragraph.codeBackgroundRects().isEmpty)

            // 图片变成指向图片地址的链接。
            #expect(paragraph.link(at: (paragraph.string as NSString).range(of: "logo").location)?.absoluteString == "https://example.com/logo.png")
            // 表格单元格里的链接。
            let cell = try #require(textViews.first { $0.string == "diff" })
            #expect(cell.link(at: 0)?.absoluteString == "https://example.com/diff")

            // 点链接（NSTextView 收到链接点击时调的就是这个）：走注入的闭包，不交给系统。
            paragraph.clicked(onLink: URL(string: "https://example.com/docs")!, at: linkStart)
            #expect(recorder.urls.map(\.absoluteString) == ["https://example.com/docs"])

            // 选中只留一处：点进别的文字时，这一段的选中清掉。
            #expect(window.makeFirstResponder(paragraph))
            paragraph.setSelectedRange(NSRange(location: 0, length: 3))
            #expect(window.makeFirstResponder(cell))
            #expect(paragraph.selectedRange().length == 0)

            // 高度：折行后的 NSTextView 高度和量出来的一致，长段落在窄宽度下变高。
            #expect(paragraph.frame.height == paragraph.fittingSize(width: paragraph.frame.width).height)
            #expect(paragraph.fittingSize(width: 40).height > paragraph.fittingSize(width: 560).height)
        }

        @Test("链接光标矩形只挂在可见区内：视图和链接都可见时就是链接矩形；整段不可见（可见区为空）时一个都不挂")
        func linkCursorRectsStayWithinVisibleArea() throws {
            let window = UIProbe.makeWindow(size: NSSize(width: 400, height: 200), styleMask: [.titled])
            defer { window.orderOut(nil) }
            let view = MarkdownNSTextView()
            view.apply(MarkdownNSTextView.Content(source: "[link](https://x.test) tail", style: .paragraph(dimmed: false), linkColor: .systemBlue))
            let size = view.fittingSize(width: 380)
            view.frame = NSRect(x: 10, y: 10, width: 380, height: size.height)
            try #require(window.contentView).addSubview(view)

            let links = view.linkRects()
            #expect(!links.isEmpty)
            #expect(view.linkCursorRects() == CursorRects.clipped(links, to: view.visibleRect))
            #expect(!view.linkCursorRects().isEmpty)
            view.resetCursorRects()
            // 可见区为空（滚出去 / 还没进来）时交集是 CGRect.null：不能交给 addCursorRect。
            #expect(CursorRects.clipped(links, to: .zero).isEmpty)
        }

        @Test("内容没变不重设文字：同一段正文重新求值时 NSTextView 的 textStorage 保持原对象、原内容")
        func unchangedContentIsNotReset() async throws {
            let view = MarkdownNSTextView()
            let content = MarkdownNSTextView.Content(source: "a [b](https://x.test) c", style: .paragraph(dimmed: false), linkColor: .systemBlue)
            view.apply(content)
            let storage = try #require(view.textStorage)
            var edits = 0
            let token = NotificationCenter.default.addObserver(forName: NSTextStorage.didProcessEditingNotification, object: storage, queue: nil) { _ in
                MainActor.assumeIsolated { edits += 1 }
            }
            defer { NotificationCenter.default.removeObserver(token) }
            view.apply(content)
            #expect(edits == 0)
            view.apply(MarkdownNSTextView.Content(source: "changed", style: .paragraph(dimmed: false), linkColor: .systemBlue))
            #expect(edits == 1)
            #expect(view.string == "changed")
        }

        @Test("任务勾选框：给了 onToggleTask 时是按钮，按下回调第几个任务项（引用里的也算）；没给时只读")
        func taskCheckboxes() async throws {
            let recorder = Recorder()
            let markdown = """
            - [ ] lint
            - [x] test

            > - [ ] quoted
            """
            let window = await mount(markdown, recorder: recorder, toggles: true)
            defer { UIProbe.close(window) }
            let test = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.identifier == "markdown-task" && $0.label == "test" })
            #expect(test.press())
            let quoted = try #require(UIProbe.nodes(in: window).first { $0.isButton && $0.identifier == "markdown-task" && $0.label == "quoted" })
            #expect(quoted.press())
            #expect(recorder.tasks == [1, 2])

            let readOnly = await mount(markdown, recorder: recorder, toggles: false)
            defer { UIProbe.close(readOnly) }
            #expect(await UIProbe.waitForNode(in: readOnly) { text($0) == "lint" } != nil)
            #expect(!UIProbe.nodes(in: readOnly).contains { $0.isButton && $0.identifier == "markdown-task" }, "不能改时勾选框不是按钮")
        }

        @Test("详情栏：能改时正文的勾选框可点并写回；「编辑」打开对话框，改标题保存后 PATCH 并关掉；失败时对话框留着并说明原因")
        func editDialog() async throws {
            let harness = try await PullRequestDetailHarness()
            defer { harness.stop() }
            harness.stub.on("\(PullRequestDetailHarness.api)/pulls/6", json: PullRequestDetailHarness.pullJSON(body: "- [ ] lint"))
            harness.model.selectedPullRequestNumber = 6
            let detail = harness.detail
            let view = ZStack {
                PullRequestDetailColumn(repository: harness.repository, model: harness.model)
                HostingEditSheet(thread: detail.thread, titlePlaceholder: "PR 标题", bodyPlaceholder: "描述")
            }
            let window = await UIProbe.mount(view, size: NSSize(width: 760, height: 900))
            defer { UIProbe.close(window) }

            // 勾选框：作者本人能改，按下即写回。
            harness.stub.on("\(PullRequestDetailHarness.api)/pulls/6", method: "PATCH", json: PullRequestDetailHarness.pullJSON(body: "- [x] lint"))
            let box = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.identifier == "markdown-task" && $0.label == "lint" })
            #expect(box.press())
            #expect(await UIProbe.waitUntil { harness.pullRequest?.body == "- [x] lint" && !detail.thread.isSavingTask })
            #expect(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last)?["body"] as? String == "- [x] lint")

            // 编辑：按下打开对话框，标题框里是现在的标题。
            await UIProbe.settle(200)
            let edit = try #require(await UIProbe.waitForNode(in: window) { isButton($0, titled: "编辑") })
            #expect(edit.press())
            #expect(await UIProbe.waitUntil { detail.thread.editDraft != nil })
            #expect(await UIProbe.waitUntil {
                UIProbe.editableTextFields(in: window.contentView!).contains { $0.stringValue == "feat: 新功能" }
            }, "标题框里是现在的标题")

            // 失败：对话框留着，原因显示出来。
            detail.thread.editDraft?.title = "feat: 改过的标题"
            harness.stub.on("\(PullRequestDetailHarness.api)/pulls/6", method: "PATCH", status: 403,
                            json: #"{"message":"user does not have write access"}"#)
            await UIProbe.settle(200)
            let save = try #require(await UIProbe.waitForNode(in: window) { isButton($0, titled: "保存") })
            #expect(save.press())
            #expect(await UIProbe.waitForNode(in: window) { text($0).contains("user does not have write access") } != nil)
            #expect(detail.thread.editDraft?.title == "feat: 改过的标题")

            // 成功：PATCH 只带标题，对话框关掉，头部换成新标题。
            harness.stub.on("\(PullRequestDetailHarness.api)/pulls/6", method: "PATCH", json: """
            { "id": 902, "number": 6, "user": { "id": 7, "login": "jacky" }, "title": "feat: 改过的标题", "body": "- [x] lint",
              "state": "open", "merged": false, "mergeable": true, "html_url": "https://git.example.com:3000/jacky/repo/pulls/6",
              "head": { "ref": "feature/x", "sha": "\(PullRequestDetailHarness.headSHA)", "repo": null },
              "base": { "ref": "main", "sha": "2222222222222222222222222222222222222222", "repo": null } }
            """)
            await UIProbe.settle(200)
            let retry = try #require(await UIProbe.waitForNode(in: window) { isButton($0, titled: "保存") })
            #expect(retry.press())
            #expect(await UIProbe.waitUntil { detail.thread.editDraft == nil })
            let body = try #require(harness.jsonBody(harness.requests("PATCH", "/pulls/6").last))
            #expect(body.count == 1 && body["title"] as? String == "feat: 改过的标题")
            #expect(await UIProbe.waitForNode(in: window) { text($0).hasPrefix("feat: 改过的标题") } != nil)
            #expect(!UIProbe.nodes(in: window).contains { isButton($0, titled: "保存") })
        }
    }
}
