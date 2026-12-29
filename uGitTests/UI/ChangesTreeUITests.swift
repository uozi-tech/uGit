import AppKit
import GitKit
import SwiftUI
import Testing
@testable import uGit

extension UITests {
    /// 更改页的目录树：目录行的折叠 / 展开（点击与 AX 动作）、键盘 ←/→ / 回车 / 空格、目录勾选框暂存整个目录、
    /// 选中目录时 diff 区的目录摘要、单子目录链压成一行。
    @Suite("更改页：目录树")
    struct ChangesTree {
        /// 未跟踪：`docs/guide.md`、`Packages/Kit/Sources/Kit/A.swift`、`Packages/Kit/Sources/Kit/B.swift`、`README.md`。
        static func makeRepository(_ fixture: UIFixture) async throws -> RepositoryModel {
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["init.txt": "hello\n"], message: "init", in: url)
            let files = ["docs/guide.md", "Packages/Kit/Sources/Kit/A.swift", "Packages/Kit/Sources/Kit/B.swift", "README.md"]
            for path in files {
                let file = url.appendingPathComponent(path)
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try "\(path)\n".write(to: file, atomically: true, encoding: .utf8)
            }
            let model = try await fixture.openRepository(url)
            let loaded = await UIProbe.waitUntil { model.changes.totalCount == files.count }
            try #require(loaded, "改动没加载出来：\(model.errorMessage ?? "-")")
            return model
        }

        static func folderNode(_ path: String, section: ChangeSection = .untracked) -> String {
            "change-folder:" + ChangeTree.folderID(section: section, path: path)
        }

        static func fileNode(_ path: String, section: ChangeSection = .untracked) -> String {
            "change-row:\(section.rawValue):\(path)"
        }

        static func key(_ keyCode: UInt16, _ scalar: Int, in window: NSWindow) async {
            window.sendEvent(UIProbe.keyEvent(keyCode, characters: String(UnicodeScalar(UInt32(scalar))!), in: window))
            await UIProbe.settle(60)
        }

        static func left(_ window: NSWindow) async { await key(123, NSLeftArrowFunctionKey, in: window) }
        static func right(_ window: NSWindow) async { await key(124, NSRightArrowFunctionKey, in: window) }
        static func space(_ window: NSWindow) async { await key(49, 0x20, in: window) }

        @Test("目录行：单子目录链压成一行；点击 / AX 动作折叠展开，子行跟着隐藏 / 出现；文件行只显示文件名")
        func collapseAndExpand() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 560))
            defer { UIProbe.close(window) }

            let chain = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == Self.folderNode("Packages/Kit/Sources/Kit") })
            #expect(chain.label.hasPrefix("Packages/Kit/Sources/Kit，文件夹"), "整条单子目录链一行：\(chain.label)")
            let fileA = try #require(UIProbe.node(identifier: Self.fileNode("Packages/Kit/Sources/Kit/A.swift"), in: window))
            #expect(fileA.label.hasPrefix("A.swift，"), "文件行只显示文件名：\(fileA.label)")

            // 点一下：选中目录并折叠，子行消失；diff 区换成目录摘要。
            #expect(chain.press())
            #expect(model.changes.isCollapsed(ChangeTree.folderID(section: .untracked, path: "Packages/Kit/Sources/Kit")))
            #expect(model.changes.selectedFolder?.path == "Packages/Kit/Sources/Kit")
            #expect(await UIProbe.waitUntil { UIProbe.node(identifier: Self.fileNode("Packages/Kit/Sources/Kit/A.swift"), in: window) == nil },
                    "折叠后子行不再显示")
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == "changes-folder-summary" } != nil, "选中目录时 diff 区显示目录摘要")

            // AX 命名动作「展开」。
            let collapsed = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == Self.folderNode("Packages/Kit/Sources/Kit") })
            #expect(collapsed.perform("展开"))
            #expect(await UIProbe.waitForNode(in: window) { $0.identifier == Self.fileNode("Packages/Kit/Sources/Kit/B.swift") } != nil)

            // 文件行点选仍然出 diff，单文件选中。
            let fileB = try #require(UIProbe.node(identifier: Self.fileNode("Packages/Kit/Sources/Kit/B.swift"), in: window))
            #expect(fileB.press())
            #expect(model.changes.selectedItem?.path == "Packages/Kit/Sources/Kit/B.swift")
            #expect(model.changes.selectedFolder == nil)
        }

        @Test("键盘：↓ 走过目录行，← 跳到所在目录 / 折叠，→ 展开 / 进第一个子行，回车折叠展开")
        func keyboardNavigation() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 560))
            defer { UIProbe.close(window) }
            let docs = ChangeTree.folderID(section: .untracked, path: "docs")

            // 行序：docs/ → guide.md → Packages/Kit/Sources/Kit/ → A.swift → B.swift → README.md
            await UIProbe.keyDown(UIProbe.Key.down, in: window)
            #expect(model.changes.selectedIDs == [docs])
            await UIProbe.keyDown(UIProbe.Key.down, in: window)
            #expect(model.changes.selectedItem?.path == "docs/guide.md")

            await Self.left(window)
            #expect(model.changes.selectedIDs == [docs], "文件行上 ← 跳到所在目录")
            await Self.left(window)
            #expect(model.changes.isCollapsed(docs))
            #expect(await UIProbe.waitUntil { UIProbe.node(identifier: Self.fileNode("docs/guide.md"), in: window) == nil })
            await Self.right(window)
            #expect(!model.changes.isCollapsed(docs))
            await Self.right(window)
            #expect(model.changes.selectedItem?.path == "docs/guide.md", "展开的目录上 → 进第一个子行")

            await Self.left(window)
            await UIProbe.keyDown(UIProbe.Key.returnKey, in: window)
            #expect(model.changes.isCollapsed(docs), "回车折叠光标所在的目录")
            await UIProbe.keyDown(UIProbe.Key.returnKey, in: window)
            #expect(!model.changes.isCollapsed(docs))
        }

        @Test("暂存目录：选中目录按空格 / 点目录勾选框暂存它下面的全部文件，再按一次取消暂存")
        func stageFolder() async throws {
            let fixture = try UIFixture()
            let model = try await Self.makeRepository(fixture)
            defer { model.stop() }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1000, height: 560))
            defer { UIProbe.close(window) }
            let kit = "Packages/Kit/Sources/Kit"

            // 空格：选中的目录行 → 暂存整个目录。
            let folder = try #require(model.changes.folder(id: ChangeTree.folderID(section: .untracked, path: kit)))
            model.changes.clickFolder(folder, repository: model.root, client: model.client)
            model.changes.toggleFolder(folder.id)  // 点击会折叠，这里展开回来
            await Self.space(window)
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) {
                model.activity == nil && model.changes.sections.first { $0.kind == .staged }?.items.map(\.path) == ["\(kit)/A.swift", "\(kit)/B.swift"]
            }, "空格应暂存整个目录")
            // 选中跟到已暂存分区的同名目录；它的勾选框是全选。
            #expect(model.changes.selectedFolder?.id == ChangeTree.folderID(section: .staged, path: kit))
            #expect(model.changes.selectedFolder?.staging == .on)

            // 已暂存分区里目录行的「取消暂存文件夹」（勾选框的命名动作，同点勾选框）。
            let staged = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == Self.folderNode(kit, section: .staged) })
            #expect(staged.perform("取消暂存文件夹"))
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) {
                model.activity == nil && !model.changes.sections.contains { $0.kind == .staged }
            })
            #expect(model.changes.sections.first?.items.count == 4)

            // 右键目录：批量操作 + 忽略此文件夹 + Finder / 复制路径 + 折叠 / 展开全部。
            let row = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == Self.folderNode("docs") })
            let frame = try #require(UIProbe.windowFrame(of: row, in: window))
            let menu = UIProbe.contextMenu(at: NSPoint(x: frame.maxX - 60, y: frame.midY), in: window)
            let titles = menu?.items.filter { !$0.isSeparatorItem }.map(\.title) ?? []
            let docs = try #require(model.changes.folder(id: ChangeTree.folderID(section: .untracked, path: "docs")))
            #expect(titles == ChangeFolderActions.actions(repository: model, folder: docs).filter { !$0.isDivider }.map(\.title),
                    "目录右键：\(titles)")
            #expect(titles.contains("暂存 1 个文件") && titles.contains("忽略此文件夹") && titles.contains("折叠全部文件夹"))
        }
    }
}
