import Foundation
import Testing
@testable import HostingKit

@Suite("remote 解析")
struct HostingRemoteTests {
    @Test("常见 remote 形态", arguments: [
        ("https://github.com/octocat/Hello-World.git", HostingRemote(transport: .https, host: "github.com", owner: "octocat", name: "Hello-World")),
        ("https://git.example.com:3000/jacky/uGit", HostingRemote(transport: .https, host: "git.example.com", port: 3000, owner: "jacky", name: "uGit")),
        ("http://192.168.1.10:8080/team/app.git", HostingRemote(transport: .http, host: "192.168.1.10", port: 8080, owner: "team", name: "app")),
        ("https://user:pat@Git.Example.com:3000/jacky/uGit.git", HostingRemote(transport: .https, host: "git.example.com", port: 3000, owner: "jacky", name: "uGit")),
        ("git@github.com:octocat/Hello-World.git", HostingRemote(transport: .ssh, host: "github.com", owner: "octocat", name: "Hello-World")),
        ("ssh://git@git.example.com:2222/jacky/uGit.git", HostingRemote(transport: .ssh, host: "git.example.com", port: 2222, owner: "jacky", name: "uGit")),
        ("octocat/Hello-World", HostingRemote(transport: .none, host: nil, owner: "octocat", name: "Hello-World")),
    ])
    func parse(input: String, expected: HostingRemote) {
        #expect(HostingRemote(remoteURL: input) == expected)
    }

    @Test("无法识别的输入", arguments: ["", "not a remote", "https://github.com/onlyowner", "file:///tmp/repo.git", "a/b/c"])
    func invalid(input: String) {
        #expect(HostingRemote(remoteURL: input) == nil)
    }
}

@Suite("remote → 账号匹配")
struct AccountMatcherTests {
    let dotCom = HostingAccount(endpoint: .gitHubDotCom, login: "octocat", id: 1, token: "gho")
    let ghes = HostingAccount(endpoint: TestEndpoints.ghes, login: "corp", id: 2, token: "ghe")
    let gitea3000 = HostingAccount(endpoint: HostingEndpoint.gitea("https://git.example.com:3000")!, login: "jacky", id: 7, token: "pat")
    let gitea443 = HostingAccount(endpoint: HostingEndpoint.gitea("https://git.example.com")!, login: "jacky2", id: 8, token: "pat2")

    var all: [HostingAccount] { [gitea443, gitea3000, ghes, dotCom] }

    @Test("非标准端口的 Gitea：https remote 按 host + 端口精确命中（修 Electron 丢端口的缺口）")
    func giteaNonStandardPort() {
        #expect(AccountMatcher.match(remoteURL: "https://git.example.com:3000/jacky/uGit.git", in: all) == .matched(gitea3000))
        #expect(AccountMatcher.match(remoteURL: "https://git.example.com/jacky/uGit.git", in: all) == .matched(gitea443))
        #expect(AccountMatcher.match(remoteURL: "https://git.example.com:443/jacky/uGit.git", in: all) == .matched(gitea443))
    }

    @Test("同 host 不同端口不能误配")
    func portMismatch() {
        #expect(AccountMatcher.match(remoteURL: "https://git.example.com:3000/jacky/uGit.git", in: [gitea443]) == .none)
        #expect(AccountMatcher.match(remoteURL: "https://git.example.com/jacky/uGit.git", in: [gitea3000]) == .none)
        #expect(AccountMatcher.match(remoteURL: "http://git.example.com:3000/jacky/uGit.git", in: [gitea3000]) == .matched(gitea3000))
    }

    @Test("ssh remote 的端口是 SSH 端口，只比 host")
    func sshHostOnly() {
        #expect(AccountMatcher.match(remoteURL: "ssh://git@git.example.com:2222/jacky/uGit.git", in: [gitea3000, dotCom]) == .matched(gitea3000))
        #expect(AccountMatcher.match(remoteURL: "git@github.com:octocat/Hello-World.git", in: all) == .matched(dotCom))
        #expect(AccountMatcher.match(remoteURL: "git@github.corp.example.com:org/app.git", in: all) == .matched(ghes))
    }

    @Test("ssh remote 同 host 有多个实例时返回探测列表")
    func sshAmbiguous() {
        #expect(AccountMatcher.match(remoteURL: "git@git.example.com:jacky/uGit.git", in: all) == .probe([gitea443, gitea3000]))
    }

    @Test("GitHub 别名主机")
    func gitHubAliases() {
        #expect(AccountMatcher.match(remoteURL: "ssh://git@ssh.github.com:443/octocat/Hello-World.git", in: all) == .matched(dotCom))
        #expect(AccountMatcher.match(remoteURL: "https://www.github.com/octocat/Hello-World", in: all) == .matched(dotCom))
    }

    @Test("没有对应账号")
    func noAccount() {
        #expect(AccountMatcher.match(remoteURL: "https://gitlab.com/a/b.git", in: all) == .none)
        #expect(AccountMatcher.match(remoteURL: "https://github.com/a/b.git", in: [gitea3000]) == .none)
        #expect(AccountMatcher.match(remoteURL: "garbage", in: all) == .none)
    }

    @Test("只有 owner/name：按 github.com → Enterprise → Gitea 探测，无 token 的垫底")
    func aliasProbeOrder() {
        let anonymous = HostingAccount(endpoint: .gitHubDotCom, login: "anon", id: 0, token: "")
        let match = AccountMatcher.match(remoteURL: "octocat/Hello-World", in: [gitea3000, anonymous, ghes, dotCom, gitea443])
        #expect(match == .probe([dotCom, ghes, gitea3000, gitea443, anonymous]))
        #expect(AccountMatcher.match(remoteURL: "octocat/Hello-World", in: []) == .none)
    }

    @Test("resolve：探测第一个能访问的账号")
    func resolveProbes() async throws {
        let remote = try #require(HostingRemote(remoteURL: "git@git.example.com:jacky/uGit.git"))
        let found = await AccountMatcher.resolve(remote, in: all) { $0.login == "jacky" }
        #expect(found == gitea3000)
        let none = await AccountMatcher.resolve(remote, in: all) { _ in false }
        #expect(none == nil)
        let direct = await AccountMatcher.resolve(try #require(HostingRemote(remoteURL: "https://git.example.com:3000/a/b")), in: all) { _ in
            Issue.record("精确命中时不应探测")
            return false
        }
        #expect(direct == gitea3000)
    }
}
