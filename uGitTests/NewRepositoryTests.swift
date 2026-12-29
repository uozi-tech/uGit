import Foundation
import Testing
import GitKit
@testable import uGit

/// 新建仓库：名称 / 目标校验、模板替换、打包的模板资源，以及整条创建流程（真实 git，隔离用户级配置）。
@Suite("新建仓库", .serialized)
@MainActor
struct NewRepositoryTests {
    // MARK: - 校验

    @Test("仓库名：空、. / ..、含 / 或 :、控制字符、过长都不行；中文、空格、点开头可以")
    func nameValidation() {
        #expect(NewRepositoryModel.nameProblem("") == "填写仓库名")
        #expect(NewRepositoryModel.nameProblem("   ") == "填写仓库名")
        #expect(NewRepositoryModel.nameProblem(".") != nil)
        #expect(NewRepositoryModel.nameProblem("..") != nil)
        #expect(NewRepositoryModel.nameProblem("a/b") != nil)
        #expect(NewRepositoryModel.nameProblem("a:b") != nil)
        #expect(NewRepositoryModel.nameProblem("a\u{0007}b") != nil)
        #expect(NewRepositoryModel.nameProblem(String(repeating: "长", count: 100)) == "仓库名太长")
        #expect(NewRepositoryModel.nameProblem("我的 项目") == nil)
        #expect(NewRepositoryModel.nameProblem(".dotfiles") == nil)
        #expect(NewRepositoryModel.nameProblem("  padded  ") == nil)
    }

    @Test("默认分支名的快速检查")
    func branchValidation() {
        #expect(NewRepositoryModel.branchProblem("") != nil)
        #expect(NewRepositoryModel.branchProblem("has space") != nil)
        #expect(NewRepositoryModel.branchProblem("-x") != nil)
        #expect(NewRepositoryModel.branchProblem("main") == nil)
        #expect(NewRepositoryModel.branchProblem("feature/x") == nil)
    }

    @Test("目标目录：不存在或空文件夹可以；非空、同名文件、已是仓库不行；在这里创建时允许非空但必须存在")
    func targetValidation() throws {
        let fixture = try UIFixture()
        let missing = fixture.scratch.appendingPathComponent("missing")
        #expect(NewRepositoryModel.targetProblem(missing, inPlace: false) == nil)
        #expect(NewRepositoryModel.targetProblem(missing, inPlace: true) == "文件夹已不存在")

        let empty = try fixture.makeDirectory("empty")
        try Data().write(to: empty.appendingPathComponent(".DS_Store"))
        #expect(NewRepositoryModel.targetProblem(empty, inPlace: false) == nil)

        let full = try fixture.makeDirectory("full")
        try "x".write(to: full.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        #expect(NewRepositoryModel.targetProblem(full, inPlace: false) == "目标文件夹已存在且不为空")
        #expect(NewRepositoryModel.targetProblem(full, inPlace: true) == nil)

        let file = fixture.scratch.appendingPathComponent("file")
        try "x".write(to: file, atomically: true, encoding: .utf8)
        #expect(NewRepositoryModel.targetProblem(file, inPlace: false) == "已有同名文件")

        let repo = try fixture.makeDirectory("repo")
        try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
        #expect(NewRepositoryModel.targetProblem(repo, inPlace: true) == "该文件夹已是 Git 仓库")
    }

    // MARK: - 模板

    @Test("许可证占位符：[x] 与 {x} 都替换，没给值的替换成空串")
    func licenseSubstitution() {
        let fields = LicenseTemplate.Fields(fullname: "Ada", email: "ada@example.com", project: "demo", description: "", year: "2026")
        #expect(LicenseTemplate.render("Copyright (c) [year] [fullname]", fields: fields) == "Copyright (c) 2026 Ada")
        #expect(LicenseTemplate.render("{project} by {fullname} <[email]>", fields: fields) == "demo by Ada <ada@example.com>")
        #expect(LicenseTemplate.render("[description][year]", fields: fields) == "2026")
        // Apache 附录里给使用者照抄的样例不是占位符，原样保留。
        #expect(LicenseTemplate.render("Copyright [yyyy] [name of copyright owner]", fields: fields) == "Copyright [yyyy] [name of copyright owner]")
    }

    @Test("README：标题 + 可选说明")
    func readme() {
        #expect(ReadmeTemplate.render(name: "demo", description: "") == "# demo\n")
        #expect(ReadmeTemplate.render(name: "demo", description: "  一个演示  \n") == "# demo\n\n一个演示\n")
    }

    @Test("打包的模板：每个 .gitignore 与许可证都在 App 包里；MIT / BSD 有年份与姓名占位符")
    func bundledTemplates() throws {
        #expect(GitignoreTemplate.all.count == 10)
        for template in GitignoreTemplate.all {
            let contents = try #require(template.contents(), "缺 \(template.name).gitignore")
            #expect(!contents.isEmpty)
        }
        #expect(GitignoreTemplate(name: "Node").contents()?.contains("node_modules/") == true)
        #expect(LicenseTemplate.all.map(\.spdx) == ["MIT", "Apache-2.0", "GPL-3.0", "BSD-2-Clause", "BSD-3-Clause", "MPL-2.0", "Unlicense"])
        for license in LicenseTemplate.all {
            let body = try #require(license.body(), "缺 \(license.spdx).license")
            #expect(body.count > 500)
        }
        for spdx in ["MIT", "BSD-2-Clause", "BSD-3-Clause"] {
            let body = try #require(LicenseTemplate.all.first { $0.spdx == spdx }?.body())
            #expect(body.contains("[year]") && body.contains("[fullname]"))
        }
    }

    // MARK: - 创建流程

    /// 用户级已有身份的夹具。
    private func fixtureWithIdentity() async throws -> UIFixture {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        try await fixture.environment.client.setIdentity(GitIdentity(name: "Ada Lovelace", email: "ada@example.com"), scope: .global, in: nil)
        return fixture
    }

    private func fixedNow() -> Date {
        Date(timeIntervalSince1970: 1_767_225_600 + 86_400 * 40)  // 2026-02
    }

    @Test("新建：建文件夹、按指定分支 init、写 README / .gitignore / LICENSE（年份与姓名已替换），以 Initial commit 提交")
    func createNewRepository() async throws {
        let fixture = try await fixtureWithIdentity()
        let parent = try fixture.makeDirectory("parent")
        let model = NewRepositoryModel(environment: fixture.environment, defaults: fixture.defaults)
        model.now = fixedNow
        model.parentDirectory = parent
        model.name = "  demo  "
        model.description = "演示仓库"
        model.gitignore = GitignoreTemplate(name: "Swift")
        model.license = LicenseTemplate.all.first { $0.spdx == "MIT" }
        model.defaultBranch = "trunk"
        #expect(model.validationMessage == nil)
        #expect(fixture.defaults.string(forKey: DefaultsKey.newRepositoryParentDirectory) == parent.path)

        let outcome = try #require(await model.create())
        let root = parent.appendingPathComponent("demo")
        #expect(outcome == NewRepositoryModel.Outcome(root: root, committed: true, warning: nil))
        let client = fixture.environment.client
        #expect(try await client.currentBranch(in: root) == "trunk")
        #expect(try await client.headMessage(in: root) == "Initial commit")
        #expect(try await client.status(in: root).entries.isEmpty)
        let files = try await fixture.git("ls-files", in: root)
        #expect(files.split(separator: "\n").sorted() == [".gitignore", "LICENSE", "README.md"])
        #expect(try String(contentsOf: root.appendingPathComponent("README.md"), encoding: .utf8) == "# demo\n\n演示仓库\n")
        let license = try String(contentsOf: root.appendingPathComponent("LICENSE"), encoding: .utf8)
        #expect(license.contains("Copyright (c) 2026 Ada Lovelace"))
        #expect(!license.contains("[year]"))
        #expect(try String(contentsOf: root.appendingPathComponent(".gitignore"), encoding: .utf8) == GitignoreTemplate(name: "Swift").contents())

        // 再建同名：那里已经是仓库，不能创建。
        #expect(model.validationMessage == "该文件夹已是 Git 仓库")
    }

    @Test("非法分支名：check-ref-format 拦下，留在弹窗里、不建文件夹")
    func invalidBranchStaysInSheet() async throws {
        let fixture = try await fixtureWithIdentity()
        let parent = try fixture.makeDirectory("parent")
        let model = NewRepositoryModel(environment: fixture.environment, defaults: fixture.defaults)
        model.parentDirectory = parent
        model.name = "demo"
        model.defaultBranch = "a..b"
        #expect(model.validationMessage == nil)
        #expect(await model.create() == nil)
        #expect(model.phase == .failed(message: "「a..b」不是合法的分支名", detail: nil))
        #expect(!FileManager.default.fileExists(atPath: parent.appendingPathComponent("demo").path))
    }

    @Test("在这里创建：不建子文件夹，已有 README 保留，已有文件一起进首个提交")
    func createInPlace() async throws {
        let fixture = try await fixtureWithIdentity()
        let folder = try fixture.makeDirectory("existing project")
        try "# 原来的说明\n".write(to: folder.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "print(1)\n".write(to: folder.appendingPathComponent("main.py"), atomically: true, encoding: .utf8)
        let model = NewRepositoryModel(environment: fixture.environment, inPlace: folder, defaults: fixture.defaults)
        #expect(model.name == "existing project")
        #expect(model.target == folder)
        #expect(model.keepsExistingFile("README.md"))
        #expect(!model.keepsExistingFile(".gitignore"))
        model.gitignore = GitignoreTemplate(name: "Python")
        #expect(model.validationMessage == nil)

        let outcome = try #require(await model.create())
        #expect(outcome.root == folder)
        #expect(outcome.committed)
        #expect(try String(contentsOf: folder.appendingPathComponent("README.md"), encoding: .utf8) == "# 原来的说明\n")
        let files = try await fixture.git("ls-files", in: folder)
        #expect(files.split(separator: "\n").sorted() == [".gitignore", "README.md", "main.py"])
        // 在这里创建不改记住的父目录。
        #expect(fixture.defaults.string(forKey: DefaultsKey.newRepositoryParentDirectory) == nil)
    }

    @Test("缺 git 身份：先问身份；设置了就提交，选稍后就只建仓库不提交")
    func identityBeforeInitialCommit() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        let parent = try fixture.makeDirectory("parent")

        // 「稍后」。
        let later = NewRepositoryModel(environment: fixture.environment, defaults: fixture.defaults)
        later.parentDirectory = parent
        later.name = "later"
        var asked: [URL] = []
        later.requestIdentity = { url in asked.append(url); return false }
        let skipped = try #require(await later.create())
        #expect(asked == [parent.appendingPathComponent("later")])
        #expect(!skipped.committed)
        #expect(skipped.warning?.contains("未创建首个提交") == true)
        #expect(try await fixture.environment.client.hasHead(in: skipped.root) == false)

        // 设置为「只用于这个仓库」后继续。
        let model = NewRepositoryModel(environment: fixture.environment, defaults: fixture.defaults)
        model.parentDirectory = parent
        model.name = "configured"
        model.license = LicenseTemplate.all.first { $0.spdx == "BSD-3-Clause" }
        model.now = fixedNow
        let client = fixture.environment.client
        model.requestIdentity = { url in
            try? await client.setIdentity(GitIdentity(name: "Repo Only", email: "repo@example.com"), scope: .repository, in: url)
            return true
        }
        let outcome = try #require(await model.create())
        #expect(outcome.committed)
        let raw = try await client.runner.run(["cat-file", "-p", "HEAD"], in: outcome.root).stdoutString
        #expect(raw.contains("author Repo Only <repo@example.com>"))
        #expect(try String(contentsOf: outcome.root.appendingPathComponent("LICENSE"), encoding: .utf8).contains("Copyright (c) 2026, Repo Only"))
        // 用户级配置没被写。
        #expect(try String(contentsOf: try #require(fixture.globalConfig), encoding: .utf8).isEmpty)
    }

    @Test("默认分支名读 init.defaultBranch；用户改过就不覆盖")
    func defaultBranchFromConfig() async throws {
        let fixture = try UIFixture(isolatedGlobalConfig: true)
        try await fixture.environment.client.setConfigValue("init.defaultBranch", "develop", scope: .global, in: nil)
        let model = NewRepositoryModel(environment: fixture.environment, defaults: fixture.defaults)
        #expect(model.defaultBranch == "main")
        await model.loadDefaults()
        #expect(model.defaultBranch == "develop")

        let edited = NewRepositoryModel(environment: fixture.environment, defaults: fixture.defaults)
        edited.defaultBranch = "trunk"
        edited.defaultBranchEdited = true
        await edited.loadDefaults()
        #expect(edited.defaultBranch == "trunk")
    }
}
