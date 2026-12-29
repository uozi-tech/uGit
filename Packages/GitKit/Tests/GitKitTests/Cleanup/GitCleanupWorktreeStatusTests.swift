import Foundation
import Testing
import GitKitTestSupport
@testable import GitKit

/// 清理扫描读工作树未提交内容的方式（docs/branch-cleanup.md §2.2、§2.4）：
/// - 忽略项不再用 `status --ignored=traditional`（会把 build/、node_modules/ 整棵走一遍），改成 `ls-files` + 未跟踪目录里
///   的 traditional status，结果必须和 traditional 的 `!` 行逐条、按顺序一致；
/// - 被文件提供方移出本机的文件（iCloud 等）不读。
@Suite("清理扫描（工作树内容）")
struct GitCleanupWorktreeStatusTests {
    /// 各种忽略情形：被忽略的目录（有文件 / 只有空目录）、未跟踪目录里只有忽略项、未跟踪目录里混着忽略项（含更深一层的
    /// 整目录忽略）、取反规则、只匹配根的规则、忽略的符号链接、忽略目录里的嵌套仓库、强制加进来的文件所在的忽略目录、
    /// 空的未跟踪目录。
    private func makeRepository() async throws -> TemporaryRepository {
        let repo = try await TemporaryRepository.make()
        try repo.write(".gitignore", """
            *.o
            build/
            empty-ign/
            deep-ign/
            logs/*
            !logs/keep.txt
            /rootonly
            *.ln
            nested-ign/
            forced/

            """)
        try repo.write("src/a.c", "a\n")
        _ = try await repo.commitAll("base")
        try repo.write("forced/tracked.txt", "t\n")
        try await repo.git("add", "-f", "forced/tracked.txt")
        _ = try await repo.commit("forced")

        try repo.write("src/a.o", "o\n")
        try repo.write("onlyign/x.o", "1\n")
        try repo.write("onlyign/sub/y.o", "2\n")
        try repo.write("mixed/u.txt", "u\n")
        try repo.write("mixed/z.o", "3\n")
        try repo.write("mixdeep/a/q.o", "1\n")
        try repo.write("mixdeep/b.txt", "u\n")
        try repo.write("mixdeep/c/build/out", "b\n")
        try repo.write("build/a/b/f", "b\n")
        try FileManager.default.createDirectory(at: repo.fileURL("empty-ign/e1/e2"), withIntermediateDirectories: true)
        try repo.write("deep-ign/x/y/z/f", "d\n")
        try repo.write("logs/a.log", "l\n")
        try repo.write("logs/keep.txt", "k\n")
        try repo.write("rootonly", "r\n")
        try repo.write("sub2/rootonly", "r\n")
        try FileManager.default.createSymbolicLink(atPath: repo.fileURL("link.ln").path, withDestinationPath: "src/a.c")
        try FileManager.default.createDirectory(at: repo.fileURL("nested-ign/repo"), withIntermediateDirectories: true)
        try await repo.git("-C", repo.fileURL("nested-ign/repo").path, "init", "--quiet")
        try repo.write("forced/other", "g\n")
        try FileManager.default.createDirectory(at: repo.fileURL("emptyuntracked/e"), withIntermediateDirectories: true)
        try repo.write("allign2/a/b/q.o", "1\n")
        try FileManager.default.createDirectory(at: repo.fileURL("allign2/c"), withIntermediateDirectories: true)
        return repo
    }

    /// 参照：`status --untracked-files=normal --ignored=traditional` 的 `!` / `?` 行（按输出顺序）。
    private func traditional(_ repo: TemporaryRepository) async throws -> (ignored: [String], untracked: [String]) {
        let output = try await repo.runner.run(
            ["status", "--porcelain=v2", "-z", "--untracked-files=normal", "--ignored=traditional", "--no-renames"],
            in: repo.url, options: .readOnly
        )
        let entries = try GitStatusParser.parse(output.stdout).entries
        return (entries.filter { $0.kind == .ignored }.map(\.path), entries.filter { $0.kind == .untracked }.map(\.path))
    }

    @Test("忽略项与 traditional 的 status 逐条、按顺序一致；未跟踪项不变")
    func ignoredMatchesTraditional() async throws {
        let repo = try await makeRepository()
        let expected = try await traditional(repo)
        let files = try await repo.client.worktreeFiles(at: repo.url, base: "main")
        #expect(expected.ignored.contains("mixed/z.o"))
        #expect(expected.ignored.contains("mixdeep/c/"))
        #expect(!expected.ignored.contains("empty-ign/"))
        #expect(files.ignored == expected.ignored)
        #expect(files.untracked == expected.untracked)
    }

    @Test("未跟踪目录很多时退回整个工作树跑一次 traditional，结果照样一致")
    func manyUntrackedDirectories() async throws {
        let repo = try await makeRepository()
        for index in 0...GitCleanupScanner.ignoredInsideLimit {
            try repo.write("many-\(index)/note.txt", "n\n")
            if index % 7 == 0 { try repo.write("many-\(index)/gen.o", "o\n") }
        }
        let expected = try await traditional(repo)
        let files = try await repo.client.worktreeFiles(at: repo.url, base: "main")
        #expect(files.ignored == expected.ignored)
        #expect(files.untracked == expected.untracked)
    }

    /// 包一层 git，逐行记完整参数。
    private func recording(_ repo: TemporaryRepository) throws -> (GitClient, URL) {
        let script = repo.root.appendingPathComponent("recording-git")
        let log = repo.root.appendingPathComponent("recording-git.log")
        try TestScript.write("#!/bin/sh\nprintf '%s\\n' \"$*\" >> '\(log.path)'\nexec /usr/bin/git \"$@\"\n", to: script)
        return (GitClient(runner: GitRunner(executableURL: script, environment: repo.runner.environment)), log)
    }

    @Test("结构：没有未跟踪目录的工作树不跑 traditional 的 status；有的只在那几个目录里跑；普通目录不多列一次已跟踪文件", .enabled(if: !TestPlatform.isWindows, "用脚本冒充 git"))
    func traditionalOnlyInsideUntrackedDirectories() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write(".gitignore", "build/\n")
        try repo.write("a.txt", "a\n")
        _ = try await repo.commitAll("base")
        for index in 0..<50 { try repo.write("build/deep/\(index)/out.bin", "x\n") }
        let (client, log) = try recording(repo)

        _ = try await client.worktreeFiles(at: repo.url, base: "main")
        var commands = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        #expect(commands.contains { $0.hasPrefix("status ") && $0.contains("--ignored=no") })
        #expect(!commands.contains { $0.contains("--ignored=traditional") })
        #expect(!commands.contains { $0 == "ls-files -z" })

        try repo.write("scratch/notes.txt", "n\n")
        try Data().write(to: log)
        _ = try await client.worktreeFiles(at: repo.url, base: "main")
        commands = try String(contentsOf: log, encoding: .utf8).split(separator: "\n").map(String.init)
        let traditional = commands.filter { $0.contains("--ignored=traditional") }
        #expect(traditional.count == 1)
        #expect(traditional.first?.hasSuffix("-- scratch/") == true)
    }

    @Test("被移出本机的文件：只在文件提供方的目录里查，普通文件不算")
    func evictedFiles() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        _ = try await repo.commitAll("base")
        #expect(!GitCleanupScanner.mayHoldEvictedFiles(repo.url))
        #expect(GitCleanupScanner.mayHoldEvictedFiles(URL(fileURLWithPath: "/Users/someone/Library/CloudStorage/Dropbox/repo")))
        #expect(GitCleanupScanner.mayHoldEvictedFiles(URL(fileURLWithPath: "/Users/someone/Library/Mobile Documents/com~apple~CloudDocs/repo")))
        let listing = try await repo.runner.run(GitCleanupScanner.trackedFilesArguments, in: repo.url, options: .readOnly)
        #expect(!GitCleanupScanner.hasEvictedFiles(listing.stdout, in: repo.url))
        #expect(!GitCleanupScanner.isEvicted(repo.fileURL("a.txt").path))
        #expect(!GitCleanupScanner.isEvicted(repo.fileURL("missing.txt").path))
    }
}
