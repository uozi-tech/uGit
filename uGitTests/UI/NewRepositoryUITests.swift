import AppKit
import Foundation
import GitKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 新建仓库弹窗：欢迎页按钮 → 填名称 → 创建 → 打开；添加一个不是仓库的文件夹 →「在这里创建仓库」。
    ///
    /// 用户级配置是夹具里的临时文件（已写好身份），父目录预先记在夹具的 defaults 里，全程不碰真实的家目录。
    @Suite("新建仓库")
    struct NewRepository {
        private let size = NSSize(width: 1100, height: 760)

        private func makeFixture() async throws -> (UIFixture, URL) {
            let fixture = try UIFixture(isolatedGlobalConfig: true)
            try await fixture.environment.client.setIdentity(GitIdentity(name: "Ada", email: "ada@example.com"), scope: .global, in: nil)
            let parent = try fixture.makeDirectory("parent")
            fixture.defaults.set(parent.path, forKey: DefaultsKey.newRepositoryParentDirectory)
            return (fixture, parent)
        }

        @Test("欢迎页「新建仓库…」：填名称创建，仓库加进列表并打开，首个提交是 Initial commit")
        func createFromWelcome() async throws {
            let (fixture, parent) = try await makeFixture()
            let model = fixture.makeWindowModel()
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }

            let open = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("新建仓库") })
            #expect(open.press())
            #expect(await UIProbe.waitUntil { model.newRepository != nil })
            let sheet = try #require(model.newRepository)
            #expect(sheet.parentDirectory == parent)
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "新建仓库" } != nil)

            // 名称为空时「创建仓库」不可用。
            let create = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "创建仓库" })
            #expect(sheet.validationMessage == "填写仓库名")

            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { !UIProbe.editableTextFields(in: content).isEmpty })
            let nameField = try #require(UIProbe.editableTextFields(in: content).first)
            await UIProbe.type("hello", into: nameField, in: window)
            #expect(await UIProbe.waitUntil { sheet.name == "hello" })
            #expect(sheet.validationMessage == nil)
            #expect(create.press())

            let root = parent.appendingPathComponent("hello")
            #expect(await UIProbe.waitUntil { model.repository?.root.path == root.path })
            #expect(model.newRepository == nil)
            #expect(model.library.items.map(\.path) == [root.path])
            #expect(model.notice?.kind == .success)
            #expect(try await fixture.environment.client.headMessage(in: root) == "Initial commit")
            #expect(try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8) == "# hello\n")
            #expect(fixture.defaults.string(forKey: DefaultsKey.newRepositoryParentDirectory) == parent.path)
        }

        @Test("ESC 关闭弹窗（输入框里正在编辑时也行）")
        func escapeCloses() async throws {
            let (fixture, _) = try await makeFixture()
            let model = fixture.makeWindowModel()
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }

            model.presentNewRepository()
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "新建仓库" } != nil)
            let content = try #require(window.contentView)
            #expect(await UIProbe.waitUntil { !UIProbe.editableTextFields(in: content).isEmpty })
            let nameField = try #require(UIProbe.editableTextFields(in: content).first)
            await UIProbe.type("draft", into: nameField, in: window)

            await UIProbe.press(UIProbe.Key.escape, in: window)
            #expect(await UIProbe.waitUntil { model.newRepository == nil })
        }

        /// 弹窗内容是 AppKit 视图：回车创建、Tab 换栏、拼音组字不写进模型。
        @Test("AppKit 表单：Tab 依次走三个输入框，说明栏组字期间不更新，回车创建")
        func keyboardAndComposition() async throws {
            let (fixture, parent) = try await makeFixture()
            let model = fixture.makeWindowModel()
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }
            model.presentNewRepository()
            let form = try #require(await form(in: window))
            let sheet = try #require(model.newRepository)

            #expect(await UIProbe.waitUntil { form.nameField.isFocused }, "打开后应直接在名称栏里编辑")
            (window.firstResponder as? NSTextView)?.insertText("demo", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(sheet.name == "demo")

            (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.insertTab(_:)))
            #expect(form.descriptionField.isFocused)
            let editor = try #require(window.firstResponder as? NSTextView)
            editor.setMarkedText("shuoming", selectedRange: NSRange(location: 8, length: 0),
                                 replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(sheet.description == "")
            editor.insertText("说明", replacementRange: NSRange(location: NSNotFound, length: 0))
            #expect(sheet.description == "说明")

            (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.insertTab(_:)))
            #expect(form.branchField.isFocused)
            (window.firstResponder as? NSTextView)?.doCommand(by: #selector(NSResponder.insertTab(_:)))
            #expect(form.nameField.isFocused)

            form.nameField.onSubmit?()
            #expect(await UIProbe.waitUntil { model.repository?.root.path == parent.appendingPathComponent("demo").path })
            #expect(try String(contentsOf: parent.appendingPathComponent("demo/README.md"), encoding: .utf8).contains("说明"))
        }

        @Test("AppKit 表单自适应：窗口变窄时弹窗跟着变窄，失败输出出现时弹窗变高", arguments: [1100, 460])
        func adaptsToWindow(width: CGFloat) async throws {
            let (fixture, _) = try await makeFixture()
            let model = NewRepositoryModel(environment: fixture.environment, defaults: fixture.defaults)
            model.name = String(repeating: "很长的仓库名 long-name ", count: 6)
            let window = await UIProbe.mount(modal(model),
                                             size: NSSize(width: width, height: 760))
            defer { UIProbe.close(window) }
            let form = try #require(await form(in: window))
            let expected = min(width - UD.ModalCard.windowInset * 2, 520)
            #expect(await UIProbe.waitUntil { abs(form.frame.width - expected) < 1 })
            func overflowing(_ view: NSView) -> [String] {
                view.subviews.filter { !$0.isHidden && !($0 is NSClipView) }.flatMap { child -> [String] in
                    let frame = child.convert(child.bounds, to: form)
                    let out = frame.maxX > form.bounds.maxX + 1 || frame.minX < -1 || frame.maxY > form.bounds.maxY + 1
                    // 输入框里正在编辑的文字本来就比框宽，由裁剪管。
                    return (out ? ["\(type(of: child)) \(frame)"] : []) + (child is NSTextField || child is NSClipView ? [] : overflowing(child))
                }
            }
            #expect(await UIProbe.waitUntil { overflowing(form).isEmpty }, "有内容超出弹窗：\(overflowing(form))")

            for button in [form.chooseButton, form.cancelButton, form.createButton] {
                #expect(button.frame.width >= button.intrinsicContentSize.width - 1, "「\(button.title)」被旁边的文字挤窄了")
            }

            let before = form.frame.height
            model.name = "ok"
            model.defaultBranch = "bad..name"
            #expect(await model.create() == nil)
            #expect(await UIProbe.waitUntil { form.frame.height > before + 15 }, "失败原因出现后弹窗没有变高")
            #expect(overflowing(form).isEmpty)
        }

        /// 菜单和按钮左边对齐、向右展开：以前靠右对齐，会盖住左边的标签、伸出弹窗。
        @Test("两个下拉都和按钮左对齐，选中后写进模型", arguments: [false, true])
        func pickersOpenToTheRight(license: Bool) async throws {
            let (fixture, _) = try await makeFixture()
            let model = NewRepositoryModel(environment: fixture.environment, defaults: fixture.defaults)
            let window = await UIProbe.mount(modal(model),
                                             size: NSSize(width: 700, height: 640), placement: .transparentOnScreen)
            defer { UIProbe.close(window) }
            let form = try #require(await form(in: window))
            let picker = license ? form.licensePicker : form.gitignorePicker
            #expect(picker.accessibilityPerformPress())
            #expect(await UIProbe.waitUntil { window.childWindows?.first?.isVisible == true })
            let menu = try #require(window.childWindows?.first)
            let button = window.convertToScreen(picker.convert(picker.bounds, to: nil))
            // 浮层窗口四周比菜单大一圈落影（uAppKit 2.5.1 起是 40）。
            #expect(abs(menu.frame.minX + 40 - button.minX) < 1.5, "菜单 \(menu.frame)，按钮 \(button)")

            let choice = license ? LicenseTemplate.all[0].title : GitignoreTemplate.all[0].name
            let item = try #require(await UIProbe.waitForNode(in: menu) { $0.isButton && $0.label == choice })
            #expect(item.press())
            #expect(await UIProbe.waitUntil { license ? model.license?.id == LicenseTemplate.all[0].id : model.gitignore?.id == GitignoreTemplate.all[0].id })
        }

        private func modal(_ model: NewRepositoryModel) -> some View {
            AppKitModal(id: 0, width: 520, onDismiss: {}) { NewRepositoryFormView(model: model, onCancel: {}, onCreate: {}) }
        }

        private func form(in window: NSWindow) async -> NewRepositoryFormView? {
            func find(_ view: NSView) -> NewRepositoryFormView? {
                view as? NewRepositoryFormView ?? view.subviews.lazy.compactMap(find).first
            }
            _ = await UIProbe.waitUntil { window.contentView.flatMap(find) != nil }
            return window.contentView.flatMap(find)
        }

        @Test("添加不是仓库的文件夹：提示「在这里创建仓库」，确认后就地 init，不建子文件夹")
        func createInPlaceFromAdd() async throws {
            let (fixture, _) = try await makeFixture()
            let plain = try fixture.makeDirectory("plain")
            try "notes\n".write(to: plain.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
            let model = fixture.makeWindowModel()
            model.pickDirectories = { _ in [plain] }
            let window = await UIProbe.mount(MainWindowView(window: model), size: size)
            defer { model.closeRepository(); UIProbe.close(window) }

            let add = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label.contains("添加仓库") })
            #expect(add.press())
            #expect(await UIProbe.waitUntil { model.nonRepositoryFolder == plain })
            let here = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "在这里创建仓库" })
            #expect(here.press())
            #expect(await UIProbe.waitUntil { model.newRepository?.inPlaceDirectory == plain })
            #expect(model.nonRepositoryFolder == nil)

            let create = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "创建仓库" })
            #expect(create.press())
            #expect(await UIProbe.waitUntil { model.repository?.root.path == plain.path })
            let files = try await fixture.git("ls-files", in: plain)
            #expect(files.split(separator: "\n").sorted() == ["README.md", "notes.txt"])
            #expect(!FileManager.default.fileExists(atPath: plain.appendingPathComponent("plain").path))
        }
    }
}
