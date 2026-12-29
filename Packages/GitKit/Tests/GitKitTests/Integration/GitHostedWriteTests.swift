import Foundation
import GitKitTestSupport
import Testing
@testable import GitKit

/// ugit-core 的提交与推送。和 tolo 原来做法的逐项对照在 tolo 那边（sourcecontrol 的测试）。
@Suite("给 tolo 的提交与推送")
struct GitHostedWriteTests {
    @Test("只提交选中的路径：别的已暂存改动留在暂存区，改名与删除算进去，hook 不跑")
    func commitsSelectedPathsOnly() async throws {
        let repo = try await TemporaryRepository.make()
        let literal = TestPlatform.fileName("[a]*.txt")
        for name in ["old name.txt", "gone.txt", "staged.txt", literal] { try repo.write(name, "\(name)\n") }
        _ = try await repo.commitAll("base")
        try TestScript.write("#!/bin/sh\nexit 1\n", to: repo.fileURL(".git/hooks/pre-commit"))
        try await repo.git("mv", "old name.txt", "新名字.txt")
        try repo.remove("gone.txt")
        try repo.write(literal, "changed\n")
        try repo.write("staged.txt", "staged\n")
        try await repo.git("add", "staged.txt")
        try repo.write("a.txt", "不该被 [a]*.txt 匹配到\n")

        let output = try await repo.client.commitWithoutHooks(
            message: "标题\n\n正文\n", paths: ["新名字.txt", "old name.txt", "gone.txt", literal], in: repo.url
        )
        #expect(output.contains("标题"))
        #expect(try await repo.git("log", "-1", "--format=%B").trimmingCharacters(in: .newlines) == "标题\n\n正文")
        let changed = try await repo.git("-c", "core.quotepath=false", "show", "--format=", "--name-status", "HEAD")
        #expect(changed.split(separator: "\n").sorted() == ["D\tgone.txt", "M\t\(literal)", "R100\told name.txt\t新名字.txt"])
        #expect(try await repo.git("status", "--porcelain").split(separator: "\n").sorted() == ["?? a.txt", "M  staged.txt"].sorted())
    }

    @Test("第一次提交、提交暂存区、没有改动时报 git 的原因")
    func firstCommitIndexAndNothing() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        try repo.write("b.txt", "b\n")
        _ = try await repo.client.commitWithoutHooks(message: "first", paths: ["a.txt"], in: repo.url)
        #expect(try await repo.git("ls-files") == "a.txt")
        try await repo.git("add", "b.txt")
        _ = try await repo.client.commitWithoutHooks(message: "second", paths: nil, in: repo.url)
        #expect(try await repo.git("status", "--porcelain").isEmpty)
        for paths in [nil, ["a.txt"]] as [[String]?] {
            await #expect {
                _ = try await repo.client.commitWithoutHooks(message: "third", paths: paths, in: repo.url)
            } throws: { error in
                guard case .commandFailed(let failure)? = error as? GitError else { return false }
                return failure.reason == .nothingToCommit
            }
        }
        #expect(try await repo.git("rev-list", "--count", "HEAD") == "2")
    }

    @Test("推送：设上游，跑 pre-push，落后时被拒，--force-with-lease 才覆盖")
    func pushes() async throws {
        let repo = try await TemporaryRepository.make()
        try repo.write("a.txt", "a\n")
        _ = try await repo.commitAll("base")
        let origin = try await repo.addOriginAndPush()
        try await repo.createBranch("feat/推送", checkout: true)
        try repo.write("b.txt", "b\n")
        _ = try await repo.commitAll("b")
        func push(force: Bool = false) async throws {
            _ = try await repo.client.pushSettingUpstream(remote: "origin", branch: "feat/推送", forceWithLease: force, in: repo.url)
        }
        try TestScript.write("#!/bin/sh\necho blocked >&2\nexit 1\n", to: repo.fileURL(".git/hooks/pre-push"))
        await #expect(throws: GitError.self) { try await push() }
        try repo.remove(".git/hooks/pre-push")
        try await push()
        #expect(try await repo.git("rev-parse", "HEAD") == origin.git("rev-parse", "feat/推送"))
        #expect(try await repo.git("rev-parse", "--symbolic-full-name", "@{upstream}") == "refs/remotes/origin/feat/推送")

        try await repo.git("commit", "--quiet", "--amend", "-m", "rewritten")
        await #expect {
            try await push()
        } throws: { error in
            guard case .commandFailed(let failure)? = error as? GitError else { return false }
            return failure.reason == .pushRejected
        }
        try await push(force: true)
        #expect(try await repo.git("rev-parse", "HEAD") == origin.git("rev-parse", "feat/推送"))
    }

    @Test("PATH 里的 git：跳过没有的和相对的目录，都没有时用系统的", .enabled(if: !TestPlatform.isWindows, "路径写法"))
    func executableFromPath() async throws {
        let repo = try await TemporaryRepository.make()
        try FileManager.default.createDirectory(at: repo.fileURL("bin"), withIntermediateDirectories: true)
        try TestScript.write("#!/bin/sh\n", to: repo.fileURL("bin/git"))
        let directory = repo.fileURL("bin").path
        #expect(GitRunner.executableURL(searching: "bin:/nowhere:\(directory):/usr/bin").path == "\(directory)/git")
        #expect(GitRunner.executableURL(searching: "/nowhere").path == "/usr/bin/git")
    }

    #if !os(Windows)
    @Test("usesOwnProcessGroup 关掉后 git 和调用方同组")
    func sharedProcessGroup() async throws {
        let repo = try await TemporaryRepository.make()
        var runner = repo.runner
        for own in [true, false] {
            runner.usesOwnProcessGroup = own
            let output = try await runner.run(["-c", "alias.group=!ps -o pgid= -p $$", "group"], in: repo.url).trimmedStdout
            #expect((pid_t(output) == getpgrp()) == !own)
        }
    }
    #endif
}
