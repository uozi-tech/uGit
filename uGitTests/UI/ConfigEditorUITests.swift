import AppKit
import GitKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 配置页：右侧编辑器的语法高亮 / 行号槽 / 出错行，左侧表单即时写进草稿，工具栏按钮的状态。
    @Suite("配置页")
    struct ConfigEditor {
        private let size = NSSize(width: 1180, height: 680)

        private func open(_ fixture: UIFixture, remote: Bool = true) async throws -> RepositoryModel {
            let url = try await fixture.makeRepository("config-ui")
            if remote { try await fixture.git("remote", "add", "origin", "git@example.invalid:team/some-long-repository-name.git", in: url) }
            let repository = try await fixture.openRepository(url)
            repository.loadConfigEditor()
            await repository.configEditor.waitForValidation()
            return repository
        }

        private func mount(_ repository: RepositoryModel) async throws -> (NSWindow, ConfigTextView) {
            let window = await UIProbe.mount(ConfigEditorView(repository: repository), size: size)
            var found: ConfigTextView?
            await UIProbe.waitUntil {
                found = window.contentView.flatMap { UIProbe.views(of: ConfigTextView.self, in: $0).first }
                return found != nil
            }
            return (window, try #require(found))
        }

        /// SwiftUI 的 AX 节点不报 enabled；置灰的按钮按不动（`accessibilityPerformPress` 返回 false）。
        /// 只拿来探没有副作用或副作用可接受的按钮。
        private func pressIfEnabled(_ node: UIProbe.Node) -> Bool {
            node.press()
        }

        private func color(of substring: String, in textView: ConfigTextView) -> NSColor? {
            let storage = textView.textStorage as NSTextStorage?
            let range = (textView.string as NSString).range(of: substring)
            guard let storage, range.location != NSNotFound else { return nil }
            return storage.attribute(.foregroundColor, at: range.location, effectiveRange: nil) as? NSColor
        }

        @Test("编辑器：按 git config 语法着色、有行号槽；改字后增量重新着色")
        func highlighting() async throws {
            let fixture = try UIFixture()
            let repository = try await open(fixture)
            defer { repository.stop() }
            let (window, textView) = try await mount(repository)
            defer { UIProbe.close(window) }

            #expect(textView.string.contains("[core]"))
            #expect(color(of: "core", in: textView) == DiffSyntaxPalette.keyword)
            #expect(color(of: "\"origin\"", in: textView) == DiffSyntaxPalette.string)
            #expect(color(of: "bare", in: textView) == DiffSyntaxPalette.type)
            #expect(color(of: "false", in: textView) == DiffSyntaxPalette.keyword)
            #expect(color(of: "git@example", in: textView) == DiffPalette.text)
            #expect(textView.gutterWidth > 0)
            #expect(textView.textContainerOrigin.x > textView.gutterWidth)

            // 在末尾打一行注释：新行着注释色，前面的行不动。
            let end = (textView.string as NSString).length
            textView.setSelectedRange(NSRange(location: end, length: 0))
            textView.insertText("# note", replacementRange: textView.selectedRange())
            #expect(color(of: "# note", in: textView) == DiffSyntaxPalette.comment)
            #expect(color(of: "core", in: textView) == DiffSyntaxPalette.keyword)
            #expect(await UIProbe.waitUntil { repository.configEditor.text.hasSuffix("# note") })

            // Tab 插制表符；回车沿用缩进。
            textView.insertNewline(nil)
            textView.insertText("[x]", replacementRange: textView.selectedRange())
            textView.insertNewline(nil)
            textView.insertText("k = 1", replacementRange: textView.selectedRange())
            #expect(textView.string.hasSuffix("# note\n[x]\n\tk = 1"))
            #expect(color(of: "k = 1", in: textView) == DiffSyntaxPalette.type)
            textView.insertTab(nil)
            #expect(textView.string.hasSuffix("k = 1\t"))
        }

        @Test("文本短于可视区：编辑器铺满整块，点最后一行（结尾换行之后的空行）和下方空白都能把光标放到末尾")
        func clickBelowLastLine() async throws {
            let fixture = try UIFixture()
            let repository = try await open(fixture)
            defer { repository.stop() }
            let (window, textView) = try await mount(repository)
            defer { UIProbe.close(window) }
            await UIProbe.settle()
            let scrollView = try #require(textView.enclosingScrollView)
            #expect(textView.string.hasSuffix("\n"))
            #expect(textView.frame.height >= scrollView.contentSize.height - 1, "文本视图没撑满：\(textView.frame) vs \(scrollView.contentSize)")

            // 结尾换行之后那一行（行号槽里画的最后一个号）与它下方的空白：命中文本视图，插入点在末尾。
            let layoutManager = try #require(textView.layoutManager)
            let extra = layoutManager.extraLineFragmentRect
            #expect(extra.height > 0)
            let length = (textView.string as NSString).length
            for y in [extra.midY + textView.textContainerOrigin.y, scrollView.contentSize.height - 8] {
                let point = NSPoint(x: textView.textContainerOrigin.x + 30, y: y)
                let inScroll = scrollView.convert(point, from: textView)
                #expect(scrollView.hitTest(scrollView.convert(inScroll, to: scrollView.superview)) === textView, "y=\(y) 点不到文本视图")
                let screen = try #require(textView.window).convertPoint(toScreen: textView.convert(point, to: nil))
                #expect(textView.characterIndexForInsertion(at: screen) == length, "y=\(y) 插入点不在末尾")
                #expect(textView.isAtOrBelowTrailingEmptyLine(point))
            }
            // 倒数第二行（有字的最后一行）不受影响。
            let lastText = NSPoint(x: textView.textContainerOrigin.x + 30, y: extra.minY + textView.textContainerOrigin.y - 4)
            #expect(!textView.isAtOrBelowTrailingEmptyLine(lastText))
            textView.setSelectedRange(NSRange(location: length, length: 0))
            #expect(ConfigSyntax.lineIndex(containing: length, starts: textView.lineStarts) == textView.lineStarts.count - 1,
                    "光标在末尾时当前行应是最后的空行")
        }

        @Test("语法错误：出错行标进编辑器，「跳到第 N 行」把光标放过去；保存置灰")
        func errorLine() async throws {
            let fixture = try UIFixture()
            let repository = try await open(fixture)
            defer { repository.stop() }
            let (window, textView) = try await mount(repository)
            defer { UIProbe.close(window) }
            let editor = repository.configEditor

            let brokenLine = textView.lineStarts.count
            textView.setSelectedRange(NSRange(location: (textView.string as NSString).length, length: 0))
            textView.insertText("[broken", replacementRange: textView.selectedRange())
            #expect(await UIProbe.waitUntil { editor.errorLine == brokenLine })
            #expect(await UIProbe.waitUntil { textView.errorLine == brokenLine })
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "第 \(brokenLine) 行有语法错误" } != nil)
            // 有语法错误：保存按不动，不会起保存操作。
            let save = try #require(UIProbe.button("保存", exact: false, in: window))
            #expect(!pressIfEnabled(save))
            await UIProbe.settle(100)
            #expect(repository.activity == nil && repository.alert == nil)

            textView.setSelectedRange(NSRange(location: 0, length: 0))
            let jump = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "跳转到第 \(brokenLine) 行" })
            #expect(jump.press())
            #expect(await UIProbe.waitUntil { textView.selectedRange().location == textView.lineStarts[brokenLine - 1] })
        }

        @Test("表单：没有「应用到草稿」，改了即时写进草稿；未保存有提示，丢弃修改 / 保存只在有改动时可点")
        func formSync() async throws {
            let fixture = try UIFixture(isolatedGlobalConfig: true)
            let url = try await fixture.makeRepository("config-form-ui")
            try await fixture.git("config", "--global", "user.name", "Global Person", in: url)
            let repository = try await fixture.openRepository(url)
            defer { repository.stop() }
            repository.loadConfigEditor()
            let editor = repository.configEditor
            await editor.waitForValidation()
            #expect(await UIProbe.waitUntil { editor.inherited["user.name"] == "Global Person" })
            let (window, textView) = try await mount(repository)
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)

            #expect(UIProbe.button("应用到草稿", in: window) == nil)
            #expect(UIProbe.button("还原表单", in: window) == nil)
            // 没有改动：丢弃修改 / 保存都按不动。
            let revert = try #require(UIProbe.button("丢弃修改", in: window))
            let save = try #require(UIProbe.button("保存", exact: false, in: window))
            #expect(!pressIfEnabled(revert))
            #expect(!pressIfEnabled(save))
            await UIProbe.settle(100)
            #expect(repository.activity == nil)

            // 占位是生效的全局值。
            let fields = UIProbe.editableTextFields(in: content)
            let nameField = try #require(fields.first { $0.placeholderString?.contains("Global Person") == true })
            #expect(fields.contains { $0.placeholderString == "未设置（全局配置中也没有）" })
            #expect(UIProbe.node(identifier: "config-inherited:user.name", in: window)?.label == "全局：Global Person")
            #expect(UIProbe.node(identifier: "config-inherited:user.email", in: window)?.label == "全局：未设置")

            await UIProbe.type("Repo Person", into: nameField, in: window)
            #expect(await UIProbe.waitUntil { editor.text.contains("name = Repo Person") })
            #expect(await UIProbe.waitUntil { textView.string.contains("name = Repo Person") })
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "config-unsaved" } != nil)
            #expect(editor.hasUnsavedChanges)
            #expect(revert.press())
            #expect(await UIProbe.waitUntil { !editor.hasUnsavedChanges && !textView.string.contains("Repo Person") })
            #expect(await UIProbe.waitUntil { nameField.stringValue.isEmpty })
        }

        @Test("远端：名字列窄、URL 列宽；每行能复制、删除；删除即时写进草稿")
        func remotes() async throws {
            let fixture = try UIFixture()
            let repository = try await open(fixture)
            defer { repository.stop() }
            let (window, textView) = try await mount(repository)
            defer { UIProbe.close(window) }
            let content = try #require(window.contentView)

            let fields = UIProbe.editableTextFields(in: content)
            let name = try #require(fields.first { $0.stringValue == "origin" })
            let urlField = try #require(fields.first { $0.stringValue.hasPrefix("git@example.invalid") })
            #expect(urlField.frame.width > name.frame.width * 2)
            #expect(UIProbe.button("复制远端 origin 的 URL", in: window) != nil)

            // 「添加远端」在列标题行右端（和复制 / 删除同一列），不在列表下面。
            let add = try #require(UIProbe.button("添加远端", in: window))
            #expect(add.press())
            #expect(await UIProbe.waitUntil { repository.configEditor.form.remotes.count == 2 })
            repository.configEditor.updateForm { $0.remotes.removeAll { $0.originalName == nil } }

            let remove = try #require(UIProbe.button("删除远端 origin", in: window))
            #expect(remove.press())
            #expect(await UIProbe.waitUntil { !textView.string.contains("[remote \"origin\"]") })
            #expect(repository.configEditor.isDirty)
        }

        @Test("窄左栏里表单不越界；加一个远端时正在编辑的行不重建；⌘S 保存，切走这一页后按 ⌘S 不会存")
        func adaptsAndKeepsRows() async throws {
            let fixture = try UIFixture()
            let repository = try await open(fixture)
            defer { repository.stop() }
            let editor = repository.configEditor
            let hidden = DialogState(false)
            struct Page: View {
                let repository: RepositoryModel
                let hidden: DialogState<Bool>
                var body: some View { ConfigEditorView(repository: repository).environment(\.appKitScreenHidden, hidden.value) }
            }
            let window = await UIProbe.mount(Page(repository: repository, hidden: hidden), size: NSSize(width: 620, height: 520))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitUntil { editor.hasLoaded })
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { UIProbe.editableTextFields(in: content).contains { $0.stringValue == "origin" } })
            await UIProbe.settle(150)
            for button in UIProbe.views(of: NSButton.self, in: content) where !button.isHiddenOrHasHiddenAncestor {
                let frame = button.convert(button.bounds, to: content)
                #expect(frame.minX >= 0 && frame.maxX <= content.bounds.width + 1, "\(button.accessibilityLabel() ?? "") \(frame)")
            }
            let origin = try #require(UIProbe.editableTextFields(in: content).first { $0.stringValue == "origin" })
            editor.updateForm { $0.remotes.append(ConfigFormRemote(originalName: nil, name: "backup", url: "https://example.invalid/b.git")) }
            #expect(await UIProbe.waitUntil { UIProbe.editableTextFields(in: content).contains { $0.stringValue == "backup" } })
            #expect(origin.window === window)

            let save = try #require(UIProbe.views(of: UDButtonView.self, in: content).first { $0.keyEquivalent == "s" })
            #expect(await UIProbe.waitUntil { save.isEnabled && editor.text.contains("backup") })
            hidden.value = true
            #expect(await UIProbe.waitUntil { save.isHiddenOrHasHiddenAncestor })
            save.onPress?()
            #expect(repository.activity == nil && editor.hasUnsavedChanges)
            hidden.value = false
            #expect(await UIProbe.waitUntil { !save.isHiddenOrHasHiddenAncestor })
            save.performClick(nil)
            #expect(await UIProbe.waitUntil { !editor.hasUnsavedChanges })
        }
    }
}
