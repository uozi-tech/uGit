import Foundation
import GitKit
import Testing
@testable import uGit

/// 提交框 ⚙ 选项：对 `canCommit` 与 `git commit` 参数的影响、本次选项在提交后复位（真实 git，隔离配置）。
@Suite("提交选项", .serialized)
@MainActor
struct CommitOptionsTests {
    @Test("选项状态：任一项开着才算「有选项」；摘要按菜单顺序；还没有提交时不能 amend")
    func optionState() {
        let off = CommitOptionState(amend: false, skipHooks: false, signoff: false, allowEmpty: false)
        #expect(!off.anyActive)
        #expect(off.activeSummary.isEmpty)
        let on = CommitOptionState(amend: false, skipHooks: true, signoff: true, allowEmpty: false)
        #expect(on.anyActive)
        #expect(on.isOn(.skipHooks) && on.isOn(.signoff) && !on.isOn(.allowEmpty))
        #expect(on.activeSummary == ["跳过提交钩子", "添加 Signed-off-by"].formatted(.list(type: .and)))
        #expect(CommitOption.available(hasHead: true) == [.amend, .skipHooks, .signoff, .allowEmpty])
        #expect(CommitOption.available(hasHead: false) == [.skipHooks, .signoff, .allowEmpty])
    }

    @Test("草稿复位：提交后 / 中止时清掉本次选项；取消 amend 换掉说明时保留")
    func draftReset() {
        let draft = CommitDraft()
        draft.skipHooks = true
        draft.allowEmpty = true
        draft.summary = "x"
        draft.reset(keepingCommitOptions: true)
        #expect(draft.skipHooks && draft.allowEmpty && draft.summary.isEmpty)
        draft.reset()
        #expect(!draft.skipHooks && !draft.allowEmpty)
    }

    /// 一个提交过、工作区干净的仓库；仓库级配置了身份（提交前的身份检查要过）；偏好写进夹具的私有域。
    private func makeModel(_ fixture: UIFixture) async throws -> RepositoryModel {
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["README.md": "hello\n"], message: "init", in: url)
        try await fixture.git("config", "user.name", "提交者", in: url)
        try await fixture.git("config", "user.email", "me@example.com", in: url)
        let model = try await fixture.openRepository(url)
        model.settingsDefaults = fixture.defaults
        return model
    }

    @Test("允许空提交：没有暂存也能提交，参数带 --allow-empty；提交成功后本次选项复位")
    func allowEmpty() async throws {
        let fixture = try UIFixture()
        let model = try await makeModel(fixture)
        defer { model.stop() }
        model.changes.draft.summary = "空提交"
        #expect(!model.canCommit, "没有暂存的改动、没开「允许空提交」时不能提交")
        model.changes.draft.allowEmpty = true
        #expect(model.canCommit)
        #expect(model.commitParameters == CommitParameters(
            message: GitCommitMessage.compose(summary: "空提交", description: "", coAuthors: []),
            amend: false, signoff: false, allowEmpty: true, noVerify: false
        ))

        let before = try await fixture.git("rev-parse", "HEAD", in: model.root)
        model.commit()
        #expect(await UIProbe.waitUntil { model.activity == nil && model.changes.draft.isEmpty })
        #expect(model.alert == nil, "\(model.alert?.message ?? "")")
        #expect(try await fixture.git("rev-parse", "HEAD~1", in: model.root) == before)
        #expect(try await fixture.git("log", "-1", "--format=%s", in: model.root) == "空提交")
        #expect(!model.changes.draft.allowEmpty, "允许空提交只对这一次")
    }

    @Test("钩子拒绝提交：提示框的输出区拿到带颜色的原文，复制得到整理后的纯文本")
    func hookFailureOutput() async throws {
        let fixture = try UIFixture()
        let model = try await makeModel(fixture)
        defer { model.stop() }
        let hook = model.root.appendingPathComponent(".git/hooks/pre-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        // 一条 `\r` 刷新的进度（stdout，git 会转到 stderr）+ 一行红色粗体的错误。
        let script = """
        #!/bin/sh
        printf 'lint  10%%\\r'
        printf 'lint 100%%\\033[K\\n'
        printf '\\033[1;31m✖ 2 problems\\033[0m\\n' >&2
        exit 1
        """
        try script.write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try "b\n".write(to: model.root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "b.txt", in: model.root)
        model.refreshNow()
        #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .staged } })

        model.changes.draft.summary = "被钩子拦下"
        model.commit()
        #expect(await UIProbe.waitUntil { model.activity == nil && model.alert != nil })
        let alert = try #require(model.alert)
        #expect(alert.message == "git 命令失败（退出码 1），输出如下。")
        let detail = try #require(alert.detail)
        #expect(detail.contains("\u{1B}[1;31m"), "原文保留颜色，界面据此着色")
        #expect(GitErrorPresentation.plainOutput(detail) == "lint 100%\n✖ 2 problems")
        #expect(model.changes.draft.summary == "被钩子拦下", "失败不丢草稿")
    }

    @Test("跳过提交钩子：参数带 --no-verify，绕过拒绝提交的 pre-commit；Signed-off-by 取自 App 偏好")
    func skipHooksAndSignoff() async throws {
        let fixture = try UIFixture()
        let model = try await makeModel(fixture)
        defer { model.stop() }
        let hook = model.root.appendingPathComponent(".git/hooks/pre-commit")
        try FileManager.default.createDirectory(at: hook.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 1\n".write(to: hook, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: hook.path)
        try "b\n".write(to: model.root.appendingPathComponent("b.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "b.txt", in: model.root)
        model.refreshNow()
        #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .staged } })

        model.commitSignoff = true
        #expect(fixture.defaults.bool(forKey: DefaultsKey.commitSignoff), "偏好写进注入的私有域")
        model.changes.draft.summary = "绕过钩子"
        model.changes.draft.skipHooks = true
        #expect(model.commitParameters.noVerify && model.commitParameters.signoff)
        model.commit()
        #expect(await UIProbe.waitUntil { model.activity == nil && model.changes.draft.isEmpty })
        #expect(model.alert == nil, "\(model.alert?.message ?? "")")
        let message = try await fixture.git("log", "-1", "--format=%B", in: model.root)
        #expect(message.hasPrefix("绕过钩子"))
        #expect(message.contains("Signed-off-by: 提交者 <me@example.com>"))
        #expect(!model.changes.draft.skipHooks, "跳过钩子只对这一次")
        #expect(model.commitSignoff, "Signed-off-by 是 App 级偏好，提交后不复位")
    }
}
