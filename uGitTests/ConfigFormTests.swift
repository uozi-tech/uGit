import Foundation
import GitKit
import Testing
@testable import uGit

/// 配置页表单 ↔ 草稿：纯值换算，以及 `ConfigEditorModel` 里的即时同步（真实 git，隔离配置）。
@Suite("配置编辑器：表单与草稿同步")
struct ConfigFormTests {
    private let entries = [
        GitConfigEntry(key: "core.bare", value: "false"),
        GitConfigEntry(key: "user.name", value: "Local"),
        GitConfigEntry(key: "remote.origin.url", value: "git@example.com:o/r.git"),
        GitConfigEntry(key: "remote.origin.fetch", value: "+refs/heads/*:refs/remotes/origin/*"),
        GitConfigEntry(key: "remote.up.url", value: "https://example.com/u.git"),
    ]

    // MARK: - 纯值

    @Test("从草稿建表单；没改时没有修改")
    func roundTrip() {
        let form = ConfigFormValues(entries: entries)
        #expect(form.name == "Local")
        #expect(form.email.isEmpty)
        #expect(form.remotes.map(\.name) == ["origin", "up"])
        #expect(form.remotes.map(\.originalName) == ["origin", "up"])
        #expect(form.edits(against: entries).isEmpty)
    }

    @Test("表单修改换算成 git 的修改：设值、清空即删除、改名、改 URL、删远端、加远端")
    func edits() {
        var form = ConfigFormValues(entries: entries)
        form.name = "  "
        form.email = " me@example.com "
        form.remotes[0].name = "main"
        form.remotes[0].url = "git@example.com:o/new.git"
        form.remotes.remove(at: 1)
        form.remotes.append(ConfigFormRemote(originalName: nil, name: "fork", url: "https://example.com/f.git"))
        form.remotes.append(ConfigFormRemote(originalName: nil, name: "half", url: ""))
        #expect(form.edits(against: entries) == [
            .unset(key: "user.name"),
            .set(key: "user.email", value: "me@example.com"),
            .removeSection("remote.up"),
            .renameSection(from: "remote.origin", to: "remote.main"),
            .set(key: "remote.main.url", value: "git@example.com:o/new.git"),
            .set(key: "remote.fork.url", value: "https://example.com/f.git"),
            .set(key: "remote.fork.fetch", value: "+refs/heads/*:refs/remotes/fork/*"),
        ])
    }

    @Test("写进草稿后：对应行记下新节名，用户之后又改的值不动")
    func markingApplied() {
        var snapshot = ConfigFormValues(entries: entries)
        snapshot.remotes[0].name = "main"
        snapshot.remotes.append(ConfigFormRemote(originalName: nil, name: "fork", url: "u"))
        snapshot.remotes.append(ConfigFormRemote(originalName: nil, name: "", url: "x"))
        var current = snapshot
        current.remotes[0].name = "mainline"   // 写草稿期间又改了
        let marked = current.markingApplied(snapshot)
        #expect(marked.remotes.map(\.originalName) == ["main", "up", "fork", nil])
        #expect(marked.remotes.map(\.name) == ["mainline", "up", "fork", ""])
    }

    @Test("草稿 → 表单：保留行 id 和没填完的新行")
    func reusing() {
        var previous = ConfigFormValues(entries: entries)
        previous.remotes.append(ConfigFormRemote(originalName: nil, name: "", url: ""))
        let refreshed = ConfigFormValues(entries: Array(entries.dropFirst(2)), reusing: previous)
        #expect(refreshed.name.isEmpty)
        #expect(refreshed.remotes.map(\.id) == previous.remotes.map(\.id))
        #expect(refreshed.remotes.last?.originalName == nil)
    }

    // MARK: - 模型（真实 git）

    private func open(_ fixture: UIFixture) async throws -> (RepositoryModel, URL) {
        let url = try await fixture.makeRepository("form")
        let repository = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        await repository.start()
        repository.loadConfigEditor()
        await repository.configEditor.waitForValidation()
        return (repository, url)
    }

    @Test("表单改动去抖后由 git 写进草稿；草稿是表单写出来的不回刷表单")
    func formWritesDraft() async throws {
        let fixture = try UIFixture()
        let (repository, _) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor
        #expect(!editor.hasUnsavedChanges)

        editor.updateForm { $0.name = "Form User " }
        #expect(editor.hasPendingFormEdits && editor.hasUnsavedChanges)
        #expect(!editor.isDirty)
        #expect(await UIProbe.waitUntil { editor.text.contains("name = Form User") && !editor.hasPendingFormEdits })
        await editor.waitForValidation()
        #expect(editor.value("user.name") == "Form User")
        #expect(editor.isDirty)
        // 表单里还是用户打的（带尾空格），没有被草稿回刷成去空格的值。
        #expect(editor.form.name == "Form User ")

        editor.updateForm { $0.remotes.append(ConfigFormRemote(originalName: nil, name: "origin", url: "https://example.invalid/o.git")) }
        await editor.flushForm()
        #expect(editor.remotes == [ConfigEditorModel.Remote(name: "origin", url: "https://example.invalid/o.git")])
        #expect(editor.form.remotes.first?.originalName == "origin")
        #expect(editor.text.contains("fetch = +refs/heads/*:refs/remotes/origin/*"))

        // 改名：同一行，节改名。
        editor.updateForm { $0.remotes[0].name = "upstream" }
        await editor.flushForm()
        #expect(editor.remotes.map(\.name) == ["upstream"])
        #expect(editor.text.contains("[remote \"upstream\"]"))
        #expect(!editor.text.contains("[remote \"origin\"]"))
    }

    @Test("手改草稿：表单跟着刷新；丢弃修改：草稿和表单都回到磁盘")
    func draftRefreshesForm() async throws {
        let fixture = try UIFixture()
        let (repository, _) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor

        editor.text += "[user]\n\temail = typed@example.com\n"
        await editor.waitForValidation()
        #expect(editor.form.email == "typed@example.com")

        editor.updateForm { $0.name = "Pending" }
        editor.revert()
        await editor.waitForValidation()
        #expect(!editor.hasUnsavedChanges)
        #expect(editor.form.name.isEmpty && editor.form.email.isEmpty)
        // 撤销前排着的写入作废，不会在之后把名字写回草稿。
        try await Task.sleep(for: ConfigEditorModel.formDebounce + .milliseconds(300))
        #expect(!editor.text.contains("Pending"))
        #expect(!editor.isDirty)
    }

    @Test("草稿有语法错误时表单的修改先挡住、给出原因；草稿修好后自动补写")
    func blockedByInvalidDraft() async throws {
        let fixture = try UIFixture()
        let (repository, _) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor
        let good = editor.text

        editor.text += "[oops\n"
        await editor.waitForValidation()
        #expect(editor.errorLine != nil)
        editor.updateForm { $0.email = "later@example.com" }
        await editor.flushForm()
        #expect(editor.formError?.contains("语法错误") == true)
        #expect(editor.hasUnsavedChanges)
        #expect(!editor.text.contains("later@example.com"))

        editor.text = good
        #expect(await UIProbe.waitUntil { editor.text.contains("email = later@example.com") })
        await editor.flushForm()
        #expect(editor.formError == nil)
        #expect(editor.value("user.email") == "later@example.com")
    }

    @Test("保存前先把表单没写完的修改写进去")
    func saveFlushesForm() async throws {
        let fixture = try UIFixture()
        let (repository, url) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor
        editor.updateForm { $0.name = "Saved Right Away" }
        repository.saveConfig()
        // 保存要连着起好几个 git，全量测试并发时默认的 10 秒不够。
        #expect(await UIProbe.waitUntil(timeout: .seconds(60)) { repository.activity == nil && !editor.hasUnsavedChanges })
        #expect(repository.alert == nil)
        #expect(try await fixture.git("config", "--get", "user.name", in: url) == "Saved Right Away")
    }

    @Test("出错行：git 报的行号映射到 errorLine")
    func errorLineFromGit() async throws {
        let fixture = try UIFixture()
        let (repository, _) = try await open(fixture)
        defer { repository.stop() }
        let editor = repository.configEditor
        let lines = editor.text.components(separatedBy: "\n").count
        editor.text += "[broken\n"
        await editor.waitForValidation()
        #expect(editor.errorLine == lines)
    }

    @Test("占位用的全局值：读隔离的 GIT_CONFIG_GLOBAL，不碰 ~/.gitconfig")
    func inheritedValues() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        let url = try await fixture.makeRepository("inherit")
        try await fixture.git("config", "--global", "user.name", "Global Person", in: url)
        let repository = RepositoryModel(root: url, environment: fixture.environment, credentials: fixture.credentials)
        await repository.start()
        defer { repository.stop() }
        repository.loadConfigEditor()
        let editor = repository.configEditor
        #expect(await UIProbe.waitUntil { editor.inherited["user.name"] == "Global Person" })
        #expect(editor.inherited["user.email"] == nil)
    }
}
