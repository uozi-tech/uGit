import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// 按行暂存 / 取消暂存 / 丢弃：真实 git 生成 diff → 选行 → `GitPatchBuilder` → `git apply`，
/// 再核对暂存区与工作区内容。
@Suite("按行暂存（真实 git）")
struct GitPatchApplyIntegrationTests {
    /// 暂存区里的文件内容（不去尾换行）。
    private func indexContent(_ repo: TemporaryRepository, _ path: String) async throws -> String {
        try await repo.runner.run(["show", ":\(path)"], in: repo.url).stdoutString
    }

    private func indexedPaths(_ repo: TemporaryRepository) async throws -> [String] {
        let output = try await repo.runner.run(["-c", "core.quotePath=false", "ls-files", "-z"], in: repo.url)
        return output.stdout.split(separator: 0).map { String(decoding: $0, as: UTF8.self) }
    }

    private func workingTreeDiff(_ repo: TemporaryRepository, _ path: String) async throws -> GitFileDiff {
        try #require(try await repo.client.diff(in: repo.url, target: .workingTree, paths: [path]).first)
    }

    private func stagedDiff(_ repo: TemporaryRepository, _ paths: [String]) async throws -> GitFileDiff {
        try #require(try await repo.client.diff(in: repo.url, target: .staged, paths: paths).first)
    }

    /// 选中满足条件的改动行。
    private func lines(_ file: GitFileDiff, where predicate: (GitDiffLine) -> Bool) -> Set<GitDiffLineID> {
        var ids: Set<GitDiffLineID> = []
        for (h, hunk) in file.hunks.enumerated() {
            for (l, line) in hunk.lines.enumerated() where line.kind != .context && predicate(line) {
                ids.insert(GitDiffLineID(hunk: h, line: l))
            }
        }
        return ids
    }

    private func apply(_ repo: TemporaryRepository, _ file: GitFileDiff, _ selection: Set<GitDiffLineID>, _ direction: GitPatchDirection, toIndex: Bool) async throws {
        let patch = try #require(try GitPatchBuilder.patch(for: file, selecting: selection, direction: direction))
        try await repo.client.applyPatch(patch, toIndex: toIndex, reverse: direction == .reverse, in: repo.url)
    }

    @Test("修改的文件：分两次按行暂存，最终暂存区等于工作区")
    func stageModifiedInSteps() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("f.txt", "a\nb\nc\nd\n")
        try await repo.commitAll("init")
        try repo.write("f.txt", "a\nB\nc\nD\nE\n")

        let diff = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, diff, lines(diff) { $0.text == "b" || $0.text == "B" }, .forward, toIndex: true)
        #expect(try await indexContent(repo, "f.txt") == "a\nB\nc\nd\n")

        // 只暂存新增的 E（d → D 不选）。
        let second = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, second, lines(second) { $0.text == "E" }, .forward, toIndex: true)
        #expect(try await indexContent(repo, "f.txt") == "a\nB\nc\nd\nE\n")

        let rest = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, rest, rest.allChangeLineIDs, .forward, toIndex: true)
        #expect(try await indexContent(repo, "f.txt") == "a\nB\nc\nD\nE\n")
        #expect(try await repo.client.diff(in: repo.url, target: .workingTree).isEmpty)
    }

    @Test("多个 hunk：只暂存后面一块，前一块的行数变化不影响定位")
    func stageLaterHunk() async throws {
        let repo = try await TemporaryRepository.make()
        let original = (1...30).map { "line \($0)" }
        try repo.write("f.txt", original.joined(separator: "\n") + "\n")
        try await repo.commitAll("init")
        var changed = original
        changed[24] = "line 25 changed"
        changed.insert(contentsOf: ["new a", "new b", "new c"], at: 2)
        try repo.write("f.txt", changed.joined(separator: "\n") + "\n")

        let diff = try await workingTreeDiff(repo, "f.txt")
        #expect(diff.hunks.count == 2)
        try await apply(repo, diff, diff.changeLineIDs(inHunk: 1), .forward, toIndex: true)
        var expected = original
        expected[24] = "line 25 changed"
        #expect(try await indexContent(repo, "f.txt") == expected.joined(separator: "\n") + "\n")
    }

    @Test("未跟踪文件：只暂存部分行，暂存区里是新文件")
    func stageUntrackedPartially() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.commitAll("init", allowEmpty: true)
        try repo.write("目录 一/新 文件.txt", "x\ny\nz\n")

        let diff = try #require(try await repo.client.diff(in: repo.url, target: .untracked(path: "目录 一/新 文件.txt")).first)
        try await apply(repo, diff, lines(diff) { $0.text != "y" }, .forward, toIndex: true)
        #expect(try await indexContent(repo, "目录 一/新 文件.txt") == "x\nz\n")
        let status = try await repo.client.status(in: repo.url)
        let entry = try #require(status.entries.first { $0.path == "目录 一/新 文件.txt" })
        #expect(entry.index == .added)
        #expect(entry.worktree == .modified)
    }

    @Test("删除的文件：部分暂存是修改，全部暂存是删除")
    func stageDeletion() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("d.txt", "a\nb\nc\n")
        try await repo.commitAll("init")
        try repo.remove("d.txt")

        let diff = try await workingTreeDiff(repo, "d.txt")
        #expect(diff.change == .deleted)
        try await apply(repo, diff, lines(diff) { $0.text == "b" }, .forward, toIndex: true)
        #expect(try await indexContent(repo, "d.txt") == "a\nc\n")

        let rest = try await workingTreeDiff(repo, "d.txt")
        try await apply(repo, rest, rest.allChangeLineIDs, .forward, toIndex: true)
        #expect(try await indexedPaths(repo).isEmpty)
    }

    @Test("取消暂存部分行：暂存区按行还原，工作区不动")
    func unstageLines() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("f.txt", "a\nb\nc\n")
        try await repo.commitAll("init")
        try repo.write("f.txt", "A\nb\nC\nd\n")
        try await repo.git("add", "f.txt")

        let staged = try await stagedDiff(repo, ["f.txt"])
        try await apply(repo, staged, lines(staged) { $0.text == "c" || $0.text == "C" }, .reverse, toIndex: true)
        #expect(try await indexContent(repo, "f.txt") == "A\nb\nc\nd\n")
        #expect(try repo.read("f.txt") == "A\nb\nC\nd\n")
    }

    @Test("取消暂存新文件：部分行留在暂存区；全部取消后变回未跟踪")
    func unstageNewFile() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.commitAll("init", allowEmpty: true)
        try repo.write("n.txt", "x\ny\nz\n")
        try await repo.git("add", "n.txt")

        let staged = try await stagedDiff(repo, ["n.txt"])
        try await apply(repo, staged, lines(staged) { $0.text == "y" }, .reverse, toIndex: true)
        #expect(try await indexContent(repo, "n.txt") == "x\nz\n")

        let rest = try await stagedDiff(repo, ["n.txt"])
        try await apply(repo, rest, rest.allChangeLineIDs, .reverse, toIndex: true)
        #expect(try await indexedPaths(repo).isEmpty)
        #expect(try repo.read("n.txt") == "x\ny\nz\n")
    }

    @Test("按行丢弃：工作区按行还原，暂存区不动；未跟踪文件全选丢弃即删除")
    func discardLines() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("f.txt", "a\nb\nc\n")
        try await repo.commitAll("init")
        try repo.write("f.txt", "A\nb\nC\n")

        let diff = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, diff, lines(diff) { $0.text.lowercased() == "a" }, .reverse, toIndex: false)
        #expect(try repo.read("f.txt") == "a\nb\nC\n")
        #expect(try await indexContent(repo, "f.txt") == "a\nb\nc\n")

        try repo.write("u.txt", "1\n2\n3\n")
        let untracked = try #require(try await repo.client.diff(in: repo.url, target: .untracked(path: "u.txt")).first)
        try await apply(repo, untracked, lines(untracked) { $0.text == "2" }, .reverse, toIndex: false)
        #expect(try repo.read("u.txt") == "1\n3\n")
        let again = try #require(try await repo.client.diff(in: repo.url, target: .untracked(path: "u.txt")).first)
        try await apply(repo, again, again.allChangeLineIDs, .reverse, toIndex: false)
        #expect(!FileManager.default.fileExists(atPath: repo.fileURL("u.txt").path))
    }

    @Test("末尾无换行：各种选法都能应用")
    func missingNewline() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("f.txt", "a\nb")
        try await repo.commitAll("init")
        try repo.write("f.txt", "a\nb\nc")

        // 只暂存 c：b 跟着补上换行。
        let diff = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, diff, lines(diff) { $0.text == "c" }, .forward, toIndex: true)
        #expect(try await indexContent(repo, "f.txt") == "a\nb\nc")

        // 撤回到 HEAD，再只暂存「给 b 补换行」。
        try await repo.git("reset", "--quiet")
        let again = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, again, lines(again) { $0.text == "b" }, .forward, toIndex: true)
        #expect(try await indexContent(repo, "f.txt") == "a\nb\n")

        // 丢弃工作区里的 c（相对暂存区的 "a\nb\n"）。
        let worktree = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, worktree, lines(worktree) { $0.text == "c" }, .reverse, toIndex: false)
        #expect(try repo.read("f.txt") == "a\nb\n")
    }

    @Test("末尾无换行：丢弃对旧末行的删除、保留新增行")
    func missingNewlineDiscardRemoval() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("f.txt", "a\nX")
        try await repo.commitAll("init")
        try repo.write("f.txt", "a\nY\n")

        let diff = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, diff, lines(diff) { $0.text == "X" }, .reverse, toIndex: false)
        #expect(try repo.read("f.txt") == "a\nX\nY\n")
    }

    @Test("暂存区里的重命名：按行取消暂存保留改名，只还原内容")
    func unstageRenamedLines() async throws {
        let repo = try await TemporaryRepository.make()
        let body = (1...10).map { "line \($0)" }.joined(separator: "\n") + "\n"
        try repo.write("old.txt", body)
        try await repo.commitAll("init")
        try await repo.git("mv", "old.txt", "new.txt")
        try repo.write("new.txt", body.replacingOccurrences(of: "line 5\n", with: "line five\n"))
        try await repo.git("add", "new.txt")

        let staged = try await stagedDiff(repo, ["old.txt", "new.txt"])
        guard case .renamed = staged.change else {
            Issue.record("expected rename, got \(staged.change)")
            return
        }
        try await apply(repo, staged, staged.allChangeLineIDs, .reverse, toIndex: true)
        #expect(try await indexContent(repo, "new.txt") == body)
        #expect(try await indexedPaths(repo) == ["new.txt"])
    }

    @Test("CRLF 与带空格 / 引号的路径", .enabled(if: !TestPlatform.isWindows, "文件名"))
    func crlfAndQuotedPath() async throws {
        let repo = try await TemporaryRepository.make()
        let path = "dir with space/say \"hi\".txt"
        try repo.write(path, "one\r\ntwo\r\nthree\r\n")
        try await repo.commitAll("init")
        try repo.write(path, "one\r\nTWO\r\nthree\r\nfour\r\n")

        let diff = try await workingTreeDiff(repo, path)
        try await apply(repo, diff, lines(diff) { $0.text.hasPrefix("four") }, .forward, toIndex: true)
        #expect(try await indexContent(repo, path) == "one\r\ntwo\r\nthree\r\nfour\r\n")
    }

    @Test("用户配置 apply.whitespace=error 不影响带行尾空格的行")
    func whitespaceConfigOverridden() async throws {
        let repo = try await TemporaryRepository.make()
        try await repo.git("config", "apply.whitespace", "error")
        try repo.write("f.txt", "a\n")
        try await repo.commitAll("init")
        try repo.write("f.txt", "a\ntrailing   \n")

        let diff = try await workingTreeDiff(repo, "f.txt")
        try await apply(repo, diff, diff.allChangeLineIDs, .forward, toIndex: true)
        #expect(try await indexContent(repo, "f.txt") == "a\ntrailing   \n")
    }
}
