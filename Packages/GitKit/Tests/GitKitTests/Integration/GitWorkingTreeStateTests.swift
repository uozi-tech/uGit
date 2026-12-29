import Foundation
import GitKitTestSupport
import Testing
@testable import GitKit

/// `workingTreeState`：一次读完的增删行数，必须与逐个文件跑 `git diff` 数出来的一致；子进程数不随文件数增长。
@Suite("工作区状态与行数")
struct GitWorkingTreeStateTests {
    /// 参照：tolo 原来的做法，每个文件一条 git diff，再数补丁里的行。
    private func reference(_ entry: GitStatusEntry, hasHead: Bool, in repo: TemporaryRepository) async throws -> GitWorkingTreeState.LineCount {
        var options = GitRunOptions.readOnly
        options.acceptedExitCodes = [0, 1]
        let arguments: [String]
        if entry.kind == .untracked || !hasHead {
            guard !entry.path.hasSuffix("/"), (try? FileManager.default.attributesOfItem(atPath: repo.fileURL(entry.path).path)) != nil else { return .init() }
            arguments = ["-c", "color.ui=false", "diff", "--no-ext-diff", "--no-textconv", "--no-index", "--", "/dev/null", entry.path]
        } else {
            arguments = GitWorkingTreeCounter.patchArguments + [entry.path] + (entry.originalPath.map { [$0] } ?? [])
        }
        return GitWorkingTreeCounter.countPatch(try await repo.runner.run(arguments, in: repo.url, options: options).stdout)
    }

    private func expectMatchesReference(_ repo: TemporaryRepository, minimum: Int) async throws -> GitWorkingTreeState {
        let state = try await repo.client.workingTreeState(at: repo.url)
        #expect(state.status == (try await repo.client.status(in: repo.url)))
        #expect(state.lineCounts.count == state.status.entries.count)
        #expect(state.status.entries.count >= minimum)
        for (entry, count) in zip(state.status.entries, state.lineCounts) {
            let expected = try await reference(entry, hasHead: state.status.branch.oid != nil, in: repo)
            #expect(count == expected, "\(entry.path) \(entry.kind)")
        }
        return state
    }

    private func lines(_ count: Int, _ prefix: String = "line") -> String { (0..<count).map { "\(prefix) \($0)\n" }.joined() }

    @Test("各种改动逐个与 git diff 一致")
    func matchesPerFileDiff() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write(".gitattributes", "*.dat binary\n*.txtbin diff\n")
        for name in ["edit.txt", "staged.txt", "both.txt", "gone.txt", "old-name.txt", "old-edit.txt", "mode.sh", "to-link.txt", "conflict.txt", "中文 空格.txt", "reverted.txt"] {
            try repo.write(name, lines(30, name))
        }
        try repo.write("no-newline.txt", "a\nb")
        try repo.write("image.bin", data: Data([1, 0, 2, 0, 3]))
        try repo.write(TestPlatform.fileName("deep/[x]*.txt"), "glob\n")
        _ = try await repo.commitAll("base")

        try await repo.createBranch("other", checkout: true)
        try repo.write("conflict.txt", lines(30, "theirs"))
        _ = try await repo.commitAll("theirs")
        try await repo.checkout("main")
        try repo.write("conflict.txt", lines(30, "ours"))
        _ = try await repo.commitAll("ours")
        _ = try? await repo.git("merge", "--no-edit", "other")

        try repo.write("edit.txt", lines(20, "edit.txt") + "new\n")
        try repo.write("staged.txt", "only\n")
        try repo.write("both.txt", lines(30, "both.txt") + "one\n")
        try repo.write("reverted.txt", "temporary\n")
        try await repo.git("mv", "old-name.txt", "new-name.txt")
        try await repo.git("mv", "old-edit.txt", "new-edit.txt")
        try await repo.git("add", "staged.txt", "both.txt", "reverted.txt")
        try repo.write("both.txt", lines(29, "both.txt") + "two\n")
        try repo.write("reverted.txt", lines(30, "reverted.txt"))
        try repo.write("new-edit.txt", lines(30, "old-edit.txt") + "after rename\n")
        try repo.remove("gone.txt")
        try repo.setExecutable("mode.sh")
        try repo.remove("to-link.txt")
        try FileManager.default.createSymbolicLink(atPath: repo.fileURL("to-link.txt").path, withDestinationPath: "edit.txt")
        try repo.write("中文 空格.txt", "改\n")
        try repo.write("no-newline.txt", "a\nc")
        try repo.write("image.bin", data: Data([9, 0, 9]))
        try repo.write(TestPlatform.fileName("deep/[x]*.txt"), "glob\nmore\n")
        // 未跟踪
        try repo.write("new/plain.txt", lines(7))
        try repo.write("new/no-newline.txt", "x\ny")
        try repo.write("new/empty.txt", "")
        try repo.write("new/zero.bin", data: Data([65, 0, 10]))
        try repo.write("new/late-nul.txt", data: Data(repeating: 65, count: 9000) + [10, 0, 10])
        try repo.write("new/forced.dat", "text but binary\n")
        try repo.write("new/forced.txtbin", data: Data([65, 0, 10, 66, 10]))
        try repo.write(TestPlatform.fileName("new/引号\"\n.txt"), "q\n")
        try FileManager.default.createSymbolicLink(atPath: repo.fileURL("new/link").path, withDestinationPath: "plain.txt")
        try await repo.git("init", "--quiet", "nested")

        let state = try await expectMatchesReference(repo, minimum: 22)
        #expect(state.status.entries.contains { if case .unmerged = $0.kind { true } else { false } })
        #expect(state.status.entries.contains { $0.originalPath == "old-edit.txt" })
        let named = Dictionary(zip(state.status.entries.map(\.path), state.lineCounts), uniquingKeysWith: { first, _ in first })
        #expect(named["new/plain.txt"] == .init(additions: 7))
        #expect(named["new/forced.dat"]?.isBinary == true)
        #expect(named["gone.txt"] == .init(deletions: 30))
        #expect(state.gitDirectory.lastPathComponent == ".git")
    }

    @Test("还没有提交、子目录、干净的仓库")
    func unusualRepositories() async throws {
        let empty = try await TemporaryRepository.make()
        try empty.write("staged.txt", lines(3))
        try empty.write("sub/untracked.txt", lines(4))
        try await empty.git("add", "staged.txt")
        let first = try await expectMatchesReference(empty, minimum: 2)
        #expect(first.status.branch.oid == nil)

        _ = try await empty.commitAll("base")
        try empty.write("staged.txt", lines(5))
        let nested = try await empty.client.workingTreeState(at: empty.fileURL("sub"))
        #expect(nested.root.lastPathComponent == empty.url.lastPathComponent)
        #expect(nested.lineCounts == [.init(additions: 2)])
        _ = try await empty.commitAll("more")
        #expect(try await empty.client.workingTreeState(at: empty.url).lineCounts.isEmpty)
    }

    @Test("用户配置不影响结果；子进程数不随改动的文件数增长", .enabled(if: !TestPlatform.isWindows, "用脚本冒充 git"))
    func constantProcessCount() async throws {
        let repo = try await TemporaryRepository.make()
        for index in 0..<60 { try repo.write("f\(index).txt", lines(3)) }
        _ = try await repo.commitAll("base")
        try await repo.git("config", "diff.noprefix", "true")
        try await repo.git("config", "diff.renames", "copies")
        try await repo.git("config", "color.ui", "always")
        let counter = try GitCleanupScanCostTests.CountingGit(in: repo.root)
        let client = GitClient(runner: GitRunner(executableURL: counter.script, environment: repo.runner.environment))
        try repo.write("f0.txt", "changed\n")
        try repo.write("u0.txt", "new\n")
        _ = try await client.workingTreeState(at: repo.url)
        let few = counter.read().count
        for index in 0..<60 { try repo.write("f\(index).txt", "changed\n"); try repo.write("u\(index).txt", "new\n") }
        counter.reset()
        let state = try await client.workingTreeState(at: repo.url)
        #expect(state.lineCounts.count == 120)
        #expect(counter.read().count == few)
        _ = try await expectMatchesReference(repo, minimum: 120)
    }

    @Test("单个文件的补丁：三种范围、整文件上下文、过大时退回或报错")
    func patches() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", lines(100))
        try repo.write("old.txt", lines(100, "old"))
        _ = try await repo.commitAll("base")
        try repo.write("a.txt", lines(100) + "staged\n")
        try await repo.git("add", "a.txt")
        try repo.write("a.txt", lines(100) + "staged\nunstaged\n")
        try await repo.git("mv", "old.txt", "new.txt")
        try repo.write("fresh.txt", "x\n")
        func patch(_ path: String, _ section: GitWorkingTreeDiffSection = .all, full: Bool = false, limit: Int = 1 << 20) async throws -> (String, Bool)? {
            try await repo.client.workingTreePatch(of: path, section: section, fullContext: full, outputLimit: limit, at: repo.url)
                .map { (String(decoding: $0.patch, as: UTF8.self), $0.isFullContext) }
        }
        let all = try #require(try await patch("a.txt"))
        #expect(all.0.contains("+staged") && all.0.contains("+unstaged") && !all.1)
        let staged = try #require(try await patch("a.txt", .staged))
        #expect(staged.0.contains("+staged") && !staged.0.contains("+unstaged"))
        let unstaged = try #require(try await patch("a.txt", .unstaged))
        #expect(!unstaged.0.contains("+staged") && unstaged.0.contains("+unstaged"))
        let full = try #require(try await patch("a.txt", full: true))
        #expect(full.1 && full.0.contains(" line 0\n"))
        #expect(try #require(try await patch("new.txt")).0.contains("rename from old.txt"))
        #expect(try #require(try await patch("fresh.txt")).0.contains("+x"))
        #expect(try await patch("missing.txt") == nil)
        // 整文件放不下、普通补丁放得下：退回普通补丁。都放不下：报错，git 被终止。
        let reduced = try #require(try await patch("a.txt", full: true, limit: 600))
        #expect(!reduced.1 && reduced.0.contains("+unstaged"))
        await #expect(throws: GitError.self) { try await patch("a.txt", limit: 20) }
    }
}
