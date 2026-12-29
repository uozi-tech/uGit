import Foundation
import Testing
import GitKit
import HostingKit
@testable import uGit

/// git 身份：检测（隔离的用户级配置）、身份弹窗的校验 / 预填 / 保存、提交前拦截与重试、设置页的用户级配置、首次启动提示。
///
/// 全部经 `UIFixture(isolatedGlobalConfig: true)`：`GIT_CONFIG_GLOBAL` 指向临时文件，不碰真实的 `~/.gitconfig`。
@Suite("git 身份", .serialized)
@MainActor
struct GitIdentityTests {
    @Test("弹窗校验：姓名、邮箱必填，邮箱要像邮箱，不能带尖括号")
    func validation() {
        #expect(GitIdentityPrompt.validate(name: "", email: "a@b") == "填写姓名")
        #expect(GitIdentityPrompt.validate(name: "Ada", email: " ") == "填写邮箱")
        #expect(GitIdentityPrompt.validate(name: "Ada", email: "ada") == "邮箱格式不正确")
        #expect(GitIdentityPrompt.validate(name: "Ada", email: "a da@b") == "邮箱格式不正确")
        #expect(GitIdentityPrompt.validate(name: "Ada", email: "<a@b>") == "邮箱格式不正确")
        #expect(GitIdentityPrompt.validate(name: "A<da>", email: "a@b") != nil)
        #expect(GitIdentityPrompt.validate(name: "Ada Lovelace", email: "ada@example.com") == nil)
    }

    @Test("托管账号推荐：显示名 + 已验证主邮箱；没有邮箱时 GitHub 用隐私邮箱")
    func accountSuggestion() throws {
        let gitea = try #require(HostingEndpoint.gitea("https://git.example.com"))
        let withEmails = HostingAccount(endpoint: gitea, login: "ada", id: 7, name: "Ada Lovelace", emails: [
            HostingEmail(email: "old@example.com", isVerified: true),
            HostingEmail(email: "unverified@example.com", isVerified: false, isPrimary: true),
            HostingEmail(email: "ada@example.com", isVerified: true, isPrimary: true),
        ], token: "t")
        #expect(GitIdentityPrompt.suggestion(from: withEmails) == GitIdentity(name: "Ada Lovelace", email: "ada@example.com"))

        let github = HostingAccount(endpoint: .gitHubDotCom, login: "octo", id: 42, token: "t")
        #expect(GitIdentityPrompt.suggestion(from: github) == GitIdentity(name: "octo", email: "42+octo@users.noreply.github.com"))

        let noEmail = HostingAccount(endpoint: gitea, login: "bob", id: 1, token: "t")
        #expect(GitIdentityPrompt.suggestion(from: noEmail) == GitIdentity(name: "bob", email: nil))
    }

    @Test("从账号填入只填空着的栏")
    func fillKeepsTypedValues() throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        let prompt = GitIdentityPrompt(reason: .onboarding, repository: nil, current: GitIdentity(name: "Typed"),
                                       client: fixture.environment.client) { _ in }
        prompt.fill(from: HostingAccount(endpoint: .gitHubDotCom, login: "octo", id: 42, token: "t"))
        #expect(prompt.name == "Typed")
        #expect(prompt.email == "42+octo@users.noreply.github.com")
    }

    @Test("保存到用户级：写进隔离的 GIT_CONFIG_GLOBAL 文件；保存到仓库：只写仓库配置")
    func saveScopes() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        let globalFile = try #require(fixture.globalConfig)
        let client = fixture.environment.client
        let repository = try await fixture.makeRepository("repo")
        #expect(try await client.hasExplicitIdentity(in: repository) == false)

        var results: [Bool] = []
        let local = GitIdentityPrompt(reason: .beforeCommit, repository: repository, current: GitIdentity(), client: client) { results.append($0) }
        local.name = "Repo User"
        local.email = "repo@example.com"
        local.scope = .repository
        await local.save()
        #expect(results == [true])
        #expect(try await client.configuredIdentity(scope: .repository, in: repository) == GitIdentity(name: "Repo User", email: "repo@example.com"))
        #expect(try String(contentsOf: globalFile, encoding: .utf8).isEmpty)
        #expect(try await client.hasExplicitIdentity(in: nil) == false)

        let global = GitIdentityPrompt(reason: .onboarding, repository: nil, current: GitIdentity(), client: client) { results.append($0) }
        global.name = " Ada "
        global.email = "ada@example.com"
        // 没有仓库时 scope 选什么都只写用户级。
        global.scope = .repository
        await global.save()
        #expect(results == [true, true])
        #expect(try await client.configuredIdentity(scope: .global, in: nil) == GitIdentity(name: "Ada", email: "ada@example.com"))
        #expect(try String(contentsOf: globalFile, encoding: .utf8).contains("ada@example.com"))

        // 取消只回调一次。
        let cancelled = GitIdentityPrompt(reason: .onboarding, repository: nil, current: GitIdentity(), client: client) { results.append($0) }
        cancelled.cancel()
        cancelled.cancel()
        #expect(results == [true, true, false])
    }

    @Test("提交前缺身份：不提交、请窗口弹身份弹窗；设置后重试即提交，草稿保留到提交成功")
    func commitAsksForIdentity() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        let url = try await fixture.makeRepository("repo")
        try await fixture.commit(["a.txt": "1\n"], message: "init", in: url)
        try "2\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "a.txt", in: url)
        let model = try await fixture.openRepository(url)
        defer { model.stop() }
        #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .staged } })
        let head = model.status?.branch.oid

        var retries: [() -> Void] = []
        model.onRequestIdentity = { retry in if let retry { retries.append(retry) } }
        model.changes.draft.summary = "改成 2"
        model.commit()
        #expect(await UIProbe.waitUntil { retries.count == 1 && model.activity == nil })
        #expect(model.alert == nil)
        #expect(model.changes.draft.summary == "改成 2")
        #expect(try await fixture.environment.client.runner.run(["rev-parse", "HEAD"], in: url).trimmedStdout == head)

        try await fixture.environment.client.setIdentity(GitIdentity(name: "Ada", email: "ada@example.com"), scope: .global, in: nil)
        retries[0]()
        #expect(await UIProbe.waitUntil { model.activity == nil && model.changes.draft.isEmpty })
        let author = try await fixture.environment.client.runner.run(["log", "-1", "--format=%an <%ae>"], in: url).trimmedStdout
        #expect(author == "Ada <ada@example.com>")
        #expect(model.identityConfirmed)
    }

    @Test("提交前缺身份、没有窗口能弹：普通失败框，文案说明要设置身份（不是 git 原始报错）")
    func commitWithoutWindowShowsAlert() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        let url = try await fixture.makeRepository("repo")
        try "1\n".write(to: url.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await fixture.git("add", "a.txt", in: url)
        let model = try await fixture.openRepository(url)
        defer { model.stop() }
        #expect(await UIProbe.waitUntil { model.changes.sections.contains { $0.kind == .staged } })
        model.changes.draft.summary = "init"
        model.commit()
        #expect(await UIProbe.waitUntil { model.alert != nil })
        #expect(model.alert?.message == GitErrorPresentation.identityUnknownMessage)
        #expect(model.alert?.detail == nil)
    }

    @Test("git 报缺身份（其他会建提交的操作）：归类后转身份弹窗，不弹原始输出")
    func identityFailureRoutesToPrompt() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        let url = try await fixture.makeRepository("repo")
        let model = try await fixture.openRepository(url)
        defer { model.stop() }
        var requests: [Bool] = []
        model.onRequestIdentity = { retry in requests.append(retry == nil) }
        model.identityConfirmed = true
        let failure = GitCommandFailure(arguments: ["stash"], exitCode: 128,
                                        stderr: "Author identity unknown\n\n*** Please tell me who you are.")
        model.presentFailure(GitError.commandFailed(failure), title: "储藏失败")
        #expect(requests == [true])
        #expect(model.alert == nil)
        #expect(!model.identityConfirmed)
    }

    @Test("设置页：读写用户级 user.name / user.email / init.defaultBranch，留空即删除，非法分支名不写")
    func globalSettings() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        let client = fixture.environment.client
        try await client.setIdentity(GitIdentity(name: "Old", email: "old@example.com"), scope: .global, in: nil)
        let model = GitGlobalConfigModel(client: { fixture.environment.client })
        await model.load()
        #expect(model.state == .loaded)
        #expect(model.name == "Old")
        #expect(model.email == "old@example.com")
        #expect(model.defaultBranch == "")
        #expect(!model.hasChanges)

        model.name = "New"
        model.email = ""
        model.defaultBranch = "trunk"
        #expect(model.hasChanges)
        await model.save()
        #expect(model.saveMessage?.isError == false)
        #expect(try await client.configuredIdentity(scope: .global, in: nil) == GitIdentity(name: "New", email: nil))
        #expect(try await client.configValue("init.defaultBranch", scope: .global, in: nil) == "trunk")
        #expect(!model.hasChanges)

        model.email = "bad"
        #expect(model.validationMessage == "邮箱格式不正确")
        model.email = ""
        model.defaultBranch = "a..b"
        await model.save()
        #expect(model.saveMessage?.isError == true)
        #expect(try await client.configValue("init.defaultBranch", scope: .global, in: nil) == "trunk")
    }

    @Test("首次启动：用户级没有身份就弹；点稍后记住、下次不再弹；已有身份不弹")
    func onboarding() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        await fixture.environment.validate()
        let window = fixture.makeWindowModel()

        let check = Task { await window.checkIdentityOnLaunch() }
        #expect(await UIProbe.waitUntil { window.identityPrompt != nil })
        #expect(window.identityPrompt?.reason == .onboarding)
        #expect(window.identityPrompt?.repository == nil)
        window.identityPrompt?.cancel()
        await check.value
        #expect(window.identityPrompt == nil)
        #expect(fixture.defaults.bool(forKey: DefaultsKey.identityOnboardingDismissed))

        await window.checkIdentityOnLaunch()
        #expect(window.identityPrompt == nil)

        // 有身份时（清掉「稍后」标记）也不弹。
        fixture.defaults.removeObject(forKey: DefaultsKey.identityOnboardingDismissed)
        try await fixture.environment.client.setIdentity(GitIdentity(name: "Ada", email: "ada@example.com"), scope: .global, in: nil)
        await window.checkIdentityOnLaunch()
        #expect(window.identityPrompt == nil)
    }
}
