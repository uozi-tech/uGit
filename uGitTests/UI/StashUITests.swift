import AppKit
import GitKit
import SwiftUI
import Testing
import UDesignKit
@testable import uGit

extension UITests {
    /// 储藏的入口：储藏页顶部的工作区摘要、「储藏改动」弹窗、更改页底部的「已储藏的改动」条与「查看储藏」卡片。
    /// 真实临时仓库（隔离配置的 git），经 AX 按按钮 / 勾文件。
    @Suite("储藏的入口")
    struct Stash {
        /// 一个提交过的仓库：README.md 改了一行（未暂存），外加 `untracked` 个未跟踪文件 `f000.txt`…
        static func dirtyRepository(_ fixture: UIFixture, untracked: Int = 2) async throws -> RepositoryModel {
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            try "hello\nworld\n".write(to: url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            for index in 0..<untracked {
                try "file \(index)\n".write(to: url.appendingPathComponent(String(format: "f%03d.txt", index)), atomically: true, encoding: .utf8)
            }
            let model = try await fixture.openRepository(url)
            let loaded = await UIProbe.waitUntil { model.changes.totalCount == untracked + 1 && model.refsLoaded }
            try #require(loaded, "改动没加载出来：\(model.errorMessage ?? "-")")
            return model
        }

        static func draft(of model: RepositoryModel) throws -> StashDraft {
            guard case .stash(let draft)? = model.dialog else {
                throw DialogMissing(found: String(describing: model.dialog))
            }
            return draft
        }

        struct DialogMissing: Error { var found: String }

        @Test("储藏页顶部：工作区干净时不占地方；有改动时显示摘要，「储藏…」开弹窗（全部勾选）")
        func workingTreeBanner() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            let window = await UIProbe.mount(StashView(repository: model), size: NSSize(width: 900, height: 500))
            defer { UIProbe.close(window) }

            #expect(await UIProbe.waitForNode(in: window) { $0.label == "没有储藏" } != nil)
            #expect(UIProbe.node(identifier: "stash-working-tree", in: window) == nil, "工作区干净时没有「储藏…」")
            let content = try #require(window.contentView)
            #expect(UIProbe.editableTextFields(in: content).isEmpty, "储藏页不再有常驻的说明输入框")

            try "hello\nworld\n".write(to: url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            try "n\n".write(to: url.appendingPathComponent("new.txt"), atomically: true, encoding: .utf8)
            try "m\n".write(to: url.appendingPathComponent("more.txt"), atomically: true, encoding: .utf8)
            model.refreshNow()
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("工作区有 3 个文件的改动") } != nil)
            #expect(UIProbe.nodes(in: window).contains { $0.label.contains("未暂存 1 · 未跟踪 2") })

            let button = try #require(UIProbe.node(identifier: "stash-working-tree", in: window))
            #expect(button.press())
            let draft = try Self.draft(of: model)
            #expect(draft.selectedFiles.map(\.path) == ["README.md", "more.txt", "new.txt"])
            #expect(draft.request?.isEverything == true)
        }

        @Test("同步按钮：没有远端时主按钮禁用、菜单仍能展开；文字变长后宽度跟着变，不截断")
        func syncControl() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["a.txt": "a\n"], message: "init", in: url)
            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            let host = await UIProbe.mount(HStack { Spacer(); SyncControl(repository: model) }, size: NSSize(width: 500, height: 40))
            defer { UIProbe.close(host) }
            let content = try #require(host.contentView)
            let split = try #require(UIProbe.views(of: UDSplitButtonView.self, in: content).first)
            #expect(await UIProbe.waitUntil { split.title == "无远端" && !split.isEnabled })
            let before = split.frame.width

            let remote = try fixture.makeDirectory("remote.git")
            try await fixture.git("init", "--quiet", "--bare", remote.path, in: url)
            try await fixture.git("remote", "add", "origin", remote.path, in: url)
            model.refreshNow()
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { split.title == "发布分支" && split.isEnabled })
            #expect(await UIProbe.waitUntil { split.frame.width > before + 5 && split.frame.width >= split.fittingSize.width - 0.5 },
                    "宽度没跟着文字变：\(before) 到 \(split.frame.width)，应为 \(split.fittingSize.width)")
        }

        @Test("导航轨：没有仓库时都禁用；打开后点一格切页，最小窗口高度下装得下")
        func navRail() async throws {
            let fixture = try UIFixture()
            let model = try await Self.dirtyRepository(fixture, untracked: 1)
            defer { model.stop() }
            let window = fixture.makeWindowModel()
            // 主窗口最矮 520，减去标题栏和状态栏。
            let host = await UIProbe.mount(NavRail(window: window), size: NSSize(width: 48, height: 460))
            defer { UIProbe.close(host); window.closeRepository() }
            let content = try #require(host.contentView)
            let rail = try #require(UIProbe.views(of: NavRailView.self, in: content).first)
            let buttons = UIProbe.views(of: UDRailButtonView.self, in: rail)
            #expect(buttons.count == WorkspaceSection.allCases.count + 1)
            #expect(buttons.dropLast().allSatisfy { !$0.isEnabled })
            window.open(path: model.root.path)
            #expect(await UIProbe.waitUntil { buttons.allSatisfy(\.isEnabled) })
            let stash = try #require(buttons.first { $0.accessibilityLabel() == WorkspaceSection.stashes.title })
            stash.performClick(nil)
            #expect(await UIProbe.waitUntil { window.section == .stashes && stash.isSelected })
            let frames = buttons.map { $0.convert($0.bounds, to: rail) }
            #expect(frames.allSatisfy(rail.bounds.contains), "\(frames)")
            for (index, frame) in frames.enumerated() { #expect(!frames[(index + 1)...].contains(where: frame.intersects), "第 \(index) 格和别的重叠") }
        }

        @Test("状态栏和储藏页左栏：窄了截文字，按钮和 git 版本保持完整", arguments: [1200, 420])
        func adapts(width: CGFloat) async throws {
            let fixture = try UIFixture()
            let model = try await Self.dirtyRepository(fixture, untracked: 2)
            defer { model.stop() }
            let window = fixture.makeWindowModel()
            window.open(path: model.root.path)
            defer { window.closeRepository() }
            let bar = await UIProbe.mount(WindowStatusBar(window: window), size: NSSize(width: width, height: 26))
            let page = await UIProbe.mount(StashView(repository: model), size: NSSize(width: max(width, 700), height: 400))
            defer { UIProbe.close(bar); UIProbe.close(page) }
            for host in [bar, page] {
                let content = try #require(host.contentView)
                #expect(await UIProbe.waitUntil { LayoutAssertions.problems(in: content).isEmpty }, "\(LayoutAssertions.problems(in: content))")
            }
            #expect(await UIProbe.waitForNode(in: bar) { $0.label.contains(model.root.lastPathComponent) } != nil)
            #expect(await UIProbe.waitForNode(in: bar) { $0.label.hasPrefix("git ") } != nil)
            #expect(bar.contentView?.frame.width == width)
        }

        @Test("弹窗：写说明、去掉一个文件、确认 → 只储藏勾选的文件，说明记进储藏；没勾的留在工作区")
        func composerStashesCheckedFiles() async throws {
            let fixture = try UIFixture()
            let model = try await Self.dirtyRepository(fixture, untracked: 2)
            defer { model.stop() }
            model.presentStashComposer()
            let draft = try Self.draft(of: model)
            let window = await UIProbe.mount(StashComposerDialog(repository: model, draft: draft), size: NSSize(width: 700, height: 560))
            defer { UIProbe.close(window) }

            #expect(await UIProbe.waitForNode(in: window) { $0.label == "已选 3 / 3 个文件" } != nil)
            #expect(UIProbe.button("储藏全部改动", in: window) != nil)
            #expect(UIProbe.nodes(in: window).contains { $0.label.contains("包含未跟踪的文件（2 个）") })
            #expect(!UIProbe.nodes(in: window).contains { $0.label == "保留已暂存的改动" }, "没有已暂存的改动时不给这个选项")

            let content = try #require(window.contentView)
            let field = try #require(UIProbe.editableTextFields(in: content).first)
            await UIProbe.type("做到一半", into: field, in: window)

            let row = try #require(UIProbe.node(identifier: "stash-file:f001.txt", in: window))
            #expect(row.press())
            #expect(await UIProbe.waitForNode(in: window) { $0.label == "已选 2 / 3 个文件" } != nil)
            let confirm = try #require(await UIProbe.waitForNode(in: window) { $0.isButton && $0.label == "储藏 2 个文件" })
            #expect(confirm.press())

            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.activity == nil && model.stashes.count == 1 })
            #expect(model.dialog == nil)
            #expect(model.stashes.first?.displayMessage == "做到一半")
            #expect(model.stashPage.selectedSHA == model.stashes.first?.sha, "储藏页选中刚建的储藏")
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 1 })
            #expect(model.changes.sections.flatMap(\.items).map(\.path) == ["f001.txt"])
            let stashed = try await model.client.stashDiff(sha: try #require(model.stashes.first?.sha), in: model.root).map(\.path).sorted()
            #expect(stashed == ["README.md", "f000.txt"])
        }

        @Test("保留已暂存的改动：储藏全部后暂存区原样，未暂存与未跟踪的被收走")
        func keepIndexThroughModel() async throws {
            let fixture = try UIFixture()
            let model = try await Self.dirtyRepository(fixture, untracked: 1)
            defer { model.stop() }
            try "staged\n".write(to: model.root.appendingPathComponent("staged.txt"), atomically: true, encoding: .utf8)
            try await fixture.git("add", "staged.txt", in: model.root)
            model.refreshNow()
            #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .staged } })

            model.presentStashComposer()
            var draft = try Self.draft(of: model)
            #expect(draft.canKeepIndex)
            draft.keepIndex = true
            let request = try #require(draft.request)
            #expect(request.isEverything && request.keepIndex)
            model.dialog = nil
            model.stash(request)
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.activity == nil && model.stashes.count == 1 })
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 1 })
            #expect(model.changes.sections.map(\.kind) == [.staged])
            #expect(model.changes.sections.first?.items.map(\.path) == ["staged.txt"])
        }

        @Test("更改页：当前分支有储藏时列表下方出现「已储藏的改动」与「查看储藏」卡片；点开去储藏页，「恢复」放回工作区")
        func stashedChangesOnChangesPage() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
            // 别的分支上的储藏不在更改页出现。
            try await fixture.git("checkout", "--quiet", "-b", "other", in: url)
            try "other\n".write(to: url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            try await fixture.git("stash", "push", "--quiet", "-m", "别的分支上的", in: url)
            try await fixture.git("checkout", "--quiet", "main", in: url)
            try "hello\nworld\n".write(to: url.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            try await fixture.git("stash", "push", "--quiet", "-m", "半成品", in: url)

            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            #expect(await UIProbe.waitUntil { model.stashes.count == 2 })
            #expect(model.currentBranchStashes.map(\.displayMessage) == ["半成品"])
            var requested: [WorkspaceSection] = []
            model.onRequestSection = { requested.append($0) }
            let window = await UIProbe.mount(ChangesView(repository: model), size: NSSize(width: 1100, height: 640))
            defer { UIProbe.close(window) }

            let strip = try #require(await UIProbe.waitForNode(in: window) { $0.identifier == "stashed-changes" })
            #expect(strip.label == "已储藏的改动：半成品")
            #expect(UIProbe.node(identifier: "no-changes-card:view-stash", in: window) != nil, "工作区干净时建议卡片里有「查看储藏」")

            // 点条：切到储藏页并选中这个储藏。
            #expect(strip.press())
            #expect(requested == [.stashes])
            #expect(model.stashPage.selectedSHA == model.currentBranchStashes.first?.sha)
            // 卡片的按钮同样。
            requested = []
            let cardAction = try #require(UIProbe.node(identifier: "no-changes-action:view-stash", in: window))
            #expect(cardAction.press())
            #expect(requested == [.stashes])

            // 「恢复」：改动回到工作区，这个储藏删掉；别的分支上的那个还在，条消失。
            let restore = try #require(UIProbe.node(identifier: "restore-stashed-changes", in: window))
            #expect(restore.press())
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.activity == nil && model.stashes.count == 1 })
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 1 })
            #expect(model.stashes.first?.displayMessage == "别的分支上的")
            #expect(model.currentBranchStashes.isEmpty)
            #expect(await UIProbe.waitUntil { UIProbe.node(identifier: "stashed-changes", in: window) == nil })
        }

        @Test("行菜单：单个文件有「储藏此文件…」（预先只勾它）；列表菜单与「恢复最近的储藏」走同一套模型入口")
        func rowActionPreselectsFile() async throws {
            let fixture = try UIFixture()
            let model = try await Self.dirtyRepository(fixture, untracked: 2)
            defer { model.stop() }
            var notices: [String] = []
            model.onNotice = { text, _ in notices.append(text) }

            let item = try #require(model.changes.sections.first { $0.kind == .untracked }?.items.first)
            let action = try #require(ChangeRowActions.actions(repository: model, item: item).first { $0.title == "储藏此文件…" })
            action.run()
            var draft = try Self.draft(of: model)
            #expect(draft.selectedFiles.map(\.path) == ["f000.txt"])
            #expect(draft.request?.paths == ["f000.txt"])
            // 弹窗开着时再按 ⇧⌘S：还是原来那份草稿。
            model.presentStashComposer()
            #expect(try Self.draft(of: model).id == draft.id)
            // 弹窗里再全选：变成储藏全部。
            draft.toggleAll()
            let request = try #require(draft.request)
            #expect(request.isEverything)
            model.dialog = nil
            model.stash(request)
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.activity == nil && model.stashes.count == 1 })
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 0 })
            #expect(notices.last?.contains("已储藏全部改动") == true)

            // 工作区干净了：再开弹窗只提示，不弹。
            model.presentStashComposer()
            #expect(model.dialog == nil)
            #expect(notices.last == "没有可储藏的改动")

            // 「分支 ▸ 恢复最近的储藏」。
            model.restoreLatestStash()
            #expect(await UIProbe.waitUntil(timeout: .seconds(10)) { model.activity == nil && model.stashes.isEmpty })
            #expect(await UIProbe.waitUntil { model.changes.totalCount == 3 })
            model.restoreLatestStash()
            #expect(notices.last == "当前分支没有储藏")
        }

        @Test("有未解决的冲突时不能储藏：入口不弹窗并说明原因，储藏页顶部提示去解决，行菜单不给储藏")
        func blockedByConflicts() async throws {
            let fixture = try UIFixture()
            let url = try await fixture.makeRepository("repo")
            try await fixture.commit(["f.txt": "base\n", "b.txt": "b\n"], message: "init", in: url)
            try await fixture.git("checkout", "--quiet", "-b", "theirs", in: url)
            try await fixture.commit(["f.txt": "theirs\n"], message: "theirs", in: url)
            try await fixture.git("checkout", "--quiet", "main", in: url)
            try await fixture.commit(["f.txt": "ours\n"], message: "ours", in: url)
            _ = try? await fixture.git("merge", "--no-edit", "theirs", in: url)
            try "b1\n".write(to: url.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)

            let model = try await fixture.openRepository(url)
            defer { model.stop() }
            #expect(await UIProbe.waitUntil { model.hasUnresolvedConflicts && model.changes.totalCount == 2 })
            var notices: [String] = []
            model.onNotice = { text, _ in notices.append(text) }

            model.presentStashComposer()
            #expect(model.dialog == nil)
            #expect(notices.last?.contains("冲突") == true)
            let modified = try #require(model.changes.sections.first { $0.kind == .unstaged }?.items.first)
            #expect(!ChangeRowActions.actions(repository: model, item: modified).contains { $0.title == "储藏此文件…" })
            #expect(!ChangeRowActions.batchActions(repository: model, items: model.changes.sections.flatMap(\.items))
                .contains { $0.title == "储藏所选文件…" })

            var requested: [WorkspaceSection] = []
            model.onRequestSection = { requested.append($0) }
            let window = await UIProbe.mount(StashView(repository: model), size: NSSize(width: 900, height: 500))
            defer { UIProbe.close(window) }
            #expect(await UIProbe.waitForNode(in: window) { $0.label.contains("工作区有未解决的冲突") } != nil)
            #expect(UIProbe.node(identifier: "stash-working-tree", in: window) == nil)
            let resolve = try #require(UIProbe.button("解决冲突", in: window))
            #expect(resolve.press())
            #expect(requested == [.changes])
        }
    }
}
