import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// 新建仓库（init + 首个提交）与 git 身份 / 用户级配置的读写。
///
/// 用户级配置写进临时目录里的文件（`GIT_CONFIG_GLOBAL` 指向它），不碰真实的 `~/.gitconfig`。
@Suite("GitClient 新建仓库与身份（真实 git）")
struct GitClientIdentityIntegrationTests {
    /// 隔离的沙盒：临时 HOME、空的用户级配置文件、不读系统配置；可选地在环境里给出身份。
    final class Sandbox: Sendable {
        let root: URL
        let globalConfig: URL
        let client: GitClient

        init(environment extra: [String: String] = [:]) throws {
            let base = FileManager.default.temporaryDirectory.appendingPathComponent("GitKitIdentity-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            root = base.resolvingSymlinksInPath()
            let home = root.appendingPathComponent("home", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            globalConfig = home.appendingPathComponent("gitconfig")
            try Data().write(to: globalConfig)
            var environment = TemporaryRepository.isolatedEnvironment(home: home)
            environment["GIT_CONFIG_GLOBAL"] = globalConfig.path
            environment.merge(extra) { $1 }
            client = GitClient(runner: GitRunner(environment: environment))
        }

        deinit { try? FileManager.default.removeItem(at: root) }

        func directory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            return url
        }

        var globalConfigText: String { (try? String(contentsOf: globalConfig, encoding: .utf8)) ?? "" }
    }

    @Test("init 指定分支名：HEAD 指向它、还没有提交；非法分支名被 check-ref-format 挡下")
    func initWithBranch() async throws {
        let sandbox = try Sandbox()
        let directory = try sandbox.directory("project")
        try "keep\n".write(to: directory.appendingPathComponent("existing.txt"), atomically: true, encoding: .utf8)

        try await sandbox.client.initRepository(at: directory, initialBranch: "trunk")
        #expect(await sandbox.client.isRepository(at: directory))
        #expect(try await sandbox.client.currentBranch(in: directory) == "trunk")
        #expect(try await sandbox.client.hasHead(in: directory) == false)
        // 原有文件不动，只是变成未跟踪。
        let status = try await sandbox.client.status(in: directory)
        #expect(status.entries.map(\.path) == ["existing.txt"])

        #expect(await sandbox.client.isValidBranchName("main"))
        #expect(await sandbox.client.isValidBranchName("feature/x"))
        #expect(await sandbox.client.isValidBranchName("a..b") == false)
        #expect(await sandbox.client.isValidBranchName("has space") == false)
        #expect(await sandbox.client.isValidBranchName("") == false)
    }

    @Test("首个提交：暂存全部后以 Initial commit 提交，作者取自仓库配置")
    func initialCommit() async throws {
        let sandbox = try Sandbox()
        let directory = try sandbox.directory("repo")
        try await sandbox.client.initRepository(at: directory, initialBranch: "main")
        try await sandbox.client.setIdentity(GitIdentity(name: "Repo Owner", email: "owner@example.com"), scope: .repository, in: directory)
        try "# repo\n".write(to: directory.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
        try "*.log\n".write(to: directory.appendingPathComponent(".gitignore"), atomically: true, encoding: .utf8)

        try await sandbox.client.stageAll(in: directory)
        let sha = try await sandbox.client.commit(message: "Initial commit", in: directory)
        #expect(sha.count == 40)
        #expect(try await sandbox.client.hasHead(in: directory))
        #expect(try await sandbox.client.headMessage(in: directory) == "Initial commit")
        let author = try await sandbox.client.runner.run(["log", "-1", "--format=%an <%ae>"], in: directory).trimmedStdout
        #expect(author == "Repo Owner <owner@example.com>")
        #expect(try await sandbox.client.status(in: directory).entries.isEmpty)
        // 只写了仓库级，用户级配置文件保持为空。
        #expect(sandbox.globalConfigText.isEmpty)
    }

    @Test("身份检测：没配置时为缺失（不拿主机名猜），配到用户级或仓库级、或经环境变量给出都算有")
    func identityDetection() async throws {
        let sandbox = try Sandbox()
        let directory = try sandbox.directory("repo")
        try await sandbox.client.initRepository(at: directory, initialBranch: "main")

        #expect(try await sandbox.client.hasExplicitIdentity(in: directory) == false)
        #expect(try await sandbox.client.hasExplicitIdentity(in: nil) == false)
        #expect(try await sandbox.client.configuredIdentity(in: directory) == GitIdentity())

        // 只有名字也不够。
        try await sandbox.client.setConfigValue("user.name", "Half", scope: .global, in: nil)
        #expect(try await sandbox.client.hasExplicitIdentity(in: directory) == false)

        try await sandbox.client.setIdentity(GitIdentity(name: "Global User", email: "global@example.com"), scope: .global, in: nil)
        #expect(try await sandbox.client.hasExplicitIdentity(in: nil))
        #expect(try await sandbox.client.hasExplicitIdentity(in: directory))
        #expect(try await sandbox.client.configuredIdentity(scope: .global, in: nil) == GitIdentity(name: "Global User", email: "global@example.com"))
        #expect(sandbox.globalConfigText.contains("global@example.com"))

        // 仓库级覆盖用户级；--local 只读本仓库那层。
        try await sandbox.client.setIdentity(GitIdentity(name: "Local User", email: "local@example.com"), scope: .repository, in: directory)
        #expect(try await sandbox.client.configuredIdentity(in: directory) == GitIdentity(name: "Local User", email: "local@example.com"))
        #expect(try await sandbox.client.configuredIdentity(scope: .repository, in: directory).email == "local@example.com")
        #expect(try await sandbox.client.configuredIdentity(scope: .global, in: directory).email == "global@example.com")

        // 清空用户级：空值即删除，删不存在的项也不报错。
        try await sandbox.client.setIdentity(GitIdentity(), scope: .global, in: nil)
        try await sandbox.client.setIdentity(GitIdentity(), scope: .global, in: nil)
        #expect(try await sandbox.client.hasExplicitIdentity(in: nil) == false)
        #expect(try await sandbox.client.hasExplicitIdentity(in: directory))

        let fromEnvironment = try Sandbox(environment: [
            "GIT_AUTHOR_NAME": "Env", "GIT_AUTHOR_EMAIL": "env@example.com",
            "GIT_COMMITTER_NAME": "Env", "GIT_COMMITTER_EMAIL": "env@example.com",
        ])
        #expect(try await fromEnvironment.client.hasExplicitIdentity(in: nil))
    }

    @Test("缺身份时提交失败归类为 identityUnknown")
    func commitWithoutIdentityIsClassified() async throws {
        let sandbox = try Sandbox()
        let directory = try sandbox.directory("repo")
        try await sandbox.client.initRepository(at: directory, initialBranch: "main")
        // 关掉猜测，模拟主机名不带域名、git 自己拼不出邮箱的机器。
        try await sandbox.client.setConfigValue("user.useConfigOnly", "true", scope: .repository, in: directory)
        try "a\n".write(to: directory.appendingPathComponent("a.txt"), atomically: true, encoding: .utf8)
        try await sandbox.client.stageAll(in: directory)
        await #expect {
            try await sandbox.client.commit(message: "x", in: directory)
        } throws: { error in
            (error as? GitError)?.reason == .identityUnknown
        }
    }

    @Test("默认分支名：读用户级 init.defaultBranch，没配时为 nil")
    func defaultBranch() async throws {
        let sandbox = try Sandbox()
        #expect(try await sandbox.client.defaultInitialBranch() == nil)
        try await sandbox.client.setConfigValue("init.defaultBranch", "develop", scope: .global, in: nil)
        #expect(try await sandbox.client.defaultInitialBranch() == "develop")
        #expect(try await sandbox.client.configValue("init.defaultBranch", scope: .global, in: nil) == "develop")
        try await sandbox.client.setConfigValue("init.defaultBranch", "  ", scope: .global, in: nil)
        #expect(try await sandbox.client.defaultInitialBranch() == nil)
    }
}
