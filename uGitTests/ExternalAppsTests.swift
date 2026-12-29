import Foundation
import GitKit
import HostingKit
import Testing
@testable import uGit

/// 外部编辑器 / 终端：检测映射、选择的存取与解析、打开时交给启动器的东西。全部注入假查找与假启动器，
/// 不依赖本机装了什么，也不启动任何应用。
@Suite("集成：外部编辑器与终端")
struct ExternalAppsTests {
    private static func defaults() -> UserDefaults {
        UserDefaults(suiteName: "uGitTests.externalApps.\(UUID().uuidString)")!
    }

    /// 只「装了」给出的 bundle id，记录每次启动。
    private final class Fake {
        var installed: [String: URL]
        var launched: [(app: ExternalApp, target: URL)] = []
        var existingPaths: Set<String> = []
        init(_ installed: [String: String]) {
            self.installed = installed.mapValues { URL(fileURLWithPath: $0, isDirectory: true) }
        }

        func integration(defaults: UserDefaults) -> ExternalAppIntegration {
            ExternalAppIntegration(
                lookup: { [unowned self] in self.installed[$0] },
                fileExists: { [unowned self] in self.existingPaths.contains($0) },
                launcher: { [unowned self] app, target in self.launched.append((app, target)) },
                defaults: defaults
            )
        }
    }

    @Test("按 bundle id 检测，保持清单顺序；同一应用的备用 id 也认")
    func detection() {
        let fake = Fake([
            "dev.zed.Zed": "/Applications/Zed.app",
            "com.microsoft.VSCode": "/Applications/Visual Studio Code.app",
            "com.sublimetext.3": "/Applications/Sublime Text.app",
            "com.uozi.uTerm": "/Applications/uTerm.app",
            "com.apple.Terminal": "/System/Applications/Utilities/Terminal.app",
            "io.alacritty": "/Applications/Alacritty.app",
        ])
        let integration = fake.integration(defaults: Self.defaults())
        let editors = integration.availableApps(.editor)
        #expect(editors.map(\.name) == ["Visual Studio Code", "Zed", "Sublime Text"])
        #expect(editors[2].bundleIdentifier == "com.sublimetext.3")
        #expect(editors.allSatisfy { $0.launch == .openWith })

        let terminals = integration.availableApps(.terminal)
        #expect(terminals.map(\.name) == ["Terminal", "uTerm", "Alacritty"])
        #expect(terminals.last?.launch == .executable("alacritty", arguments: ["--working-directory", ExternalAppDefinition.pathPlaceholder]))
    }

    @Test("清单覆盖要求的编辑器与终端（含 uTerm）")
    func catalogCoverage() {
        let editorIDs = Set(ExternalAppCatalog.editors.flatMap(\.bundleIdentifiers))
        for id in ["com.microsoft.VSCode", "com.todesktop.230313mzl4w4u92", "dev.zed.Zed", "com.sublimetext.4", "com.apple.dt.Xcode",
                   "com.jetbrains.intellij", "com.panic.Nova", "com.barebones.bbedit", "com.macromates.TextMate"] {
            #expect(editorIDs.contains(id), "缺编辑器 \(id)")
        }
        let terminalIDs = Set(ExternalAppCatalog.terminals.flatMap(\.bundleIdentifiers))
        for id in ["com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
                   "com.github.wez.wezterm", "org.alacritty", "net.kovidgoyal.kitty", "com.uozi.uTerm"] {
            #expect(terminalIDs.contains(id), "缺终端 \(id)")
        }
        // 同一 bundle id 不能出现在两项里（检测结果会重复）。
        for list in [ExternalAppCatalog.editors, ExternalAppCatalog.terminals] {
            let ids = list.flatMap(\.bundleIdentifiers)
            #expect(Set(ids).count == ids.count)
        }
    }

    @Test("选择的编码：空 = 自动，bundle: / path: 前缀")
    func choiceRawValue() {
        #expect(ExternalAppChoice(rawValue: "") == .automatic)
        #expect(ExternalAppChoice(rawValue: "garbage") == .automatic)
        #expect(ExternalAppChoice(rawValue: "bundle:") == .automatic)
        #expect(ExternalAppChoice(rawValue: "bundle:dev.zed.Zed") == .bundle("dev.zed.Zed"))
        #expect(ExternalAppChoice(rawValue: "path:/Applications/My Editor.app") == .custom(path: "/Applications/My Editor.app"))
        for choice in [ExternalAppChoice.automatic, .bundle("com.apple.dt.Xcode"), .custom(path: "/x/y.app")] {
            #expect(ExternalAppChoice(rawValue: choice.rawValue) == choice)
        }
    }

    @Test("解析选择：自动取第一个；选的应用卸载了 / 自选的 .app 不在了为 nil")
    func resolution() {
        let defaults = Self.defaults()
        let fake = Fake(["com.apple.dt.Xcode": "/Applications/Xcode.app", "dev.zed.Zed": "/Applications/Zed.app"])
        let integration = fake.integration(defaults: defaults)

        #expect(integration.resolvedApp(.editor)?.name == "Zed")

        defaults.set(ExternalAppChoice.bundle("com.apple.dt.Xcode").rawValue, forKey: DefaultsKey.integrationEditor)
        #expect(integration.resolvedApp(.editor)?.name == "Xcode")

        defaults.set(ExternalAppChoice.bundle("com.microsoft.VSCode").rawValue, forKey: DefaultsKey.integrationEditor)
        #expect(integration.resolvedApp(.editor) == nil)

        defaults.set(ExternalAppChoice.custom(path: "/Apps/Fancy Edit.app").rawValue, forKey: DefaultsKey.integrationEditor)
        #expect(integration.resolvedApp(.editor) == nil)
        fake.existingPaths = ["/Apps/Fancy Edit.app"]
        let custom = integration.resolvedApp(.editor)
        #expect(custom?.name == "Fancy Edit")
        #expect(custom?.bundleIdentifier == nil)
        #expect(custom?.choice == .custom(path: "/Apps/Fancy Edit.app"))

        // 终端的选择存在另一个键里，互不影响。
        #expect(integration.resolvedApp(.terminal) == nil)
        #expect(ExternalAppIntegration.inert(defaults: defaults).resolvedApp(.editor) == nil)
    }

    @Test("打开：编辑器拿到原目标；终端拿到文件时改成所在目录")
    func openPassesTarget() async throws {
        let fake = Fake(["com.microsoft.VSCode": "/Applications/Visual Studio Code.app", "com.apple.Terminal": "/T.app"])
        let integration = fake.integration(defaults: Self.defaults())
        let file = URL(fileURLWithPath: "/repo/src/main.swift")
        let editor = try #require(integration.resolvedApp(.editor))
        try await integration.open(file, with: editor, role: .editor)
        let terminal = try #require(integration.resolvedApp(.terminal))
        try await integration.open(file, with: terminal, role: .terminal)
        try await integration.open(URL(fileURLWithPath: "/repo", isDirectory: true), with: terminal, role: .terminal)

        #expect(fake.launched.map(\.app.name) == ["Visual Studio Code", "Terminal", "Terminal"])
        #expect(fake.launched.map(\.target.path) == ["/repo/src/main.swift", "/repo/src", "/repo"])
    }

    @Test("包内可执行文件的参数：{path} 换成目标目录")
    func executableArguments() {
        let arguments = ExternalAppIntegration.arguments(["start", "--cwd", ExternalAppDefinition.pathPlaceholder],
                                                         target: URL(fileURLWithPath: "/a b/repo", isDirectory: true))
        #expect(arguments == ["start", "--cwd", "/a b/repo"])
    }

    @Test("窗口：没有可用的编辑器时提示去设置 › 集成；有时交给启动器")
    func windowOpensOrNotices() async throws {
        let fixture = try UIFixture()
        let window = fixture.makeWindowModel()
        let repo = URL(fileURLWithPath: "/tmp/repo", isDirectory: true)

        window.openExternally(.editor, url: repo)
        #expect(window.notice?.action == .openIntegrationSettings)
        #expect(window.notice?.text == WindowModel.missingAppMessage(.editor))

        let fake = Fake(["com.apple.Terminal": "/T.app"])
        window.externalApps = fake.integration(defaults: fixture.defaults)
        window.openExternally(.editor, url: repo)
        #expect(window.notice?.text == WindowModel.missingAppMessage(.editor))

        window.openExternally(.terminal, url: repo)
        #expect(await UIProbe.waitUntil { fake.launched.count == 1 })
        #expect(fake.launched.first?.target == repo)
    }

    @Test("uService：没装时提示；装了把工作区配置交给它")
    func opensServiceConfig() async throws {
        let fixture = try UIFixture()
        let window = fixture.makeWindowModel()
        let config = URL(fileURLWithPath: "/tmp/repo/dev.uservice")
        let fake = Fake([:])
        window.externalApps = fake.integration(defaults: fixture.defaults)
        window.openInUService(config)
        #expect(window.notice?.text == "没有安装 uService")

        fake.installed["com.uozi.uService"] = URL(fileURLWithPath: "/Applications/uService.app")
        window.openInUService(config)
        #expect(await UIProbe.waitUntil { fake.launched.count == 1 })
        #expect(fake.launched.first?.app.name == "uService")
        #expect(fake.launched.first?.target == config)
    }
}

/// 「在 GitHub / Gitea 查看」的地址。
@Suite("托管网页地址")
struct HostingWebLinksTests {
    private let giteaEndpoint = HostingEndpoint.gitea("https://git.example.com:3000")!

    private func account(_ endpoint: HostingEndpoint) -> HostingAccount {
        HostingAccount(endpoint: endpoint, login: "me", id: 1, token: "tok")
    }

    @Test("GitHub：分支 /tree/<分支>（含斜杠与中文），提交 /commit/<sha>")
    func gitHub() throws {
        let links = try #require(HostingWebLinks.resolve(remoteURL: "git@github.com:octo/app.git", remoteName: "origin", accounts: []))
        #expect(links.platform == .github)
        #expect(links.platformName == "GitHub")
        #expect(links.repositoryURL.absoluteString == "https://github.com/octo/app")
        #expect(links.branchURL("feature/中文 x").absoluteString == "https://github.com/octo/app/tree/feature/%E4%B8%AD%E6%96%87%20x")
        #expect(links.branchURL("fix#1").absoluteString == "https://github.com/octo/app/tree/fix%231")
        #expect(links.commitURL("0123abcd").absoluteString == "https://github.com/octo/app/commit/0123abcd")
        #expect(RepositoryModel.viewOnWebTitle(links) == "在 GitHub 查看")
    }

    @Test("Gitea：分支 /src/branch/<分支>，提交 /commit/<sha>，端口保留")
    func giteaLinks() throws {
        let links = try #require(HostingWebLinks.resolve(remoteURL: "https://git.example.com:3000/team/app.git", remoteName: "origin",
                                                         accounts: [account(giteaEndpoint)]))
        #expect(links.platform == .gitea)
        #expect(links.branchURL("release/1.0").absoluteString == "https://git.example.com:3000/team/app/src/branch/release/1.0")
        #expect(links.commitURL("abc").absoluteString == "https://git.example.com:3000/team/app/commit/abc")
        #expect(RepositoryModel.viewOnWebTitle(links) == "在 Gitea 查看")
    }

    @Test("没有账号的非 github.com 主机、本地路径：不给地址（菜单项隐藏）")
    func unknownHosts() {
        #expect(HostingWebLinks.resolve(remoteURL: "https://git.example.com:3000/team/app.git", remoteName: "origin", accounts: []) == nil)
        #expect(HostingWebLinks.resolve(remoteURL: "/srv/git/app.git", remoteName: "origin", accounts: []) == nil)
        #expect(HostingWebLinks.resolve(remotes: [], accounts: []) == nil)
    }

    @Test("多个 remote：origin 优先；API 给的仓库地址（GHE）也照样拼")
    func remotesAndEnterprise() throws {
        let links = try #require(HostingWebLinks.resolve(remotes: [
            GitRemote(name: "upstream", url: "https://github.com/up/app.git"),
            GitRemote(name: "origin", url: "https://github.com/me/app.git"),
        ], accounts: []))
        #expect(links.remoteName == "origin")
        #expect(links.repositoryURL.absoluteString == "https://github.com/me/app")

        let ghe = HostingWebLinks(platform: .githubEnterprise, repositoryURL: URL(string: "https://ghe.corp/team/app/")!, remoteName: "origin")
        #expect(ghe.branchURL("main").absoluteString == "https://ghe.corp/team/app/tree/main")
    }

    @Test("分支在网页上的名字：远端分支要属于托管的 remote；本地分支取那个 remote 上的上游")
    func remoteBranchName() {
        let links = HostingWebLinks(platform: .github, repositoryURL: URL(string: "https://github.com/o/r")!, remoteName: "origin")
        func branch(_ name: String, _ kind: GitBranch.Kind, upstream: String? = nil) -> GitBranch {
            GitBranch(refName: "refs/x/\(name)", name: name, kind: kind, sha: "s", upstream: upstream)
        }
        #expect(links.remoteBranchName(for: branch("feature/x", .remote("origin"))) == "feature/x")
        #expect(links.remoteBranchName(for: branch("feature/x", .remote("fork"))) == nil)
        #expect(links.remoteBranchName(for: branch("local", .local, upstream: "origin/feature/y")) == "feature/y")
        #expect(links.remoteBranchName(for: branch("local", .local, upstream: "fork/feature/y")) == nil)
        #expect(links.remoteBranchName(for: branch("local", .local)) == nil)
    }
}
