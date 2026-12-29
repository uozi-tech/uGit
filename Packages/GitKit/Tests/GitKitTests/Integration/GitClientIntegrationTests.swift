import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// 通过 `TemporaryRepository` 驱动真实 git，验证参数与解析器配合无误。
@Suite("GitClient 集成")
struct GitClientIntegrationTests {
    // MARK: 仓库识别

    @Test("isRepository / repositoryRoot / 子目录")
    func repositoryDetection() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("nested/deep/file.txt", "x\n")
        let nested = repo.fileURL("nested/deep")

        #expect(await repo.client.isRepository(at: repo.url))
        #expect(await repo.client.isRepository(at: nested))
        #expect(!(await repo.client.isRepository(at: repo.root.appendingPathComponent("home"))))
        #expect(!(await repo.client.isRepository(at: repo.root.appendingPathComponent("missing"))))

        let root = try await repo.client.repositoryRoot(for: nested)
        #expect(root.standardizedFileURL.path == repo.url.standardizedFileURL.path)
    }

    @Test("currentBranch：新仓库、普通分支、分离头指针")
    func currentBranch() async throws {
        let repo = try await TemporaryRepository.make()
        #expect(try await repo.client.currentBranch(in: repo.url) == "main")

        let first = try await repo.commitAll("first", allowEmpty: true)
        try await repo.createBranch("feature/x", checkout: true)
        #expect(try await repo.client.currentBranch(in: repo.url) == "feature/x")

        try await repo.checkout(first)
        #expect(try await repo.client.currentBranch(in: repo.url) == nil)
    }

    // MARK: status

    @Test("status：空仓库")
    func statusOfEmptyRepository() async throws {
        let repo = try await TemporaryRepository.make()
        let status = try await repo.client.status(in: repo.url)
        #expect(status.branch.oid == nil)
        #expect(status.branch.head == .branch("main"))
        #expect(status.entries.isEmpty)
    }

    @Test("status：已暂存 / 未暂存 / 未跟踪 / 删除 / 中文与空格路径")
    func statusEntries() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try repo.write("b.txt", "b\n")
        try repo.write("gone.txt", "g\n")
        try await repo.commitAll("init")

        try repo.write("a.txt", "a changed\n")                 // 未暂存修改
        try repo.write("b.txt", "b changed\n")
        try await repo.git("add", "b.txt")                     // 已暂存修改
        try repo.remove("gone.txt")                            // 未暂存删除
        try repo.write("目录 一/新 文件.txt", "new\n")           // 未跟踪，目录展开到文件

        let status = try await repo.client.status(in: repo.url)
        let byPath = Dictionary(uniqueKeysWithValues: status.entries.map { ($0.path, $0) })
        #expect(byPath["a.txt"]?.index == .unmodified)
        #expect(byPath["a.txt"]?.worktree == .modified)
        #expect(byPath["b.txt"]?.index == .modified)
        #expect(byPath["b.txt"]?.worktree == .unmodified)
        #expect(byPath["gone.txt"]?.worktree == .deleted)
        #expect(byPath["目录 一/新 文件.txt"]?.kind == .untracked)
        #expect(status.entries.count == 4)
    }

    @Test("status：暂存区重命名")
    func statusRename() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("old name.txt", String(repeating: "content line\n", count: 20))
        try await repo.commitAll("init")
        try await repo.git("mv", "old name.txt", "new name.txt")

        let status = try await repo.client.status(in: repo.url)
        let entry = try #require(status.entries.first)
        #expect(status.entries.count == 1)
        #expect(entry.kind == .renamed(similarity: 100))
        #expect(entry.path == "new name.txt")
        #expect(entry.originalPath == "old name.txt")
        #expect(entry.index == .renamed)
    }

    @Test("status：合并冲突")
    func statusConflict() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.commitAll("init", allowEmpty: true)
        try await repo.createConflict(path: "conflict.txt")

        let status = try await repo.client.status(in: repo.url)
        let entry = try #require(status.entries.first { $0.path == "conflict.txt" })
        #expect(entry.kind == .unmerged(.bothModified))
    }

    @Test("status：上游与 ahead/behind")
    func statusUpstream() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("one")

        var status = try await repo.client.status(in: repo.url)
        #expect(status.branch.upstream == nil)
        #expect(status.branch.aheadBehind == nil)

        let origin = try await repo.addOriginAndPush()
        try repo.write("a.txt", "2\n")
        try await repo.commitAll("two")
        try await repo.commitAll("three", allowEmpty: true)

        status = try await repo.client.status(in: repo.url)
        #expect(status.branch.upstream == "origin/main")
        #expect(status.branch.aheadBehind == .init(ahead: 2, behind: 0))
        _ = origin
    }

    @Test("statusSummary：干净 / 未跟踪目录只报目录 / 已暂存 / ahead-behind")
    func statusSummary() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "1\n")
        try await repo.commitAll("one")
        _ = try await repo.addOriginAndPush()

        var summary = try await repo.client.statusSummary(in: repo.url)
        #expect(summary.entries.isEmpty)
        #expect(summary.branch.aheadBehind == .init(ahead: 0, behind: 0))

        try repo.write("新 目录/x.txt", "x\n")
        try repo.write("新 目录/y.txt", "y\n")
        summary = try await repo.client.statusSummary(in: repo.url)
        #expect(summary.entries.map(\.path) == ["新 目录/"])
        #expect(summary.entries.first?.kind == .untracked)

        try repo.remove("新 目录/x.txt")
        try repo.remove("新 目录/y.txt")
        try repo.write("a.txt", "2\n")
        try await repo.git("add", "a.txt")
        summary = try await repo.client.statusSummary(in: repo.url)
        #expect(summary.entries.map(\.path) == ["a.txt"])

        try await repo.commitAll("two")
        summary = try await repo.client.statusSummary(in: repo.url)
        #expect(summary.entries.isEmpty)
        #expect(summary.branch.aheadBehind == .init(ahead: 1, behind: 0))
    }

    @Test("status：分离头指针、stash 计数、忽略文件")
    func statusDetachedStashIgnored() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write(".gitignore", "*.log\n")
        try repo.write("a.txt", "a\n")
        let first = try await repo.commitAll("init")
        try repo.write("a.txt", "stashed\n")
        try await repo.git(["stash", "push", "--quiet"], options: GitRunOptions(environment: repo.nextCommitDateEnvironment()))
        try await repo.checkout(first)
        try repo.write("debug.log", "noise\n")

        let status = try await repo.client.status(in: repo.url, includeIgnored: true)
        #expect(status.branch.head == .detached)
        #expect(status.branch.oid == first)
        #expect(status.stashCount == 1)
        #expect(status.entries.contains { $0.kind == .ignored && $0.path == "debug.log" })

        let withoutIgnored = try await repo.client.status(in: repo.url)
        #expect(!withoutIgnored.entries.contains { $0.kind == .ignored })
    }

    // MARK: log

    @Test("log：空仓库返回空数组")
    func logOfEmptyRepository() async throws {
        let repo = try await TemporaryRepository.make()
        #expect(try await repo.client.log(in: repo.url).isEmpty)
    }

    @Test("log：根提交、合并提交、引用装饰、分页")
    func logGraph() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        let root = try await repo.commitAll("root")
        try await repo.createBranch("feature", checkout: true)
        try repo.write("b.txt", "b\n")
        let featureCommit = try await repo.commitAll("feature work\n\n详细说明\n第二行")
        try await repo.checkout("main")
        try repo.write("c.txt", "c\n")
        let mainCommit = try await repo.commitAll("main work")
        try await repo.git(
            ["merge", "--no-ff", "--no-edit", "-m", "Merge feature", "feature"],
            options: GitRunOptions(environment: repo.nextCommitDateEnvironment())
        )
        let merge = try await repo.git("rev-parse", "HEAD")
        try await repo.git("tag", "v1.0")
        let origin = try await repo.addOriginAndPush()
        _ = origin

        let commits = try await repo.client.log(in: repo.url, remoteNames: ["origin"])
        #expect(commits.count == 4)
        #expect(commits.first?.sha == merge)
        #expect(commits.first?.parents == [mainCommit, featureCommit])
        #expect(commits.first?.isMerge == true)
        #expect(commits.last?.sha == root)
        #expect(commits.last?.isRoot == true)

        let head = try #require(commits.first)
        #expect(head.refs.contains(.localBranch(name: "main", isHead: true)))
        #expect(head.refs.contains(.tag("v1.0")))
        #expect(head.refs.contains(.remoteBranch(remote: "origin", branch: "main")))
        #expect(head.author.name == TemporaryRepository.authorName)
        #expect(head.author.email == TemporaryRepository.authorEmail)
        #expect(head.author.timeZone.secondsFromGMT() == 8 * 3600)

        let feature = try #require(commits.first { $0.sha == featureCommit })
        #expect(feature.subject == "feature work")
        #expect(feature.body == "详细说明\n第二行")
        #expect(feature.refs == [.localBranch(name: "feature", isHead: false)])

        let page = try await repo.client.log(in: repo.url, limit: 2, skip: 1)
        #expect(page.count == 2)
        #expect(page.first?.sha != merge)

        let range = try await repo.client.log(in: repo.url, range: "main..feature")
        #expect(range.isEmpty)

        let pathHistory = try await repo.client.log(in: repo.url, paths: ["b.txt"])
        #expect(pathHistory.map(\.sha) == [featureCommit])
    }

    @Test("log：分离头指针的装饰")
    func logDetached() async throws {
        let repo = try await TemporaryRepository.make()
        let first = try await repo.commitAll("one", allowEmpty: true)
        try await repo.commitAll("two", allowEmpty: true)
        try await repo.checkout(first)
        let commits = try await repo.client.log(in: repo.url)
        #expect(commits.count == 1)
        #expect(commits[0].refs.contains(.detachedHead))
    }

    @Test("log：不存在的修订")
    func logBadRevision() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.commitAll("one", allowEmpty: true)
        let error = await #expect(throws: GitError.self) {
            try await repo.client.log(in: repo.url, range: "no-such-branch")
        }
        #expect(error?.reason == .badRevision)
    }

    // MARK: diff

    @Test("diff：工作区 / 暂存区")
    func diffWorkingTreeAndStaged() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("文件 one.txt", "one\ntwo\nthree\n")
        try await repo.commitAll("init")

        try repo.write("文件 one.txt", "one\n2\nthree\n")
        var files = try await repo.client.diff(in: repo.url, target: .workingTree)
        var file = try #require(files.first)
        #expect(files.count == 1)
        #expect(file.path == "文件 one.txt")
        #expect(file.change == .modified)
        #expect(file.hunks.first?.lines.filter { $0.kind != .context }.map(\.text) == ["two", "2"])
        #expect(try await repo.client.diff(in: repo.url, target: .staged).isEmpty)

        try await repo.git("add", "--all")
        files = try await repo.client.diff(in: repo.url, target: .staged)
        file = try #require(files.first)
        #expect(file.path == "文件 one.txt")
        #expect(try await repo.client.diff(in: repo.url, target: .workingTree).isEmpty)
    }

    @Test("diff：新仓库的暂存区（没有 HEAD）")
    func diffStagedWithoutHead() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("first.txt", "hello\n")
        try await repo.git("add", "first.txt")
        let files = try await repo.client.diff(in: repo.url, target: .staged)
        #expect(files.map(\.change) == [.added])
        #expect(files.first?.newPath == "first.txt")
    }

    @Test("diff：提交（根提交、普通提交、合并提交取第一父）")
    func diffCommit() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        let root = try await repo.commitAll("root")
        try repo.write("a.txt", "a\nb\n")
        try repo.write("new.txt", "new\n")
        let second = try await repo.commitAll("second")

        let rootFiles = try await repo.client.diff(in: repo.url, target: .commit(root))
        #expect(rootFiles.map(\.change) == [.added])
        #expect(rootFiles.first?.path == "a.txt")

        let secondFiles = try await repo.client.diff(in: repo.url, target: .commit(second))
        #expect(secondFiles.map(\.path) == ["a.txt", "new.txt"])
        #expect(secondFiles.map(\.change) == [.modified, .added])

        try await repo.createBranch("side", checkout: true)
        try repo.write("side.txt", "side\n")
        try await repo.commitAll("side")
        try await repo.checkout("main")
        try repo.write("main.txt", "main\n")
        try await repo.commitAll("main")
        try await repo.git(
            ["merge", "--no-ff", "--no-edit", "side"],
            options: GitRunOptions(environment: repo.nextCommitDateEnvironment())
        )
        let mergeFiles = try await repo.client.diff(in: repo.url, target: .commit("HEAD"))
        #expect(mergeFiles.map(\.path) == ["side.txt"])
    }

    @Test("diff：重命名、二进制、模式变更、删除、文件末尾无换行", .enabled(if: !TestPlatform.isWindows, "没有可执行位"))
    func diffEdgeCases() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("rename me.txt", String(repeating: "line\n", count: 30))
        try repo.write("image.bin", data: Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x01, 0x02, 0x00]))
        try repo.write("script.sh", "echo hi\n")
        try repo.write("delete.txt", "bye\n")
        try repo.write("eof.txt", "no newline")
        try await repo.commitAll("init")

        try await repo.git("mv", "rename me.txt", "renamed.txt")
        try repo.write("image.bin", data: Data([0x89, 0x50, 0x4E, 0x47, 0x00, 0x09, 0x09, 0x00]))
        try repo.setExecutable("script.sh")
        try repo.remove("delete.txt")
        try repo.write("eof.txt", "still no newline")
        try await repo.git("add", "--all")

        let files = try await repo.client.diff(in: repo.url, target: .staged)
        let byPath = Dictionary(uniqueKeysWithValues: files.map { ($0.path, $0) })

        #expect(byPath["renamed.txt"]?.change == .renamed(similarity: 100))
        #expect(byPath["renamed.txt"]?.oldPath == "rename me.txt")
        #expect(byPath["image.bin"]?.isBinary == true)
        #expect(byPath["script.sh"]?.change == .modeChanged)
        #expect(byPath["script.sh"]?.newMode == "100755")
        #expect(byPath["delete.txt"]?.change == .deleted)
        let eofLines = byPath["eof.txt"]?.hunks.first?.lines ?? []
        #expect(eofLines.map(\.missingNewlineAtEnd) == [true, true])
    }

    @Test("diff：未跟踪文件（--no-index，退出码 1 视为成功）")
    func diffUntracked() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("草稿 notes.md", "# 标题\n正文\n")
        let files = try await repo.client.diff(in: repo.url, target: .untracked(path: "草稿 notes.md"))
        let file = try #require(files.first)
        #expect(file.change == .added)
        #expect(file.path == "草稿 notes.md")
        #expect(file.hunks.first?.lines.map(\.text) == ["# 标题", "正文"])
    }

    @Test("diff：未跟踪的符号链接（指向目录 / 文件 / 特殊字符路径）与暂存后 git 的输出一致", .enabled(if: !TestPlatform.isWindows, "文件名"))
    func diffUntrackedSymlink() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("skills/real/SKILL.md", "x\n")
        try repo.write("file.txt", "y\n")
        let links = ["skills/dir link": "real", "file link": "file.txt", "quo\"te\tlink": "real"]
        let manager = FileManager.default
        try manager.createDirectory(at: repo.fileURL("skills"), withIntermediateDirectories: true)
        for (link, target) in links {
            try manager.createSymbolicLink(atPath: repo.fileURL(link).path, withDestinationPath: target)
        }
        for (link, target) in links {
            let file = try #require(try await repo.client.diff(in: repo.url, target: .untracked(path: link)).first)
            #expect(file.change == .added)
            #expect(file.path == link)
            #expect(file.newMode == "120000")
            #expect(file.hunks.first?.lines.map(\.text) == [target])
            #expect(file.hunks.first?.lines.first?.missingNewlineAtEnd == true)

            try await repo.git("add", "--", link)
            let staged = try #require(try await repo.client.diff(in: repo.url, target: .staged, paths: [link]).first)
            #expect(staged.path == file.path)
            #expect(staged.newMode == file.newMode)
            #expect(staged.hunks == file.hunks)
            try await repo.git("rm", "--cached", "--quiet", "--", link)
        }
    }

    @Test("diff：未跟踪路径读不了时抛错，不当成「没有改动」")
    func diffUntrackedFailure() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("dir/a.txt", "x\n")
        await #expect(throws: GitError.self) {
            _ = try await repo.client.diff(in: repo.url, target: .untracked(path: "dir"))
        }
    }

    @Test("diff：特殊字符路径（引号、制表符）", .enabled(if: !TestPlatform.isWindows, "文件名"))
    func diffQuotedPath() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.commitAll("init", allowEmpty: true)
        let weird = "quo\"te\tand é.txt"
        try repo.write(weird, "x\n")
        try await repo.git("add", "--all")
        let files = try await repo.client.diff(in: repo.url, target: .staged)
        #expect(files.map(\.path) == [weird])
    }

    @Test("diff：不受用户 diff 配置影响（noprefix、mnemonicPrefix、外部工具、颜色）")
    func diffIgnoresHostileConfig() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try await repo.commitAll("init")
        for (key, value) in [
            ("diff.noprefix", "true"),
            ("diff.mnemonicPrefix", "true"),
            ("diff.external", "false"),
            ("color.ui", "always"),
            ("diff.renames", "false"),
        ] {
            try await repo.git("config", key, value)
        }
        try repo.write("a.txt", "b\n")
        let files = try await repo.client.diff(in: repo.url, target: .workingTree)
        #expect(files.map(\.path) == ["a.txt"])
        #expect(files.first?.hunks.first?.lines.map(\.kind) == [.removed, .added])
    }
}
