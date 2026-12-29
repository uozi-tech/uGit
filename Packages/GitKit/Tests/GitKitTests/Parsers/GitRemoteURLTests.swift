import Foundation
import Testing
@testable import GitKit

@Suite("remote URL 解析")
struct GitRemoteURLTests {
    @Test("scp 风格", arguments: [
        ("git@github.com:octo/hello.git", GitRemoteURL(host: "github.com", owner: "octo", name: "hello")),
        ("git@github.com:octo/hello", GitRemoteURL(host: "github.com", owner: "octo", name: "hello")),
        ("github.com:octo/hello.git", GitRemoteURL(host: "github.com", owner: "octo", name: "hello")),
        ("git@Git.Example.com:Team/App.git", GitRemoteURL(host: "git.example.com", owner: "Team", name: "App")),
        ("git@gitlab.com:group/sub/repo.git", GitRemoteURL(host: "gitlab.com", owner: "group/sub", name: "repo")),
    ])
    func scpLike(raw: String, expected: GitRemoteURL) {
        #expect(GitRemoteURL(parsing: raw) == expected)
    }

    @Test("ssh:// 与 git://，端口保留", arguments: [
        ("ssh://git@git.example.com:2222/team/app.git", GitRemoteURL(host: "git.example.com", port: 2222, owner: "team", name: "app")),
        ("ssh://git.example.com/team/app", GitRemoteURL(host: "git.example.com", owner: "team", name: "app")),
        ("git+ssh://git@host.io/a/b.git", GitRemoteURL(host: "host.io", owner: "a", name: "b")),
        ("git://host.io:9418/a/b.git", GitRemoteURL(host: "host.io", port: 9418, owner: "a", name: "b")),
        ("ssh://git@[::1]:22/a/b.git", GitRemoteURL(host: "::1", port: 22, owner: "a", name: "b")),
    ])
    func sshURLs(raw: String, expected: GitRemoteURL) {
        #expect(GitRemoteURL(parsing: raw) == expected)
    }

    @Test("http(s)，含端口、凭据、末尾斜杠", arguments: [
        ("https://github.com/octo/hello.git", GitRemoteURL(host: "github.com", owner: "octo", name: "hello")),
        ("https://github.com/octo/hello", GitRemoteURL(host: "github.com", owner: "octo", name: "hello")),
        ("https://github.com/octo/hello/", GitRemoteURL(host: "github.com", owner: "octo", name: "hello")),
        ("http://gitea.local:3000/team/app.git", GitRemoteURL(host: "gitea.local", port: 3000, owner: "team", name: "app")),
        ("https://user:token@gitea.local:3000/team/app.git", GitRemoteURL(host: "gitea.local", port: 3000, owner: "team", name: "app")),
        ("HTTPS://GitHub.com/Octo/Hello.GIT", GitRemoteURL(host: "github.com", owner: "Octo", name: "Hello")),
    ])
    func httpURLs(raw: String, expected: GitRemoteURL) {
        #expect(GitRemoteURL(parsing: raw) == expected)
    }

    @Test("不识别的写法返回 nil", arguments: [
        "",
        "/Users/me/repo.git",
        "./relative/repo",
        "file:///Users/me/repo.git",
        "https://github.com/onlyowner",
        "git@github.com:repo.git",
        "C:\\repos\\x",
        "https://host:notaport/a/b",
    ])
    func unrecognised(raw: String) {
        #expect(GitRemoteURL(parsing: raw) == nil)
    }

    @Test("hostWithPort 与 github.com 判定")
    func helpers() throws {
        let gitea = try #require(GitRemoteURL(parsing: "https://gitea.local:3000/a/b"))
        #expect(gitea.hostWithPort == "gitea.local:3000")
        #expect(!gitea.isGitHubDotCom)
        let github = try #require(GitRemoteURL(parsing: "git@github.com:a/b.git"))
        #expect(github.hostWithPort == "github.com")
        #expect(github.isGitHubDotCom)
    }
}
