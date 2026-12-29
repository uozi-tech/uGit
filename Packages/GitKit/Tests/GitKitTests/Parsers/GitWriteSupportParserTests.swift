import Foundation
import Testing
@testable import GitKit

@Suite("进度 / 凭据提示 / 提交说明 / stash / tag / 忽略规则 解析")
struct GitWriteSupportParserTests {
    // MARK: 进度

    @Test("进度行：百分比、计数、remote 前缀、附加信息")
    func progressLines() throws {
        let receiving = try #require(GitProgressParser.parse("Receiving objects:  45% (450/1000), 1.20 MiB | 2.00 MiB/s"))
        #expect(receiving.phase == "Receiving objects")
        #expect(receiving.percent == 45)
        #expect(receiving.completed == 450)
        #expect(receiving.total == 1000)
        #expect(receiving.detail == "1.20 MiB | 2.00 MiB/s")
        #expect(!receiving.isRemote)

        let remote = try #require(GitProgressParser.parse("remote: Compressing objects: 100% (5/5), done."))
        #expect(remote.isRemote)
        #expect(remote.phase == "Compressing objects")
        #expect(remote.percent == 100)
        #expect(remote.detail.isEmpty)

        let enumerating = try #require(GitProgressParser.parse("remote: Enumerating objects: 5, done."))
        #expect(enumerating.percent == nil)
        #expect(enumerating.completed == 5)

        #expect(GitProgressParser.parse("Cloning into 'repo'...") == nil)
        #expect(GitProgressParser.parse("To /tmp/remote.git") == nil)
        #expect(GitProgressParser.parse(" * [new branch]      main -> main") == nil)
        #expect(GitProgressParser.parse("hint: Updates were rejected") == nil)
    }

    @Test("总体进度：按阶段加权、后面的阶段开始即视前面完成、单调不减")
    func aggregation() throws {
        var fetch = GitProgressAggregator(kind: .fetch)
        #expect(fetch.ingest("Cloning into 'x'...") == nil)
        let compressUpdate = fetch.ingest("remote: Compressing objects: 100% (5/5), done.")
        let compress = try #require(compressUpdate)
        #expect(abs(compress.fraction - 0.15) < 0.0001)  // counting 没出现，但后面的阶段已开始，视为完成
        let receiveUpdate = fetch.ingest("Receiving objects:  50% (5/10)")
        let receive = try #require(receiveUpdate)
        #expect(abs(receive.fraction - (0.05 + 0.1 + 0.325)) < 0.0001)
        let resolveUpdate = fetch.ingest("Resolving deltas: 100% (3/3), done.")
        let resolve = try #require(resolveUpdate)
        #expect(abs(resolve.fraction - 1) < 0.0001)
        let lateUpdate = fetch.ingest("Receiving objects:  10% (1/10)")
        let late = try #require(lateUpdate)
        #expect(late.fraction == 1)

        var push = GitProgressAggregator(kind: .push)
        let writingUpdate = push.ingest("Writing objects:  50% (1/2)")
        let writing = try #require(writingUpdate)
        #expect(abs(writing.fraction - 0.6) < 0.0001)
    }

    // MARK: 凭据提示

    @Test("askpass 提示：用户名 / 密码（带端口与用户名）/ ssh 口令 / 主机确认 / ssh 密码")
    func askpassPrompts() throws {
        guard case .username(let host) = GitAskpassPrompt(parsing: "Username for 'https://git.example.com:3000': ") else {
            Issue.record("expected username"); return
        }
        #expect(host.scheme == "https")
        #expect(host.host == "git.example.com")
        #expect(host.port == 3000)
        #expect(host.hostWithPort == "git.example.com:3000")

        let password = GitAskpassPrompt(parsing: "Password for 'https://alice@GitHub.com': ")
        guard case .password(let pwHost) = password else { Issue.record("expected password"); return }
        #expect(pwHost.username == "alice")
        #expect(pwHost.host == "github.com")
        #expect(pwHost.effectivePort == 443)
        #expect(password.isSecret)

        #expect(GitAskpassPrompt(parsing: "Enter passphrase for key '/Users/me/.ssh/id_ed25519': ") == .sshKeyPassphrase(keyPath: "/Users/me/.ssh/id_ed25519"))
        #expect(GitAskpassPrompt(parsing: "git@example.com's password: ") == .sshPassword(user: "git", host: "example.com"))
        if case .sshHostConfirmation = GitAskpassPrompt(parsing: "The authenticity of host 'x' can't be established.\nAre you sure you want to continue connecting (yes/no/[fingerprint])? ") {} else {
            Issue.record("expected host confirmation")
        }
        #expect(GitAskpassPrompt(parsing: "Something else: ") == .other("Something else:"))
    }

    @Test("凭据主机：默认端口与显式默认端口等价，不同端口不等价")
    func credentialHostMatching() throws {
        let plain = try #require(GitCredentialHost(url: "https://git.example.com"))
        let explicit = try #require(GitCredentialHost(url: "https://bob@git.example.com:443/org/repo.git"))
        let other = try #require(GitCredentialHost(url: "https://git.example.com:3000"))
        #expect(plain.matches(explicit))
        #expect(!plain.matches(other))
        #expect(explicit.withoutUsername == plain)
        #expect(explicit.hostWithPort == "git.example.com")
        #expect(other.withoutUsername.description == "https://git.example.com:3000")
    }

    // MARK: 提交说明

    @Test("提交说明：标题 + 正文 + 共同作者 trailer，往返拆分")
    func commitMessage() throws {
        let authors = [GitCoAuthor(name: "张三", email: "zs@example.com"), try #require(GitCoAuthor(parsing: "Li Si <ls@example.com>"))]
        let message = GitCommitMessage.compose(summary: "  修复登录 ", description: "#123 根因是…\n\n第二段", coAuthors: authors)
        #expect(message == "修复登录\n\n#123 根因是…\n\n第二段\n\nCo-authored-by: 张三 <zs@example.com>\nCo-authored-by: Li Si <ls@example.com>\n")

        let split = GitCommitMessage.split(message)
        #expect(split.summary == "修复登录")
        #expect(split.description == "#123 根因是…\n\n第二段")
        #expect(split.coAuthors == authors)

        #expect(GitCommitMessage.compose(summary: "only", description: "") == "only\n")
        // 正文已以 trailer 结尾：接在后面不空行。
        let withSignoff = GitCommitMessage.compose(summary: "s", description: "Signed-off-by: A <a@x>", coAuthors: [authors[0]])
        #expect(withSignoff == "s\n\nSigned-off-by: A <a@x>\nCo-authored-by: 张三 <zs@example.com>\n")
        #expect(GitCoAuthor(parsing: "no email") == nil)
        #expect(GitCoAuthor(parsing: "<a@b>") == nil)
    }

    @Test("共同作者：只认末段 trailer 块，键不分大小写，去重；正文中间的不算")
    func coAuthorTrailers() throws {
        let message = """
        修复登录

        正文里提到 Co-authored-by: Mid <mid@x.com> 不算

        Signed-off-by: A <a@x.com>
        Co-Authored-By: Claude <noreply@anthropic.com>
        co-authored-by: 张三 <ZS@example.com>
        Co-authored-by: 张三 <zs@example.com>
        """
        #expect(GitCommitMessage.coAuthors(in: message).map(\.email) == ["noreply@anthropic.com", "ZS@example.com"])
        // 末段混了不是 trailer 的行：整段不算 trailer 块。
        #expect(GitCommitMessage.coAuthors(in: "s\n\nCo-authored-by: A <a@x.com>\n随便一句话").isEmpty)
        // 标题行本身不算。
        #expect(GitCommitMessage.coAuthors(in: "Co-authored-by: A <a@x.com>").isEmpty)
        // 续行（以空白开头）允许。
        #expect(GitCommitMessage.coAuthors(in: "s\n\nNote: long\n  continued\nCo-authored-by: A <a@x.com>").map(\.name) == ["A"])
        // amend 拆分同样不分大小写。
        let split = GitCommitMessage.split("s\n\nbody\n\nCo-Authored-By: B <b@x.com>\n")
        #expect(split.coAuthors.map(\.email) == ["b@x.com"])
        #expect(split.description == "body")

        let signature = GitSignature(name: "张三", email: "zs@example.com", date: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        let commit = GitCommit(sha: "a", parents: [], author: signature, committer: signature, refs: [], subject: "修复登录",
                               body: message.components(separatedBy: "\n").dropFirst(2).joined(separator: "\n"))
        // 与作者同邮箱（不分大小写）的去掉。
        #expect(commit.coAuthors.map(\.name) == ["Claude"])
        let plain = GitCommit(sha: "b", parents: [], author: signature, committer: signature, refs: [], subject: "s", body: "")
        #expect(plain.coAuthors.isEmpty)
    }

    @Test("提交的共同作者只从正文最后一段找，结果和拿全文找一样", arguments: [
        "Co-authored-by: A <a@x.com>",
        "Co-authored-by: A <a@x.com>\n\n",
        "body\n\nCo-authored-by: A <a@x.com>\n",
        "body\r\n\r\nCo-authored-by: A <a@x.com>\r\n",
        "body\n \t\nSigned-off-by: B <b@x.com>\nCo-authored-by: A <a@x.com>\n  \n",
        "Co-authored-by: A <a@x.com>\n\nlast paragraph",
        "Co-authored-by: A <a@x.com>\n\nCo-authored-by: B <b@x.com>",
        "\n\nCo-authored-by: 张三 <z@x.com>",
        "中文\n\u{a0}\nCo-authored-by: A <a@x.com>",
        "\n", " ", "",
    ])
    func coAuthorsFromLastParagraph(body: String) {
        let signature = GitSignature(name: "me", email: "me@example.com", date: Date(timeIntervalSince1970: 0), timeZone: .gmt)
        let commit = GitCommit(sha: "a", parents: [], author: signature, committer: signature, refs: [], subject: "s", body: body)
        #expect(commit.coAuthors == GitCommitMessage.coAuthors(in: "s\n\n" + body))
    }

    // MARK: stash / tag

    @Test("stash list：位置按输出顺序，分支从说明里解析")
    func stashList() throws {
        let data = Data("\u{1e}aaa\u{0}1767225600\u{0}WIP on main: 1a2b3c4 subject\n\u{1e}bbb\u{0}1767225660\u{0}On feature/x: 我的说明\n\u{1e}ccc\u{0}1767225720\u{0}WIP on (no branch): 1234567 x\n".utf8)
        let entries = try GitStashParser.parse(data)
        #expect(entries.map(\.index) == [0, 1, 2])
        #expect(entries.map(\.sha) == ["aaa", "bbb", "ccc"])
        #expect(entries[0].branch == "main")
        #expect(entries[1].branch == "feature/x")
        #expect(entries[1].displayMessage == "我的说明")
        #expect(entries[2].branch == nil)
        #expect(entries[1].selector == "stash@{1}")
        #expect(entries[0].date == Date(timeIntervalSince1970: 1_767_225_600))
    }

    @Test("tag：附注 tag 剥到目标提交")
    func tags() throws {
        let data = Data("\u{1e}refs/tags/v1.0\u{0}tagobj\u{0}commit1\u{0}tag\u{0}2026-01-01T08:00:00+08:00\u{0}Release 1.0\n\u{1e}refs/tags/light\u{0}commit2\u{0}\u{0}commit\u{0}2026-01-02T08:00:00+08:00\u{0}subject\n".utf8)
        let tags = try GitTagParser.parse(data)
        #expect(tags.map(\.name) == ["v1.0", "light"])
        #expect(tags[0].targetSHA == "commit1")
        #expect(tags[0].isAnnotated)
        #expect(tags[1].targetSHA == "commit2")
        #expect(!tags[1].isAnnotated)
        #expect(tags[0].date != nil)
    }

    // MARK: 忽略规则 / 失败分类

    @Test(".gitignore 规则：锚定路径、转义通配、扩展名、追加去重")
    func ignoreRules() {
        #expect(GitIgnoreRule.pattern(forPath: "build/out.log") == "/build/out.log")
        #expect(GitIgnoreRule.pattern(forPath: "a[1]*.txt") == "/a\\[1\\]\\*.txt")
        #expect(GitIgnoreRule.pattern(forPath: "#notes") == "/#notes")
        #expect(GitIgnoreRule.pattern(forExtensionOf: "logs/app.log") == "*.log")
        #expect(GitIgnoreRule.pattern(forExtensionOf: "Makefile") == nil)
        #expect(GitIgnoreRule.pattern(forExtensionOf: ".env") == nil)
        #expect(GitIgnoreRule.appending("*.log", to: "") == "*.log\n")
        #expect(GitIgnoreRule.appending("*.log", to: "node_modules") == "node_modules\n*.log\n")
        #expect(GitIgnoreRule.appending("*.log", to: "*.log\n") == "*.log\n")
    }

    @Test(".gitignore 规则：上层文件夹与共同文件夹")
    func ignoreFolders() {
        #expect(GitIgnoreRule.folders(containing: "a/b/c.txt") == ["a/", "a/b/"])
        #expect(GitIgnoreRule.folders(containing: "top.txt") == [])
        // 未跟踪的嵌套仓库 / 空目录带尾斜杠，不列它自己。
        #expect(GitIgnoreRule.folders(containing: ".claude/worktrees/agent-1/") == [".claude/", ".claude/worktrees/"])
        #expect(GitIgnoreRule.pattern(forPath: ".claude/worktrees/") == "/.claude/worktrees/")
        #expect(GitIgnoreRule.pattern(forPath: "a[1]/") == "/a\\[1\\]/")
        #expect(GitIgnoreRule.commonFolders(of: [".claude/worktrees/agent-1/", ".claude/worktrees/agent-2/"]) == [".claude/", ".claude/worktrees/"])
        #expect(GitIgnoreRule.commonFolders(of: ["a/b/x", "a/c/y"]) == ["a/"])
        #expect(GitIgnoreRule.commonFolders(of: ["a/x", "b/y"]) == [])
        #expect(GitIgnoreRule.commonFolders(of: ["a/b/x"]) == ["a/", "a/b/"])
        #expect(GitIgnoreRule.commonFolders(of: []) == [])
    }

    @Test("新增的失败分类")
    func failureReasons() {
        #expect(GitFailureReason(classifying: "error: The branch 'x' is not fully merged.") == .branchNotFullyMerged)
        #expect(GitFailureReason(classifying: " ! [rejected]        main -> main (fetch first)\nerror: failed to push some refs") == .pushRejected)
        #expect(GitFailureReason(classifying: " ! [rejected]        main -> main (stale info)") == .pushRejected)
        #expect(GitFailureReason(classifying: "error: Your local changes to the following files would be overwritten by checkout:") == .localChangesWouldBeOverwritten)
        #expect(GitFailureReason(classifying: "nothing to commit, working tree clean") == .nothingToCommit)
        #expect(GitFailureReason(classifying: "fatal: Authentication failed for 'https://x/'\nerror: failed to push some refs") == .authenticationFailed)
        // 没配身份：提交的输出里 stdout 的「nothing added」也可能拼在后面，身份要排在前面判。
        #expect(GitFailureReason(classifying: "Author identity unknown\n\n*** Please tell me who you are.\n\nRun\n\n  git config --global user.email \"you@example.com\"") == .identityUnknown)
        #expect(GitFailureReason(classifying: "fatal: unable to auto-detect email address (got 'jacky@mac.(none)')") == .identityUnknown)
        #expect(GitFailureReason(classifying: "fatal: no email was given and auto-detection is disabled") == .identityUnknown)
        #expect(GitFailureReason(classifying: "fatal: empty ident name (for <a@b>) not allowed") == .identityUnknown)
    }
}
