import AppKit
import GitKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 提交编辑区（照 GitHub Desktop 重排）：提交者头像随 git 身份刷新、⚙ 提交选项（带勾选态）、整宽提交按钮。
    @Suite("提交编辑区")
    struct CommitEditorUI {
        /// 提交过、工作区干净的仓库（仓库级身份），偏好写进夹具的私有域，挂上更改页。
        static func mount(_ fixture: UIFixture) async throws -> (RepositoryModel, NSWindow) {
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            try await fixture.git("config", "user.name", "张三", in: url)
            try await fixture.git("config", "user.email", "zs@example.com", in: url)
            let model = try await fixture.openRepository(url)
            model.settingsDefaults = fixture.defaults
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 640))
            return (model, window)
        }

        @Test("标题框左侧的头像：悬停 / 无障碍是「名字 <邮箱>」；身份改了（通知）就重读")
        func committerAvatarFollowsIdentity() async throws {
            let fixture = try UIFixture()
            let (model, window) = try await Self.mount(fixture)
            defer { model.stop(); UIProbe.close(window) }

            let avatar = await UIProbe.waitForNode(in: window) {
                $0.identifier == "commit-author-avatar" && $0.label == "张三 <zs@example.com>"
            }
            #expect(avatar != nil, "头像应显示仓库生效的身份")

            try await fixture.git("config", "user.name", "李四", in: model.root)
            NotificationCenter.default.post(name: .gitIdentityDidChange, object: nil)
            let updated = await UIProbe.waitForNode(in: window) {
                $0.identifier == "commit-author-avatar" && $0.label == "李四 <zs@example.com>"
            }
            #expect(updated != nil, "身份变化后头像的署名应刷新")

            // 头像是按钮：点开身份浮层，「仅修改此仓库…」去配置页。
            var sections: [WorkspaceSection] = []
            model.onRequestSection = { sections.append($0) }
            let button = try #require(updated)
            #expect(button.isButton)
            #expect(button.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            let panel = try #require(window.childWindows?.first?.contentView)
            var found: UIProbe.Node?
            await UIProbe.waitUntil {
                found = UIProbe.nodes(in: panel).first { $0.isButton && $0.label == "仅修改此仓库…" }
                return found != nil
            }
            #expect(UIProbe.nodes(in: panel).contains { $0.isButton && $0.label == "修改全局身份…" })
            let repoOnly = try #require(found)
            #expect(repoOnly.press())
            #expect(await UIProbe.waitUntil { sections == [.config] })
        }

        @Test("回车跳到正文、写进草稿；正文变长框变高、有上限；草稿被外面改掉（AI 生成）界面跟着变")
        func typing() async throws {
            let fixture = try UIFixture()
            let (model, window) = try await Self.mount(fixture)
            defer { model.stop(); UIProbe.close(window) }
            let content = try #require(window.contentView)
            let editor = try #require(UIProbe.views(of: CommitEditorView.self, in: content).first)
            let summary = try #require(UIProbe.editableTextFields(in: editor).first { $0.placeholderString == "提交标题（必填）" })
            await UIProbe.type("标题", into: summary, in: window)
            await UIProbe.pressReturn(in: summary, in: window)
            let body = try #require(UIProbe.views(of: NSTextView.self, in: editor).first { !$0.isFieldEditor })
            #expect(await UIProbe.waitUntil { window.firstResponder === body }, "回车后焦点没到正文")
            let empty = editor.frame.height
            body.insertText(String(repeating: "一行\n", count: 4), replacementRange: body.selectedRange())
            #expect(model.changes.draft.summary == "标题" && model.changes.draft.body.hasPrefix("一行\n"))
            #expect(await UIProbe.waitUntil { editor.frame.height > empty + 15 }, "正文变长框没变高：\(empty) 到 \(editor.frame.height)")
            body.insertText(String(repeating: "一行\n", count: 40), replacementRange: body.selectedRange())
            #expect(await UIProbe.waitUntil { editor.frame.height > empty + 60 && editor.frame.height <= empty + 90 }, "正文框没有封顶：\(editor.frame.height)")
            model.changes.draft.summary = "feat: 生成的标题"
            model.changes.draft.body = ""
            #expect(await UIProbe.waitUntil { summary.stringValue == "feat: 生成的标题" && abs(editor.frame.height - empty) < 1 })
            #expect(LayoutAssertions.problems(in: editor).isEmpty, "\(LayoutAssertions.problems(in: editor))")

            // 打标题、切选项不影响高度，不重新量。
            try await Task.sleep(for: .milliseconds(300))
            let settled = editor.measureCount
            for text in ["fix: 一", "fix: 一二", "fix: 一二三"] {
                model.changes.draft.summary = text
                model.changes.draft.allowEmpty.toggle()
                #expect(await UIProbe.waitUntil { summary.stringValue == text })
            }
            try await Task.sleep(for: .milliseconds(200))
            #expect(editor.measureCount == settled, "高度没变还重新量了 \(editor.measureCount - settled) 次")
        }

        @Test("共同作者：点图标展开输入行，格式不对说明原因，回车加成芯片，点芯片移除；很多个时换行")
        func coAuthors() async throws {
            let fixture = try UIFixture()
            let (model, window) = try await Self.mount(fixture)
            defer { model.stop(); UIProbe.close(window) }
            let content = try #require(window.contentView)
            let editor = try #require(UIProbe.views(of: CommitEditorView.self, in: content).first)
            let before = editor.frame.height
            model.changes.draft.showsCoAuthors = true
            #expect(await UIProbe.waitUntil { editor.frame.height > before + 15 })
            let field = try #require(UIProbe.editableTextFields(in: editor).first { $0.placeholderString?.hasPrefix("共同作者") == true })
            await UIProbe.type("nope>", into: field, in: window)
            #expect(await UIProbe.waitUntil { UIProbe.views(of: UDLabel.self, in: editor).contains { $0.text == "格式应为：姓名 <邮箱>" && !$0.isHidden } })
            for index in 0..<8 {
                await UIProbe.type("协作者 \(index) <u\(index)@example.com>", into: field, in: window)
                await UIProbe.pressReturn(in: field, in: window)
            }
            #expect(model.changes.draft.coAuthors.count == 8)
            let flow = try #require(UIProbe.views(of: FlowView.self, in: editor).first)
            #expect(await UIProbe.waitUntil { flow.views.count == 8 && flow.frame.height > 40 }, "芯片没有换行：\(flow.frame)")
            #expect(LayoutAssertions.problems(in: editor).isEmpty, "\(LayoutAssertions.problems(in: editor))")
            (flow.views.first as? NSButton)?.performClick(nil)
            #expect(model.changes.draft.coAuthors.count == 7)
        }

        @Test("打开更改页时提交标题框不自动获得焦点")
        func summaryNotAutofocused() async throws {
            let fixture = try UIFixture()
            let (model, window) = try await Self.mount(fixture)
            defer { model.stop(); UIProbe.close(window) }
            _ = await UIProbe.waitForNode(in: window) { $0.identifier == "commit-author-avatar" }
            await UIProbe.settle(300)
            let editor = window.firstResponder as? NSTextView
            #expect(editor == nil || !(editor?.isFieldEditor ?? false),
                    "第一响应者是字段编辑器（某个输入框被自动聚焦）：\(String(describing: window.firstResponder))")
        }

        @Test("⚙ 选项：「允许空提交」打开后没有暂存也能提交，⚙ 的无障碍值列出开着的项；提交后复位；不再有两个勾选框")
        func optionsMenuAllowEmpty() async throws {
            let fixture = try UIFixture()
            let (model, window) = try await Self.mount(fixture)
            defer { model.stop(); UIProbe.close(window) }

            #expect(UIProbe.nodes(in: window).first { $0.label == "添加 Signed-off-by" } == nil, "Signed-off-by 改进了 ⚙ 菜单，不再是常驻勾选框")
            let content = try #require(window.contentView)
            let summary = try #require(UIProbe.editableTextFields(in: content).first { $0.placeholderString == "提交标题（必填）" })
            await UIProbe.type("空提交", into: summary, in: window)
            #expect(!model.canCommit)

            let gear = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("提交选项") })
            #expect(gear.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            let panel = try #require(window.childWindows?.first?.contentView)
            var titles: [String] = []
            await UIProbe.waitUntil {
                titles = UIProbe.nodes(in: panel).filter(\.isButton).map(\.label)
                return titles.contains { $0.contains("允许空提交") }
            }
            for title in ["修改上一次提交", "跳过提交钩子", "添加 Signed-off-by", "允许空提交"] {
                #expect(titles.contains { $0.contains(title) }, "菜单缺「\(title)」：\(titles)")
            }
            let allowEmpty = try #require(UIProbe.nodes(in: panel).first { $0.isButton && $0.label.contains("允许空提交") })
            #expect(allowEmpty.press())
            #expect(await UIProbe.waitUntil { (window.childWindows ?? []).isEmpty }, "选了一项之后菜单收起")
            #expect(model.changes.draft.allowEmpty)
            #expect(model.canCommit)
            let gearOn = await UIProbe.waitForNode(in: window) {
                $0.isButton && $0.label.contains("提交选项")
                    && ($0.label + ((UIProbe.value("accessibilityValue", of: $0.object) as? String) ?? "")).contains("允许空提交")
            }
            #expect(gearOn != nil, "开着的选项应反映在 ⚙ 上")

            let commit = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "commit-button" })
            #expect(commit.press())
            #expect(await UIProbe.waitUntil { model.activity == nil && model.changes.draft.isEmpty })
            #expect(try await fixture.git("log", "-1", "--format=%s", in: model.root) == "空提交")
            #expect(!model.changes.draft.allowEmpty, "本次选项提交后复位")
        }

        @Test("⚙ 选项：「添加 Signed-off-by」写进 App 偏好（注入的私有域），⚙ 跟着提示")
        func optionsMenuSignoff() async throws {
            let fixture = try UIFixture()
            let (model, window) = try await Self.mount(fixture)
            defer { model.stop(); UIProbe.close(window) }

            let gear = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("提交选项") })
            #expect(gear.press())
            #expect(await UIProbe.waitUntil { !(window.childWindows ?? []).isEmpty })
            let panel = try #require(window.childWindows?.first?.contentView)
            var item: UIProbe.Node?
            await UIProbe.waitUntil {
                item = UIProbe.nodes(in: panel).first { $0.isButton && $0.label.contains("添加 Signed-off-by") }
                return item != nil
            }
            #expect(try #require(item).press())
            #expect(await UIProbe.waitUntil { fixture.defaults.bool(forKey: DefaultsKey.commitSignoff) })
            #expect(model.commitParameters.signoff)
            let gearOn = await UIProbe.waitForNode(in: window) {
                $0.isButton && $0.label.contains("提交选项")
                    && ($0.label + ((UIProbe.value("accessibilityValue", of: $0.object) as? String) ?? "")).contains("Signed-off-by")
            }
            #expect(gearOn != nil, "Signed-off-by 开着时 ⚙ 应提示")
            #expect(!model.changes.draft.skipHooks && !model.changes.draft.allowEmpty)
        }
    }
}
